import CryptoKit
import Foundation

/// The Apple Developer account's push key, as the owner configured it: the `.p8` file's path, its key id and the team id.
nonisolated struct APNsCredentials: Equatable, Sendable {
    let keyPath: String
    let keyID: String
    let teamID: String
}

/// One alert for the phone. `userInfo` rides beside `aps` so a tapped notification can name its terminal.
nonisolated struct APNsAlert: Sendable {
    let title: String
    let body: String
    let threadID: String
    let collapseID: String
    let userInfo: [String: String]
    /// The notification category the phone shows actions for. Nil sends none.
    var category: String? = nil
}

nonisolated enum APNsOutcome: Equatable, Sendable {
    case sent
    /// APNs says this device token is no longer valid, so the Mac stops using it until the phone registers again.
    case tokenRejected
    case failed(String)
}

nonisolated enum APNsRequestBuilder {
    static let topic = "com.darkroom.programa.iphone"
    static let productionHost = "api.push.apple.com"
    static let sandboxHost = "api.sandbox.push.apple.com"
    /// An alert nobody reads within this long is worse than none, so APNs drops it instead of delivering it late.
    static let lifetime: TimeInterval = 3600

    static func request(
        for alert: APNsAlert, token: String, sandbox: Bool, jwt: String, now: Date = .now
    ) throws -> URLRequest {
        guard let url = URL(string: "https://\(sandbox ? sandboxHost : productionHost)/3/device/\(token)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(String(Int(now.addingTimeInterval(lifetime).timeIntervalSince1970)), forHTTPHeaderField: "apns-expiration")
        request.setValue(alert.collapseID, forHTTPHeaderField: "apns-collapse-id")
        var payload: [String: Any] = [
            "aps": [
                "alert": ["title": alert.title, "body": alert.body],
                "sound": "default",
                "thread-id": alert.threadID,
            ] as [String: Any],
        ]
        if let category = alert.category, var aps = payload["aps"] as? [String: Any] {
            aps["category"] = category
            payload["aps"] = aps
        }
        for (key, value) in alert.userInfo { payload[key] = value }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    /// The `reason` of an APNs error body, else nil.
    static func reason(in body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["reason"] as? String
    }

    static func outcome(status: Int, body: Data) -> APNsOutcome {
        if status == 200 { return .sent }
        let reason = reason(in: body)
        if status == 410 || reason == "BadDeviceToken" || reason == "Unregistered" { return .tokenRejected }
        return .failed("\(status) \(reason ?? "")".trimmingCharacters(in: .whitespaces))
    }
}

/// Signs APNs provider tokens (ES256 JWTs) and sends alerts straight from the Mac, with no relay.
actor APNsClient {
    private struct Signed {
        let credentials: APNsCredentials
        let jwt: String
        let issuedAt: Date
    }

    /// Apple rejects a provider token older than an hour and asks that one not be renewed more than every 20 minutes.
    private static let refreshAfter: TimeInterval = 50 * 60

    private let session: URLSession
    private var signed: Signed?

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    static func makeJWT(key: P256.Signing.PrivateKey, keyID: String, teamID: String, issuedAt: Date) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID], options: [.sortedKeys])
        let claims = try JSONSerialization.data(
            withJSONObject: ["iss": teamID, "iat": Int(issuedAt.timeIntervalSince1970)] as [String: Any], options: [.sortedKeys]
        )
        let signingInput = base64URL(header) + "." + base64URL(claims)
        let signature = try key.signature(for: Data(signingInput.utf8))
        return signingInput + "." + base64URL(signature.rawRepresentation)
    }

    private func jwt(for credentials: APNsCredentials, forceRefresh: Bool) throws -> String {
        if !forceRefresh, let signed, signed.credentials == credentials,
           Date.now.timeIntervalSince(signed.issuedAt) < Self.refreshAfter {
            return signed.jwt
        }
        let path = (credentials.keyPath as NSString).expandingTildeInPath
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        let key = try P256.Signing.PrivateKey(pemRepresentation: pem)
        let now = Date.now
        let token = try Self.makeJWT(key: key, keyID: credentials.keyID, teamID: credentials.teamID, issuedAt: now)
        signed = Signed(credentials: credentials, jwt: token, issuedAt: now)
        return token
    }

    func send(_ alert: APNsAlert, to token: String, sandbox: Bool, credentials: APNsCredentials) async -> APNsOutcome {
        do {
            var outcome = try await post(alert, to: token, sandbox: sandbox, credentials: credentials, forceRefresh: false)
            if case .failed(let detail) = outcome, detail.hasSuffix("ExpiredProviderToken") {
                outcome = try await post(alert, to: token, sandbox: sandbox, credentials: credentials, forceRefresh: true)
            }
            return outcome
        } catch {
            return .failed(error is URLError ? "network" : "key")
        }
    }

    private func post(
        _ alert: APNsAlert, to token: String, sandbox: Bool, credentials: APNsCredentials, forceRefresh: Bool
    ) async throws -> APNsOutcome {
        let request = try APNsRequestBuilder.request(
            for: alert, token: token, sandbox: sandbox, jwt: try jwt(for: credentials, forceRefresh: forceRefresh)
        )
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return .failed("response") }
        return APNsRequestBuilder.outcome(status: http.statusCode, body: body)
    }
}
