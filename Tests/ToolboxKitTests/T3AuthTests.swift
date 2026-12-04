import XCTest
import CryptoKit
@testable import ToolboxKit

final class T3AuthTests: XCTestCase {
    private func decode(_ part: Substring) throws -> [String: Any] {
        var s = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: s))) as? [String: Any])
    }

    func testProofIsAValidES256DPoPJWT() throws {
        let key = T3DPoPKey()
        let url = URL(string: "https://t3.example.com/ws?wsTicket=abc#x")!
        let proof = try key.proof(method: "get", url: url, token: "ticket", now: Date(timeIntervalSince1970: 1_000), jti: "j1")
        let parts = proof.split(separator: ".")
        XCTAssertEqual(parts.count, 3)

        let header = try decode(parts[0])
        XCTAssertEqual(header["typ"] as? String, "dpop+jwt")
        XCTAssertEqual(header["alg"] as? String, "ES256")
        XCTAssertEqual((header["jwk"] as? [String: String])?["crv"], "P-256")
        XCTAssertNil((header["jwk"] as? [String: String])?["d"])

        let payload = try decode(parts[1])
        XCTAssertEqual(payload["htm"] as? String, "GET")
        XCTAssertEqual(payload["htu"] as? String, "https://t3.example.com/ws")
        XCTAssertEqual(payload["iat"] as? Int, 1_000)
        XCTAssertEqual(payload["jti"] as? String, "j1")
        XCTAssertEqual(payload["ath"] as? String,
                       T3Base64URL.encode(Data(SHA256.hash(data: Data("ticket".utf8)))))

        var sig = String(parts[2]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while sig.count % 4 != 0 { sig += "=" }
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: XCTUnwrap(Data(base64Encoded: sig)))
        XCTAssertTrue(key.privateKey.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }

    func testKeyRoundTripsAndKeepsItsThumbprint() throws {
        let key = T3DPoPKey()
        let restored = try XCTUnwrap(T3DPoPKey(rawValue: key.rawValue))
        XCTAssertEqual(restored.thumbprint, key.thumbprint)
        XCTAssertEqual(key.thumbprint.count, 43)        // base64url SHA-256, no padding
    }

    func testPairingCodeFromCodeOrLink() {
        XCTAssertEqual(T3Auth.pairingCode(from: "  7LMKABCD1234 \n")?.code, "7LMKABCD1234")
        XCTAssertNil(T3Auth.pairingCode(from: "  7LMKABCD1234 \n")?.origin)
        let link = T3Auth.pairingCode(from: "https://t3.example.com/pair#token=ABCD-EFGH")
        XCTAssertEqual(link?.code, "ABCD-EFGH")
        XCTAssertEqual(link?.origin, "https://t3.example.com")
        XCTAssertEqual(T3Auth.pairingCode(from: "http://127.0.0.1:3773/pair#token=X")?.origin, "http://127.0.0.1:3773")
        XCTAssertNil(T3Auth.pairingCode(from: "two words"))
    }

    func testFormEncodingEscapesReservedCharacters() {
        XCTAssertEqual(T3Auth.formEncode([("a", "x:y/z"), ("b", "c d+e")]), "a=x%3Ay%2Fz&b=c%20d%2Be")
    }

    /// Against a real server: `T3_TEST_ORIGIN=http://127.0.0.1:3773
    /// T3_TEST_PAIRING_CODE=$(t3 auth pairing create --scope orchestration:read --json | jq -r .credential)`.
    func testLiveExchangeRenewAndSocket() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let origin = env["T3_TEST_ORIGIN"], let code = env["T3_TEST_PAIRING_CODE"] else {
            throw XCTSkip("set T3_TEST_ORIGIN and T3_TEST_PAIRING_CODE")
        }
        let key = T3DPoPKey()
        let first = try await T3Auth.exchange(origin: origin, code: code, key: key, label: "Xeneon Toolbox test").get()
        XCTAssertGreaterThan(first.expiresAt.timeIntervalSinceNow, 600)
        let renewed = try await T3Auth.renew(origin: origin, token: first.token, key: key).get()
        XCTAssertNotEqual(renewed.token, first.token)
        let wrongKey = await T3Auth.renew(origin: origin, token: renewed.token, key: T3DPoPKey())
        XCTAssertEqual(wrongKey, .failure(.refused))

        let ticket = try await T3Auth.webSocketTicket(origin: origin, token: renewed.token, key: key).get()
        var comps = try XCTUnwrap(URLComponents(string: origin))
        let wsURL = try XCTUnwrap(URL(string: origin + "/ws"))
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: "2"), URLQueryItem(name: "wsTicket", value: ticket)]
        var req = URLRequest(url: try XCTUnwrap(comps.url))
        req.setValue(try key.proof(method: "GET", url: wsURL, token: ticket), forHTTPHeaderField: "DPoP")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        try await task.send(.string(T3RPC.subscribeShell()))
        let message = try await task.receive()
        if case .string(let s) = message { XCTAssertTrue(s.contains("Chunk") || s.hasPrefix("\u{1E}"), s.prefix(200).description) }
    }
}

