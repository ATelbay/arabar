import XCTest
@testable import arabar

final class AntigravityQuotaTests: XCTestCase {
    override func tearDown() {
        AntigravityURLProtocol.handler = nil
        super.tearDown()
    }

    func testDecodesGoKeyringBase64TokenWithNanosecondExpiry() throws {
        let json = #"{"access_token":"ya29.a","token_type":"Bearer","refresh_token":"1//r","expiry":"2030-01-02T03:04:05.123456789+05:00"}"#
        let raw = "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
        let credentials = try XCTUnwrap(AntigravityAuth.decode(raw))
        XCTAssertEqual(credentials.accessToken, "ya29.a")
        XCTAssertEqual(credentials.refreshToken, "1//r")
        XCTAssertEqual(try XCTUnwrap(credentials.expiry).timeIntervalSince1970, 1_893_535_445, accuracy: 1)
        XCTAssertNil(AntigravityAuth.decode("go-keyring-base64:not-base64!"))
        XCTAssertNil(AntigravityAuth.decode(#"{"unrelated":true}"#))
    }

    func testExtractsEveryClientIdSecretCombinationFromBinary() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        // Assembled at runtime so the fixture never looks like a real credential to
        // secret scanners; the values are synthetic.
        let clientId = "123456789-" + String(repeating: "x", count: 24) + ".apps." + "googleusercontent.com"
        let secretPrefix = "GOC" + "SPX-"
        let secretA = secretPrefix + String(repeating: "a", count: 28)
        let secretB = secretPrefix + String(repeating: "b", count: 28)
        var bytes = Data([0, 1, 2])
        bytes += Data(clientId.utf8) + Data([0])
        bytes += Data(secretA.utf8) + Data([0, 9])
        bytes += Data(secretB.utf8) + Data([0])
        try bytes.write(to: url)
        let clients = AntigravityAuth.oauthClients(in: url)
        XCTAssertEqual(clients.count, 2)
        XCTAssertEqual(Set(clients.map(\.id)), [clientId])
        XCTAssertEqual(clients.map(\.secret).sorted(), [secretA, secretB])
    }

    func testExtractsClientIdAndSecretFromPackedGoRodataWithoutNullTerminators() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let clientId = "884354919052-" + String(repeating: "m", count: 32) + ".apps." + "googleusercontent.com"
        let secret = "GOC" + "SPX-" + String(repeating: "z", count: 28)
        // Go concatenates equal-length string literals in .rodata with no NUL delimiters.
        let packed = Data(("to sign in again" + clientId + "next_literal" + secret + "https://cloudcode").utf8)
        try packed.write(to: url)
        let clients = AntigravityAuth.oauthClients(in: url)
        XCTAssertEqual(clients, [GeminiOAuthClient(id: clientId, secret: secret)])
    }

    func testProjectIdIgnoresDefaultCliPlaceholder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = home.appendingPathComponent(".gemini/antigravity-cli/cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = cache.appendingPathComponent("default_project_id.txt")

        try "default-cli-project\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(AntigravityAuth.projectId(home: home))

        try "my-gcp-project\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(AntigravityAuth.projectId(home: home), "my-gcp-project")
    }

    func testParsesAgyUsageCommandGroupsAndIgnoresZeroEpochResetTimestamp() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Data(#"""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.93, "reset_time": "2030-01-08T07:00:38Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.72, "reset_time": "2030-01-01T12:00:38Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
                  ]
                }
              ]
            }
          }
        }
        """#.utf8)
        let windows = try AccountQuotaReader.parseAntigravityQuotaSummary(data: payload)
        XCTAssertEqual(windows.map(\.label), [
            "Gemini · 5h",
            "Gemini · Weekly",
            "Claude and GPT · 5h",
            "Claude and GPT · Weekly"
        ])
        XCTAssertEqual(windows[0].remainingFraction, 0.72, accuracy: 1e-9)
        XCTAssertEqual(windows[1].remainingFraction, 0.93, accuracy: 1e-9)
        XCTAssertNotNil(windows[0].resetAt)
        XCTAssertNil(windows[2].resetAt, "1970-01-01 zero epoch must not mark unused buckets as expired")
        XCTAssertNil(windows[3].resetAt)

        let snapshot = AccountQuotaSnapshot(provider: .gemini, generatedAt: now, windows: windows)
        XCTAssertEqual(try XCTUnwrap(snapshot.remainingFraction(now: now)), 0.72, accuracy: 1e-9)
    }

    func testCollapsesDuplicateModelDisplayNamesAndDropsUnnamedTabModels() throws {
        let data = Data(#"""
        {"models":{
          "gemini-2.5-flash":{"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.9}},
          "gemini-3.5-flash-lite":{"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.6,"resetTime":"2030-01-01T00:00:00Z"}},
          "tab_flash_lite_preview":{"quotaInfo":{"remainingFraction":1}}
        }}
        """#.utf8)
        let windows = try AccountQuotaReader.parseAntigravityModels(data: data)
        XCTAssertEqual(windows.map(\.label), ["Gemini 3.5 Flash Lite"])
        XCTAssertEqual(windows.first?.remainingFraction, 0.6)
        XCTAssertNotNil(windows.first?.resetAt)
    }

    func testUsesAgyUsageCLIOutputWhenAvailableAndRejectsMidFlightAccountSwitch() async throws {
        let usageJSON = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.81,"reset_time":"2030-01-01T12:00:00Z"}]}]}}}
        """#.utf8)
        let creds = AntigravityCredentials(accessToken: "ya29.a", refreshToken: "1//r1", expiry: Date().addingTimeInterval(600), client: nil)
        var forwardedProject: String?
        let reader = AccountQuotaReader(
            session: URLSession(configuration: .ephemeral),
            readAntigravity: { creds },
            runAntigravityUsage: { project in
                forwardedProject = project
                return usageJSON
            }
        )
        var quota = AccountQuotaConfiguration(provider: .gemini, enabled: true, region: "global", project: "custom-agy-proj", revision: 0)
        quota.source = GeminiQuotaSource.antigravity
        let snapshot = try await reader.fetch(configuration: quota)
        XCTAssertEqual(forwardedProject, "custom-agy-proj")
        XCTAssertEqual(snapshot.windows.map(\.label), ["Gemini · 5h"])
        XCTAssertEqual(snapshot.windows.first?.remainingFraction ?? -1, 0.81, accuracy: 1e-9)

        var currentCreds: AntigravityCredentials? = creds
        let switchingReader = AccountQuotaReader(
            session: URLSession(configuration: .ephemeral),
            readAntigravity: { currentCreds },
            runAntigravityUsage: { _ in
                currentCreds = AntigravityCredentials(accessToken: "ya29.b", refreshToken: "1//r2", expiry: Date().addingTimeInterval(600), client: nil)
                return usageJSON
            }
        )
        do {
            _ = try await switchingReader.fetch(configuration: quota)
            XCTFail("Expected credentialsChanged when agy account switches mid-refresh")
        } catch AccountQuotaError.credentialsChanged {
        }
    }

    func testDuplicateBucketIDsAcrossGroupsArePreservedAndUnboundedBucketsAreIgnored() throws {
        let payload = Data(#"""
        {
          "quotaSummary": {
            "groups": [
              {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "5h", "refreshWindowLabel": "5h", "remainingFraction": 0.5},
                {"bucketId": "unlimited", "refreshWindowLabel": "monthly"}
              ]},
              {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "5h", "refreshWindowLabel": "5h", "resetTime": "2030-01-01T00:00:00Z"}
              ]}
            ]
          }
        }
        """#.utf8)
        let windows = try AccountQuotaReader.parseAntigravityQuotaSummary(data: payload)
        XCTAssertEqual(windows.map(\.label), ["Gemini · 5h", "Claude and GPT · 5h"])
        XCTAssertEqual(windows.map(\.remainingFraction), [0.5, 0])
        XCTAssertEqual(Set(windows.map(\.id)).count, 2)
    }

    func testFetchUsageCommandJSONHandlesChildInheritingStdoutNonZeroExitAndTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeScript(name: String, body: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        // Script spawns a background child that keeps stdout open for 5s, while the parent exits immediately.
        let fastWithChild = try makeScript(name: "agy-child", body: #"""
        (sleep 5) &
        printf '{"args":"%s"}\n' "$*"
        exit 0
        """#)
        let start = Date()
        let data = await AntigravityAuth.fetchUsageCommandJSON(project: "proj-1", binary: fastWithChild, timeoutSeconds: 3)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "Must not wait for grand-child holding stdout open")
        let outputText = String(data: try XCTUnwrap(data), encoding: .utf8) ?? ""
        XCTAssertTrue(outputText.contains("--project proj-1 usage --json"), "Got: \(outputText)")

        let failing = try makeScript(name: "agy-fail", body: "echo '{}' && exit 1")
        let failResult = await AntigravityAuth.fetchUsageCommandJSON(binary: failing, timeoutSeconds: 2)
        XCTAssertNil(failResult)

        let hanging = try makeScript(name: "agy-hang", body: "sleep 10")
        let hangStart = Date()
        let hangResult = await AntigravityAuth.fetchUsageCommandJSON(binary: hanging, timeoutSeconds: 0.3)
        XCTAssertNil(hangResult)
        XCTAssertLessThan(Date().timeIntervalSince(hangStart), 2.5)
    }

    func testHTTPFallbackDiscoversProjectAndPropagatesTransientErrors() async throws {
        let validCreds = AntigravityCredentials(accessToken: "valid", refreshToken: "1//r",
                                                expiry: Date().addingTimeInterval(600), client: nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AntigravityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. Transient 503 on retrieveUserQuotaSummary must propagate as .http(503) (preserving sticky snapshot), NOT .noQuota.
        AntigravityURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix(":fetchAvailableModels") { return (200, #"{"models":{}}"#) }
            if path.hasSuffix(":retrieveUserQuotaSummary") { return (503, "{}") }
            return (500, "{}")
        }
        let transientReader = AccountQuotaReader(
            session: session,
            readAntigravity: { validCreds },
            antigravityProject: { nil },
            runAntigravityUsage: { _ in nil }
        )
        var quota = AccountQuotaConfiguration(provider: .gemini, enabled: true, region: "global", project: "", revision: 0)
        quota.source = GeminiQuotaSource.antigravity
        do {
            _ = try await transientReader.fetch(configuration: quota)
            XCTFail("Expected HTTP 503")
        } catch AccountQuotaError.http(503) {
            XCTAssertFalse(AccountQuotaError.http(503).invalidatesSnapshot)
        }

        // 2. When fetchAvailableModels & retrieveUserQuotaSummary have no windows, loadCodeAssist discovers project -> retrieveUserQuota succeeds.
        AntigravityURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix(":fetchAvailableModels") { return (200, #"{"models":{}}"#) }
            if path.hasSuffix(":retrieveUserQuotaSummary") { return (404, "{}") }
            if path.hasSuffix(":loadCodeAssist") { return (200, #"{"cloudaicompanionProject":"discovered-proj"}"#) }
            if path.hasSuffix(":retrieveUserQuota") {
                let body = try JSONSerialization.jsonObject(with: request.bodyStreamData ?? request.httpBody ?? Data()) as? [String: Any]
                XCTAssertEqual(body?["project"] as? String, "discovered-proj")
                return (200, #"{"buckets":[{"modelId":"gemini-4","remainingFraction":0.65}]}"#)
            }
            return (500, "{}")
        }
        let discoveryReader = AccountQuotaReader(
            session: session,
            readAntigravity: { validCreds },
            antigravityProject: { nil },
            runAntigravityUsage: { _ in nil }
        )
        let discovered = try await discoveryReader.fetch(configuration: quota)
        XCTAssertEqual(discovered.windows.map(\.label), ["gemini-4"])
        XCTAssertEqual(discovered.windows.first?.remainingFraction, 0.65)
    }

    func testGeminiCLIReportsUnsupportedClientAndSeparateProjectStorage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AntigravityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        AntigravityURLProtocol.handler = { _ in
            (200, #"{"ineligibleTiers":[{"reasonCode":"UNSUPPORTED_CLIENT"}]}"#)
        }
        let reader = AccountQuotaReader(session: session, runAntigravityUsage: { _ in nil })
        let creds = Data(#"{"access_token":"tok","expiry_date":4102444800000}"#.utf8)
        do {
            _ = try await reader.fetchGemini(credentials: creds, project: "")
            XCTFail("Expected geminiCLIUnsupported")
        } catch AccountQuotaError.geminiCLIUnsupported {
            XCTAssertTrue(AccountQuotaError.geminiCLIUnsupported.invalidatesSnapshot)
        }

        let suiteName = "arabar.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default source is Antigravity, and CLI vs Antigravity keep distinct project IDs.
        defaults.set("cli-only-project", forKey: "quota.gemini.project")
        defaults.set("agy-only-project", forKey: "quota.gemini.agyProject")
        let agyConfig = AccountQuotaConfiguration.load(provider: .gemini, defaults: defaults)
        XCTAssertEqual(agyConfig.source, GeminiQuotaSource.antigravity)
        XCTAssertEqual(agyConfig.project, "agy-only-project")

        defaults.set(GeminiQuotaSource.cli, forKey: "quota.gemini.source")
        let cliConfig = AccountQuotaConfiguration.load(provider: .gemini, defaults: defaults)
        XCTAssertEqual(cliConfig.source, GeminiQuotaSource.cli)
        XCTAssertEqual(cliConfig.project, "cli-only-project")
    }

    func testProviderDisplayNamesUseVendorNamesWhilePreservingStorageKeys() {
        XCTAssertEqual(Provider.claude.displayName, "Anthropic")
        XCTAssertEqual(Provider.codex.displayName, "OpenAI")
        XCTAssertEqual(Provider.gemini.displayName, "Google")
        XCTAssertEqual(Provider.kimi.displayName, "Moonshot")
        XCTAssertEqual(Provider.glm.displayName, "Z.ai")
        XCTAssertEqual(Provider.allCases.map(\.rawValue), ["claude", "codex", "gemini", "kimi", "glm"])
    }

    func testParsesModelQuotaMapAndTreatsOmittedFractionAsExhausted() throws {
        let data = Data(#"""
        {"models":{
          "gemini-3-pro":{"displayName":"Gemini 3 Pro","quotaInfo":{"remainingFraction":0.4,"resetTime":"2030-01-01T00:00:00Z"}},
          "claude-sonnet":{"displayName":"Claude Sonnet","quotaInfo":{"resetTime":"2030-01-01T00:00:00Z"}},
          "no-quota-model":{"displayName":"Hidden"}
        }}
        """#.utf8)
        let windows = try AccountQuotaReader.parseAntigravityModels(data: data)
        XCTAssertEqual(windows.map(\.label), ["Claude Sonnet", "Gemini 3 Pro"])
        XCTAssertEqual(windows.map(\.remainingFraction), [0, 0.4])
        XCTAssertNotNil(windows.first?.resetAt)
    }

    func testRefreshesWithWorkingClientPairAndQueriesAgyProject() async throws {
        var tokenAttempts: [String] = []
        var quotaRequest: URLRequest?
        AntigravityURLProtocol.handler = { request in
            if request.url?.host == "oauth2.googleapis.com" {
                let body = String(data: request.bodyStreamData ?? request.httpBody ?? Data(), encoding: .utf8) ?? ""
                tokenAttempts.append(body)
                return body.contains("client_secret=good")
                    ? (200, #"{"access_token":"fresh","expires_in":3600}"#)
                    : (401, #"{"error":"invalid_client"}"#)
            }
            quotaRequest = request
            return (200, #"{"models":{"m":{"displayName":"Model","quotaInfo":{"remainingFraction":1}}}}"#)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AntigravityURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let expired = AntigravityCredentials(accessToken: "stale", refreshToken: "1//r",
                                             expiry: Date().addingTimeInterval(-10), client: nil)
        let reader = AccountQuotaReader(
            session: session,
            readAntigravity: { expired },
            antigravityClients: { [GeminiOAuthClient(id: "id", secret: "bad"), GeminiOAuthClient(id: "id", secret: "good")] },
            antigravityProject: { "agy-project" },
            runAntigravityUsage: { _ in nil }
        )
        var quota = AccountQuotaConfiguration(provider: .gemini, enabled: true, region: "global", project: "", revision: 0)
        quota.source = GeminiQuotaSource.antigravity
        let snapshot = try await reader.fetch(configuration: quota)

        XCTAssertEqual(snapshot.windows.map(\.label), ["Model"])
        XCTAssertEqual(tokenAttempts.count, 2)
        XCTAssertEqual(quotaRequest?.url?.absoluteString, "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")
        XCTAssertEqual(quotaRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh")
        XCTAssertTrue(quotaRequest?.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("antigravity/") == true)
        let body = try XCTUnwrap(quotaRequest?.bodyStreamData ?? quotaRequest?.httpBody)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["project"] as? String, "agy-project")
    }

    func testMissingAgySignInIsReported() async {
        let reader = AccountQuotaReader(readAntigravity: { nil }, runAntigravityUsage: { _ in nil })
        var quota = AccountQuotaConfiguration(provider: .gemini, enabled: true, region: "global", project: "", revision: 0)
        quota.source = GeminiQuotaSource.antigravity
        do {
            _ = try await reader.fetch(configuration: quota)
            XCTFail("expected missingAntigravityLogin")
        } catch AccountQuotaError.missingAntigravityLogin {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}

private extension URLRequest {
    /// URLProtocol receives POST bodies as a stream.
    var bodyStreamData: Data? {
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private final class AntigravityURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
