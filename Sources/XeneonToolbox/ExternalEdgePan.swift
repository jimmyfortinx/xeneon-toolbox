import AppKit

/// Interprets drags and scroll sequences from Touchscreen Gestures at the panel edges.
@MainActor
final class ExternalEdgePan {
    enum Edge { case top, topRight, bottom, left, right }

    private struct Origin {
        let edge: Edge
        let start: CGPoint
        let size: CGSize

        func point(for event: NSEvent) -> CGPoint {
            CGPoint(x: event.locationInWindow.x, y: size.height - event.locationInWindow.y)
        }

        func fraction(at point: CGPoint) -> Double {
            min(1, max(0, point.y / size.height))
        }

        func direction(at point: CGPoint) -> (inward: CGFloat, across: CGFloat) {
            let dx = point.x - start.x, dy = point.y - start.y
            switch edge {
            case .top, .topRight: return (dy, dx)
            case .bottom: return (-dy, dx)
            case .left: return (dx, dy)
            case .right: return (-dx, dy)
            }
        }

        func commits(at point: CGPoint) -> Bool {
            switch edge {
            case .left, .right: return direction(at: point).inward >= min(80, size.width * 0.10)
            default: return true
            }
        }
    }

    private struct Drag {
        let origin: Origin
        let down: NSEvent
        var started = false
    }

    private struct Scroll {
        let origin: Origin
        let pid: pid_t
        var pending: [NSEvent]
        var started = false
    }

    private let model: ToolboxModel
    private var drag: Drag?
    private var scroll: Scroll?
    private var consumedMomentumPID: pid_t?

    init(model: ToolboxModel) { self.model = model }

    /// Holds the initial click in a gesture band until the motion picks a direction.
    /// Taps and other drags are passed to the original AppKit/SwiftUI hit target.
    func handle(_ event: NSEvent, forward: (NSEvent) -> Void) -> Bool {
        switch event.type {
        case .scrollWheel:
            return handleScroll(event, forward: forward)
        case .leftMouseDown:
            cancelDrag()
            cancelScroll()
            guard let origin = origin(for: event) else { return false }
            drag = Drag(origin: origin, down: event)
            return true
        case .leftMouseDragged, .leftMouseUp:
            guard var drag else { return false }
            let origin = drag.origin
            let point = origin.point(for: event)
            let (inward, across) = origin.direction(at: point)
            let ended = event.type == .leftMouseUp
            if !drag.started {
                if max(abs(inward), abs(across)) < 16, !ended { return true }
                guard inward >= 16, inward > abs(across) * 1.25, model.allowsExternalEdgePan(origin.edge) else {
                    self.drag = nil
                    // Requeue in order so controls that track the mouse inside
                    // mouseDown can read the following drag or release themselves.
                    NSApp.postEvent(event, atStart: true)
                    forward(drag.down)
                    return true
                }
                drag.started = true
                self.drag = drag
                model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .began)
            }
            if !model.touchHandledExternally {
                cancelDrag()
            } else if ended {
                self.drag = nil
                if origin.commits(at: point) {
                    model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .ended)
                }
            } else {
                model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .changed)
            }
            return true
        default:
            return false
        }
    }

    func cancel() {
        cancelDrag()
        cancelScroll()
        consumedMomentumPID = nil
    }

    private func cancelDrag() {
        if let drag, drag.started { model.cancelExternalEdgePan(drag.origin.edge) }
        drag = nil
    }

    private func cancelScroll() {
        if let scroll, scroll.started { model.cancelExternalEdgePan(scroll.origin.edge) }
        scroll = nil
    }

    private func handleScroll(_ event: NSEvent, forward: (NSEvent) -> Void) -> Bool {
        guard model.touchHandledExternally,
              let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID),
              let pid = pid_t(exactly: source), pid > 0 else { return false }
        if !event.momentumPhase.isEmpty {
            guard consumedMomentumPID == pid else { return false }
            if event.momentumPhase.contains(.ended) { consumedMomentumPID = nil }
            return true
        }
        if event.phase.contains(.began) {
            guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == TouchscreenGestures.driverBundleID else {
                return false
            }
            if let scroll {
                scroll.pending.forEach(forward)
                cancelScroll()
            }
            if consumedMomentumPID == pid { consumedMomentumPID = nil }
            guard drag == nil, let origin = origin(for: event) else { return false }
            scroll = Scroll(origin: origin, pid: pid, pending: [event])
            return true
        }
        guard var scroll, scroll.pid == pid else { return false }
        let origin = scroll.origin
        let point = origin.point(for: event)
        let ended = event.phase.contains(.ended)
        if event.phase.contains(.cancelled) {
            let pending = scroll.pending
            cancelScroll()
            pending.forEach(forward)
            return scroll.started
        }
        if !scroll.started {
            let (inward, across) = origin.direction(at: point)
            if max(abs(inward), abs(across)) < 16, !ended {
                // A bounded buffer also releases a scroll whose pointer stays fixed.
                if scroll.pending.count < 12 {
                    scroll.pending.append(event)
                    self.scroll = scroll
                    return true
                }
            }
            guard inward >= 16, inward > abs(across) * 1.25, model.allowsExternalEdgePan(origin.edge) else {
                self.scroll = nil
                scroll.pending.forEach(forward)
                return false
            }
            scroll.pending.removeAll()
            scroll.started = true
            self.scroll = scroll
            model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .began)
        }
        if ended {
            self.scroll = nil
            consumedMomentumPID = pid
            if origin.commits(at: point) {
                model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .ended)
            }
        } else {
            model.handleExternalEdgePan(origin.edge, fraction: origin.fraction(at: point), phase: .changed)
        }
        return true
    }

    private func origin(for event: NSEvent) -> Origin? {
        guard model.touchHandledExternally, let size = event.window?.contentView?.bounds.size,
              size.width > 0, size.height > 0 else { return nil }
        let start = CGPoint(x: event.locationInWindow.x, y: size.height - event.locationInWindow.y)
        guard (0...size.width).contains(start.x), (0...size.height).contains(start.y) else { return nil }
        let verticalBand = min(84, size.height * 0.12)
        let horizontalBand = min(84, size.width * 0.12)
        let edge: Edge
        if start.y <= verticalBand {
            edge = start.x > size.width * 0.66 ? .topRight : .top
        } else if start.y >= size.height - verticalBand {
            edge = .bottom
        } else if start.x <= horizontalBand {
            edge = .left
        } else if start.x >= size.width - horizontalBand {
            edge = .right
        } else {
            return nil
        }
        guard model.allowsExternalEdgePan(edge) else { return nil }
        return Origin(edge: edge, start: start, size: size)
    }
}
