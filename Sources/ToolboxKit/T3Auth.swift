import Foundation
import CryptoKit

/// A P-256 key that signs DPoP proofs (RFC 9449) the way T3 Code checks them:
/// ES256 compact JWS, `typ: dpop+jwt`, the public JWK in the header, and
/// `ath` (SHA-256 of the token, base64url) when a token goes with the request.
public struct T3DPoPKey: Sendable {
    public let privateKey: P256.Signing.PrivateKey

    public init() { privateKey = P256.Signing.PrivateKey() }

    /// Restores a key saved with `rawValue`.
    public init?(rawValue: String) {
        guard let data = Data(base64Encoded: rawValue),
              let key = try? P256.Signing.PrivateKey(rawRepresentation: data) else { return nil }
        privateKey = key
    }

    public var rawValue: String { privateKey.rawRepresentation.base64EncodedString() }

    var jwk: [String: String] {
        let point = privateKey.publicKey.x963Representation      // 0x04 || x || y
        return ["kty": "EC", "crv": "P-256",
                "x": T3Base64URL.encode(point.subdata(in: 1..<33)),
                "y": T3Base64URL.encode(point.subdata(in: 33..<65))]
    }

    /// RFC 7638 thumbprint; T3 binds the session to it.
    public var thumbprint: String {
        let j = jwk
        let canonical = #"{"crv":"\#(j["crv"]!)","kty":"\#(j["kty"]!)","x":"\#(j["x"]!)","y":"\#(j["y"]!)"}"#
        return T3Base64URL.encode(Data(SHA256.hash(data: Data(canonical.utf8))))
    }

    /// A one-use proof for `method url`. The server compares `htu` with the URL
    /// it sees, without query or fragment.
    public func proof(method: String, url: URL, token: String? = nil,
                      now: Date = Date(), jti: String = UUID().uuidString) throws -> String {
        let header: [String: Any] = ["typ": "dpop+jwt", "alg": "ES256", "jwk": jwk]
        var payload: [String: Any] = ["htm": method.uppercased(), "htu": Self.htu(url),
                                      "jti": jti, "iat": Int(now.timeIntervalSince1970)]
        if let token { payload["ath"] = Self.ath(token) }
        let input = try T3Base64URL.encode(JSONSerialization.data(withJSONObject: header, options: .sortedKeys))
            + "." + T3Base64URL.encode(JSONSerialization.data(withJSONObject: payload, options: .sortedKeys))
        let signature = try privateKey.signature(for: Data(input.utf8)).rawRepresentation   // r || s
        return input + "." + T3Base64URL.encode(signature)
    }

    static func htu(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.query = nil; c.fragment = nil
        if c.path.isEmpty { c.path = "/" }
        return c.string ?? url.absoluteString
    }

    static func ath(_ token: String) -> String {
        T3Base64URL.encode(Data(SHA256.hash(data: Data(token.utf8))))
    }
}

enum T3Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// What a remote T3 Code server needs to accept the app: a DPoP-bound access
/// token from a pairing code. The token lives one hour and the app renews it;
/// the server keeps the session while it is renewed at least every 30 days.
public enum T3Auth {
    public struct AccessToken: Sendable, Equatable {
        public var token: String
        public var expiresAt: Date
    }

    public enum Failure: Error, Equatable {
        /// The server refused the code or the session (expired, revoked, already used).
        case refused
        /// Network trouble or an unexpected answer; worth retrying later.
        case unavailable
    }

    static let tokenExchange = "urn:ietf:params:oauth:grant-type:token-exchange"
    static let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"
    static let bootstrapType = "urn:t3:params:oauth:token-type:environment-bootstrap"

    /// A pairing code (T3 › Authorized clients › Create link) or a pairing link
    /// (`…/pair#token=CODE`), as pasted. Returns the code and the link's origin.
    public static func pairingCode(from pasted: String) -> (code: String, origin: String?)? {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), let host = url.host, let fragment = url.fragment {
            let items = URLComponents(string: "x:?" + fragment)?.queryItems ?? []
            if let code = items.first(where: { $0.name == "token" })?.value, !code.isEmpty {
                let port = url.port.map { ":\($0)" } ?? ""
                return (code, "\(url.scheme ?? "https")://\(host)\(port)")
            }
        }
        return text.contains(" ") ? nil : (text, nil)
    }

    /// A session token from `t3 auth session issue` (payload.signature, a few
    /// hundred characters) rather than a short pairing code.
    public static func looksLikeSessionToken(_ text: String) -> Bool {
        text.count > 80 && text.contains(".")
    }

    /// Trades a one-time pairing code for a token bound to `key`.
    public static func exchange(origin: String, code: String, key: T3DPoPKey,
                                label: String = "Xeneon Toolbox") async -> Result<AccessToken, Failure> {
        await tokenRequest(origin: origin, key: key, form: [
            ("grant_type", tokenExchange),
            ("subject_token", code),
            ("subject_token_type", bootstrapType),
            ("requested_token_type", accessTokenType),
            ("scope", "orchestration:read"),
            ("client_label", label),
            ("client_device_type", "desktop"),
            ("client_os", "macOS"),
        ])
    }

    /// A fresh token for the same session. Works after the old token expired,
    /// as long as the session itself is still alive.
    public static func renew(origin: String, token: String, key: T3DPoPKey) async -> Result<AccessToken, Failure> {
        await tokenRequest(origin: origin, key: key, form: [
            ("grant_type", tokenExchange),
            ("subject_token", token),
            ("subject_token_type", accessTokenType),
            ("requested_token_type", accessTokenType),
        ])
    }

    /// A short-lived ticket to open `/ws`; the upgrade then carries a proof for it.
    public static func webSocketTicket(origin: String, token: String, key: T3DPoPKey) async -> Result<String, Failure> {
        guard let url = URL(string: origin + "/api/auth/websocket-ticket/rpc"),
              let proof = try? key.proof(method: "POST", url: url, token: token) else { return .failure(.unavailable) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(proof, forHTTPHeaderField: "DPoP")
        switch await send(req) {
        case .failure(let f): return .failure(f)
        case .success(let obj):
            guard let ticket = obj["ticket"] as? String, !ticket.isEmpty else { return .failure(.unavailable) }
            return .success(ticket)
        }
    }

    private static func tokenRequest(origin: String, key: T3DPoPKey,
                                     form: [(String, String)]) async -> Result<AccessToken, Failure> {
        guard let url = URL(string: origin + "/oauth/token"),
              let proof = try? key.proof(method: "POST", url: url) else { return .failure(.unavailable) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(proof, forHTTPHeaderField: "DPoP")
        req.httpBody = Data(formEncode(form).utf8)
        switch await send(req) {
        case .failure(let f): return .failure(f)
        case .success(let obj):
            guard let token = obj["access_token"] as? String, !token.isEmpty else { return .failure(.unavailable) }
            let seconds = (obj["expires_in"] as? Double) ?? 3600
            return .success(AccessToken(token: token, expiresAt: Date().addingTimeInterval(seconds)))
        }
    }

    private static func send(_ req: URLRequest) async -> Result<[String: Any], Failure> {
        var req = req
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let status = (resp as? HTTPURLResponse)?.statusCode else { return .failure(.unavailable) }
        switch status {
        case 200..<300:
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failure(.unavailable) }
            return .success(obj)
        case 400, 401, 403: return .failure(.refused)
        default: return .failure(.unavailable)
        }
    }

    static func formEncode(_ form: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }
}
