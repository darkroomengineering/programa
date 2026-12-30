import CryptoKit
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What leaves the Mac for the phone: the limits on how often, the words, and the request Apple's push service reads.
final class PhonePushTests: XCTestCase {
    private let workspace = UUID()
    private let surface = UUID()
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testAPromptAlertsOnlyOnce() {
        var limiter = PhonePushLimiter()
        let prompt = UUID()
        XCTAssertTrue(limiter.admit(kind: .prompt, workspaceID: workspace, surfaceID: surface, promptID: prompt, now: start))
        XCTAssertFalse(limiter.admit(
            kind: .prompt, workspaceID: workspace, surfaceID: surface, promptID: prompt, now: start.addingTimeInterval(300)
        ))
    }

    func testANewPromptInTheSameTerminalWaitsOutTheInterval() {
        var limiter = PhonePushLimiter()
        XCTAssertTrue(limiter.admit(kind: .prompt, workspaceID: workspace, surfaceID: surface, promptID: UUID(), now: start))
        XCTAssertFalse(limiter.admit(
            kind: .prompt, workspaceID: workspace, surfaceID: surface, promptID: UUID(),
            now: start.addingTimeInterval(PhonePushLimiter.promptInterval - 1)
        ))
        XCTAssertTrue(limiter.admit(
            kind: .prompt, workspaceID: workspace, surfaceID: surface, promptID: UUID(),
            now: start.addingTimeInterval(PhonePushLimiter.promptInterval)
        ))
    }

    func testTheWholeMacStaysUnderTheCap() {
        var limiter = PhonePushLimiter()
        var admitted = 0
        for _ in 0..<(PhonePushLimiter.windowLimit + 4) {
            if limiter.admit(kind: .prompt, workspaceID: UUID(), surfaceID: UUID(), promptID: UUID(), now: start) { admitted += 1 }
        }
        XCTAssertEqual(admitted, PhonePushLimiter.windowLimit)
        XCTAssertTrue(limiter.admit(
            kind: .prompt, workspaceID: UUID(), surfaceID: UUID(), promptID: UUID(),
            now: start.addingTimeInterval(PhonePushLimiter.window)
        ))
    }

    func testSummaryDropsPathsLinksAndKeys() {
        let text = "Edit /Users/frz/secret/project/app.swift or ~/notes, see https://example.com/x?token=1 and sk-abcdefghijklmnopqrstuvwxyz0123 now?"
        XCTAssertEqual(PhonePushText.summary(text), "Edit … or … see … and … now?")
    }

    func testSummaryKeepsShortQuestionsAndCutsLongOnes() {
        XCTAssertEqual(PhonePushText.summary("Use A/B testing?"), "Use … testing?")
        XCTAssertEqual(PhonePushText.summary("Ready to publish?"), "Ready to publish?")
        let long = PhonePushText.summary(String(repeating: "word ", count: 80))
        XCTAssertEqual(long.count, PhonePushText.summaryLimit)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testPhoneAlertHidesWorkspaceAndAgentPathsAndQuestionFilenames() {
        XCTAssertEqual(PhonePushText.title(workspace: "team/payroll", agent: "Claude"), "… · Claude")
        XCTAssertEqual(PhonePushText.title(workspace: "Team", agent: "a/b"), "Team · …")
        let prompt = GlobalChatPrompt(id: UUID(), kind: .question, text: "Open Payroll.pdf or 'My Records/.env' now?")
        XCTAssertEqual(PhonePushText.body(for: prompt), "Open … or … now?")
        XCTAssertEqual(prompt.text, "Open Payroll.pdf or 'My Records/.env' now?")
        XCTAssertEqual(PhonePushText.summary("Run with TOKEN=hunter2 then quit"), "Run with … then quit")
        XCTAssertEqual(PhonePushText.summary("echo hunter2 | … (Yes, No)"), "…")
        let secret = "sk-abcdefghijklmn"
        let request = GlobalChatPrompt(id: UUID(), kind: .permission, text: "", request: ApprovalRequest(tool: secret))
        XCTAssertFalse(PhonePushText.body(for: request).contains(secret))
    }

    func testPermissionBodyNamesTheToolButNotTheCommand() {
        let prompt = GlobalChatPrompt(
            id: UUID(), kind: .permission, text: "Permission to run: cat /Users/frz/key",
            request: ApprovalRequest(tool: "Bash", command: "cat /Users/frz/key")
        )
        let body = PhonePushText.body(for: prompt)
        XCTAssertTrue(body.contains("Bash"))
        XCTAssertFalse(body.contains("key"))
    }

    func testRequestCarriesTheHeadersAndPayloadAPNsReads() throws {
        let alert = APNsAlert(
            title: "App", body: "Question?", threadID: "thread", collapseID: "prompt-1",
            userInfo: ["workspaceID": "w", "surfaceID": "s"], category: "PROGRAMA_QUESTION"
        )
        let request = try APNsRequestBuilder.request(for: alert, token: "abcd", sandbox: true, jwt: "jwt", now: start)
        XCTAssertEqual(request.url?.host, "api.sandbox.push.apple.com")
        XCTAssertEqual(request.url?.path, "/3/device/abcd")
        XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "bearer jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-topic"), "com.darkroom.programa.iphone")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-collapse-id"), "prompt-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-push-type"), "alert")
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let aps = try XCTUnwrap(payload["aps"] as? [String: Any])
        XCTAssertEqual(aps["thread-id"] as? String, "thread")
        XCTAssertEqual(aps["category"] as? String, "PROGRAMA_QUESTION")
        XCTAssertEqual(payload["surfaceID"] as? String, "s")
        let production = try APNsRequestBuilder.request(for: alert, token: "abcd", sandbox: false, jwt: "jwt", now: start)
        XCTAssertEqual(production.url?.host, "api.push.apple.com")
    }

    func testAnAlertWithoutACategoryCarriesNone() throws {
        let alert = APNsAlert(title: "App", body: "Question?", threadID: "thread", collapseID: "prompt-1", userInfo: [:])
        let request = try APNsRequestBuilder.request(for: alert, token: "abcd", sandbox: false, jwt: "jwt", now: start)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNil((payload["aps"] as? [String: Any])?["category"])
    }

    func testRejectedTokensAreRecognised() {
        XCTAssertEqual(APNsRequestBuilder.outcome(status: 200, body: Data()), .sent)
        XCTAssertEqual(APNsRequestBuilder.outcome(status: 410, body: Data()), .tokenRejected)
        XCTAssertEqual(
            APNsRequestBuilder.outcome(status: 400, body: Data(#"{"reason":"BadDeviceToken"}"#.utf8)), .tokenRejected
        )
        XCTAssertEqual(
            APNsRequestBuilder.outcome(status: 403, body: Data(#"{"reason":"ExpiredProviderToken"}"#.utf8)),
            .failed("403 ExpiredProviderToken")
        )
    }

    func testProviderTokenIsAnES256JWTTheKeyVerifies() throws {
        let key = P256.Signing.PrivateKey()
        let jwt = try APNsClient.makeJWT(key: key, keyID: "ABC123DEFG", teamID: "TEAM123456", issuedAt: start)
        let parts = jwt.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ part: String) throws -> Data {
            var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            return try XCTUnwrap(Data(base64Encoded: base64))
        }
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: decode(parts[0])) as? [String: Any])
        XCTAssertEqual(header["alg"] as? String, "ES256")
        XCTAssertEqual(header["kid"] as? String, "ABC123DEFG")
        let claims = try XCTUnwrap(JSONSerialization.jsonObject(with: decode(parts[1])) as? [String: Any])
        XCTAssertEqual(claims["iss"] as? String, "TEAM123456")
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
    }
}
