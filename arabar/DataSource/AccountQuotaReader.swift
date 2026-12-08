import Foundation
import CoreFoundation

enum AccountQuotaError: LocalizedError {
    case disabled, missingKey, missingGeminiLogin, missingGeminiClient, geminiCLIUnsupported, credentialsChanged, unauthorized, missingProject, noQuota, invalidResponse
    /// Kimi Code CLI is set up but its short-lived token has expired and no API key is saved.
    case kimiCLITokenExpired
    /// Antigravity (agy) source selected but no saved agy sign-in / OAuth client was found.
    case missingAntigravityLogin, missingAntigravityClient
    case http(Int)

    var invalidatesSnapshot: Bool {
        switch self {
        case .disabled, .missingKey, .missingGeminiLogin, .missingGeminiClient, .geminiCLIUnsupported,
             .credentialsChanged, .unauthorized, .noQuota, .missingAntigravityLogin, .missingAntigravityClient:
            return true
        case .missingProject, .invalidResponse, .http, .kimiCLITokenExpired: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .disabled: return "Connect your account in Settings → Providers."
        case .missingKey: return "Sign in with Kimi Code CLI or add a coding-plan API key in Settings → Providers."
        case .missingAntigravityLogin: return "No Antigravity sign-in found. Run `agy` and sign in with Google, then refresh."
        case .missingAntigravityClient: return "Could not refresh the Antigravity sign-in: the agy executable was not found. Run `agy` once to refresh it."
        case .kimiCLITokenExpired: return "Kimi Code CLI sign-in is idle (its token lasts ~15 min). Run `kimi` to refresh it, or add a Kimi Code API key in Settings → Providers → Moonshot."
        case .missingGeminiLogin: return "Sign in with Google in Gemini CLI first. A readable ~/.gemini/oauth_creds.json is required."
        case .missingGeminiClient: return "Could not locate Gemini CLI’s Google login configuration. Install Gemini CLI through npm or Homebrew, then reconnect."
        case .geminiCLIUnsupported: return "Google discontinued Gemini CLI for individual accounts. Switch Source to Antigravity (agy), or enter a Workspace/GCP project ID."
        case .credentialsChanged: return "Google sign-in changed while refreshing. Refresh account limits again."
        case .unauthorized: return "Access rejected or expired. Reconnect your account in Settings → Providers."
        case .missingProject: return "Google did not return a project. Enter your Code Assist project ID in Settings."
        case .noQuota: return "The account returned no supported quota data. Check your plan and account dashboard."
        case .invalidResponse: return "The provider returned an unrecognized quota response."
        case .http(let code): return "Could not refresh account limits (HTTP \(code))."
        }
    }
}

/// Reads account quotas only. No prompts, token logs, or inference requests are involved.
actor AccountQuotaReader {
    #if arch(arm64)
    private static let geminiCLIUserAgent = "GeminiCLI/0.36.0 (darwin; arm64)"
    #else
    private static let geminiCLIUserAgent = "GeminiCLI/0.36.0 (darwin; x64)"
    #endif

    private let session: URLSession
    private let readGeminiCredentials: () throws -> Data
    private let readKimiCLI: () -> KimiCodeCLIAuth?
    private let readKey: (String) -> String?
    private let readAntigravity: () -> AntigravityCredentials?
    private let antigravityClients: () -> [GeminiOAuthClient]
    private let antigravityProject: () -> String?
    private let runAntigravityUsage: (String) async -> Data?
    private var antigravityToken: (refreshToken: String, token: String, expiresAt: Date)?
    private var antigravityClient: GeminiOAuthClient?
    private var antigravityFetches: [String: (id: UUID, task: Task<AccountQuotaSnapshot, Error>)] = [:]
    private var geminiToken: (credentials: Data, token: String, expiresAt: Date)?
    private var geminiRefreshes: [Data: (id: UUID, task: Task<(token: String, expiresAt: Date), Error>)] = [:]

    init(session: URLSession = .shared, readGeminiCredentials: @escaping () throws -> Data = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/oauth_creds.json")
        return try Data(contentsOf: url)
    }, readKimiCLI: @escaping () -> KimiCodeCLIAuth? = { KimiCodeCLIAuth.load() },
         readKey: @escaping (String) -> String? = { KeychainStore.get(account: $0) },
         readAntigravity: @escaping () -> AntigravityCredentials? = { AntigravityAuth.readCredentials() },
         antigravityClients: @escaping () -> [GeminiOAuthClient] = {
             AntigravityAuth.oauthClients(in: AntigravityAuth.binaryURL())
         },
         antigravityProject: @escaping () -> String? = { AntigravityAuth.projectId() },
         runAntigravityUsage: @escaping (String) async -> Data? = {
             await AntigravityAuth.fetchUsageCommandJSON(project: $0)
         }) {
        self.session = session
        self.readGeminiCredentials = readGeminiCredentials
        self.readKimiCLI = readKimiCLI
        self.readKey = readKey
        self.readAntigravity = readAntigravity
        self.antigravityClients = antigravityClients
        self.antigravityProject = antigravityProject
        self.runAntigravityUsage = runAntigravityUsage
    }

    func fetch(configuration: AccountQuotaConfiguration) async throws -> AccountQuotaSnapshot {
        guard configuration.enabled else { throw AccountQuotaError.disabled }
        switch configuration.provider {
        case .gemini where configuration.source == GeminiQuotaSource.antigravity:
            return try await fetchAntigravity(project: configuration.project)
        case .gemini:
            guard let data = try? readGeminiCredentials() else { throw AccountQuotaError.missingGeminiLogin }
            let snapshot = try await fetchGemini(credentials: data, project: configuration.project)
            // A CLI logout/account switch can happen while the network request is in flight.
            // Never publish that previous login's quota under the current connection.
            guard let current = try? readGeminiCredentials(), current == data else {
                throw AccountQuotaError.credentialsChanged
            }
            return snapshot
        case .kimi:
            let cli = readKimiCLI()
            let key = readKey(configuration.keychainAccount).flatMap { $0.isEmpty ? nil : $0 }
            // Prefer the CLI's live login; a rejected token falls through to the API key.
            if let cli, let token = cli.validToken() {
                do {
                    return try await fetchKimi(baseURL: cli.baseURL, bearer: token)
                } catch AccountQuotaError.unauthorized where key != nil {}
            }
            guard let key else {
                throw cli == nil ? AccountQuotaError.missingKey : AccountQuotaError.kimiCLITokenExpired
            }
            return try await fetchKeyQuota(provider: .kimi, key: key, region: configuration.region)
        case .glm:
            guard let key = readKey(configuration.keychainAccount), !key.isEmpty else {
                throw AccountQuotaError.missingKey
            }
            return try await fetchKeyQuota(provider: configuration.provider, key: key, region: configuration.region)
        case .claude, .codex:
            throw AccountQuotaError.noQuota
        }
    }

    func fetchKeyQuota(provider: Provider, key: String, region: String) async throws -> AccountQuotaSnapshot {
        let url: String
        let authorization: String
        switch provider {
        case .kimi:
            return try await fetchKimi(
                baseURL: region == "china" ? KimiCodeCLIAuth.mainlandBaseURL : KimiCodeCLIAuth.globalBaseURL,
                bearer: key
            )
        case .glm:
            let host = region == "china" ? "open.bigmodel.cn" : "api.z.ai"
            url = "https://\(host)/api/monitor/usage/quota/limit"
            // Z.ai's official quota plugin uses the raw key, without a Bearer prefix.
            authorization = key
        default: throw AccountQuotaError.noQuota
        }
        let data = try await request(url: url, authorization: authorization)
        return try Self.parse(data: data, provider: provider, now: Date())
    }

    private func fetchKimi(baseURL: String, bearer: String) async throws -> AccountQuotaSnapshot {
        let data = try await request(url: baseURL + "/usages", authorization: "Bearer \(bearer)")
        return try Self.parse(data: data, provider: .kimi, now: Date())
    }

    func fetchGemini(credentials: Data, project: String) async throws -> AccountQuotaSnapshot {
        let token = try await googleAccessToken(credentials: credentials)
        do {
            return try await googleQuota(token: token, project: project)
        } catch AccountQuotaError.unauthorized {
            let refreshed = try await googleAccessToken(credentials: credentials, rejectedToken: token)
            return try await googleQuota(token: refreshed, project: project)
        }
    }

    private func googleQuota(token: String, project: String) async throws -> AccountQuotaSnapshot {
        let base = "https://cloudcode-pa.googleapis.com/v1internal:"
        var projectID = project.trimmingCharacters(in: .whitespacesAndNewlines)
        if projectID.isEmpty {
            let data = try await request(
                url: base + "loadCodeAssist",
                authorization: "Bearer \(token)",
                body: [
                    "metadata": ["ideType": "IDE_UNSPECIFIED", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"],
                    "mode": "HEALTH_CHECK"
                ],
                userAgent: Self.geminiCLIUserAgent
            )
            let object = try Self.object(data)
            projectID = object["cloudaicompanionProject"] as? String ?? ""
            if projectID.isEmpty,
               let ineligible = object["ineligibleTiers"] as? [[String: Any]],
               ineligible.contains(where: { ($0["reasonCode"] as? String) == "UNSUPPORTED_CLIENT" }) {
                throw AccountQuotaError.geminiCLIUnsupported
            }
        }
        guard !projectID.isEmpty else { throw AccountQuotaError.missingProject }
        let data = try await request(
            url: base + "retrieveUserQuota",
            authorization: "Bearer \(token)",
            body: ["project": projectID],
            userAgent: Self.geminiCLIUserAgent
        )
        return try Self.parse(data: data, provider: .gemini, now: Date())
    }

    private func googleAccessToken(credentials: Data, rejectedToken: String? = nil) async throws -> String {
        if let cached = geminiToken, cached.credentials == credentials,
           cached.token != rejectedToken, cached.expiresAt.timeIntervalSinceNow > 60 { return cached.token }
        guard let object = try? Self.object(credentials) else { throw AccountQuotaError.missingGeminiLogin }
        if rejectedToken == nil, let token = object["access_token"] as? String, !token.isEmpty,
           let expiry = Self.number(object["expiry_date"]), expiry / 1000 > Date().timeIntervalSince1970 + 60 {
            return token
        }
        // Actors are reentrant at network awaits. Share refreshes for the same login,
        // including callers whose old-token rejection arrives after a refresh started.
        let refresh: (id: UUID, task: Task<(token: String, expiresAt: Date), Error>)
        if let pending = geminiRefreshes[credentials] {
            refresh = pending
        } else {
            refresh = (UUID(), Task { try await self.refreshGoogleToken(credentials: credentials) })
            geminiRefreshes[credentials] = refresh
        }
        do {
            let result = try await refresh.task.value
            if geminiRefreshes[credentials]?.id == refresh.id {
                geminiRefreshes[credentials] = nil
                geminiToken = (credentials, result.token, result.expiresAt)
            }
            return result.token
        } catch {
            if geminiRefreshes[credentials]?.id == refresh.id { geminiRefreshes[credentials] = nil }
            throw error
        }
    }

    // MARK: - Antigravity (agy)

    private func fetchAntigravity(project: String) async throws -> AccountQuotaSnapshot {
        let key = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let fetchOp: (id: UUID, task: Task<AccountQuotaSnapshot, Error>)
        if let pending = antigravityFetches[key] {
            fetchOp = pending
        } else {
            fetchOp = (UUID(), Task { try await self.performFetchAntigravity(explicitProject: key) })
            antigravityFetches[key] = fetchOp
        }
        do {
            let snapshot = try await fetchOp.task.value
            if antigravityFetches[key]?.id == fetchOp.id { antigravityFetches[key] = nil }
            return snapshot
        } catch {
            if antigravityFetches[key]?.id == fetchOp.id { antigravityFetches[key] = nil }
            throw error
        }
    }

    private func performFetchAntigravity(explicitProject: String) async throws -> AccountQuotaSnapshot {
        let readCreds = readAntigravity
        guard let credentials = await Task.detached(operation: readCreds).value else {
            throw AccountQuotaError.missingAntigravityLogin
        }

        // Prefer `agy usage --json` when available: it handles Antigravity's AICode/Mendel
        // routing for Gemini 4 + Claude/GPT quota groups without duplicating internal flags.
        if let usageData = await runAntigravityUsage(explicitProject),
           let windows = try? Self.parseAntigravityQuotaSummary(data: usageData),
           !windows.isEmpty {
            try await verifyAntigravityLoginUnchanged(initial: credentials)
            return AccountQuotaSnapshot(provider: .gemini, generatedAt: Date(), windows: windows)
        }

        let projectID = explicitProject.isEmpty ? antigravityProject() : explicitProject
        let token = try await antigravityAccessToken(credentials)
        let snapshot: AccountQuotaSnapshot
        do {
            snapshot = try await antigravityQuota(token: token, project: projectID)
        } catch AccountQuotaError.unauthorized {
            let refreshed = try await antigravityAccessToken(credentials, rejectedToken: token)
            snapshot = try await antigravityQuota(token: refreshed, project: projectID)
        }
        try await verifyAntigravityLoginUnchanged(initial: credentials)
        return snapshot
    }

    private func verifyAntigravityLoginUnchanged(initial: AntigravityCredentials) async throws {
        let readCreds = readAntigravity
        guard let current = await Task.detached(operation: readCreds).value else {
            throw AccountQuotaError.credentialsChanged
        }
        if let initialRefresh = initial.refreshToken {
            guard current.refreshToken == initialRefresh else { throw AccountQuotaError.credentialsChanged }
        } else {
            guard current.accessToken == initial.accessToken else { throw AccountQuotaError.credentialsChanged }
        }
    }

    /// agy's own model / group quotas over Cloud Code HTTP; requires an `antigravity/<version>`
    /// User-Agent or Cloud Code rejects the call with 403 PERMISSION_DENIED.
    /// Does not swallow `.unauthorized`, network, or 5xx errors so token refresh retry and
    /// sticky snapshot TTL preservation work reliably.
    private func antigravityQuota(token: String, project: String?) async throws -> AccountQuotaSnapshot {
        let ua = AntigravityAuth.userAgent
        let body: [String: Any] = project.map { ["project": $0] } ?? [:]
        let models = try await request(
            url: AntigravityAuth.quotaBaseURL + "fetchAvailableModels",
            authorization: "Bearer \(token)",
            body: body,
            userAgent: ua
        )
        let modelWindows = try Self.parseAntigravityModels(data: models)
        if !modelWindows.isEmpty {
            return AccountQuotaSnapshot(provider: .gemini, generatedAt: Date(), windows: modelWindows)
        }

        do {
            let summaryData = try await request(
                url: AntigravityAuth.quotaBaseURL + "retrieveUserQuotaSummary",
                authorization: "Bearer \(token)",
                body: body,
                userAgent: ua
            )
            if let summaryWindows = try? Self.parseAntigravityQuotaSummary(data: summaryData),
               !summaryWindows.isEmpty {
                return AccountQuotaSnapshot(provider: .gemini, generatedAt: Date(), windows: summaryWindows)
            }
        } catch AccountQuotaError.http(404), AccountQuotaError.invalidResponse {
            // Endpoint absent or unrecognized payload: fall through to Code Assist buckets.
        }

        var resolvedProject = project
        if resolvedProject == nil {
            let assistData = try await request(
                url: AntigravityAuth.quotaBaseURL + "loadCodeAssist",
                authorization: "Bearer \(token)",
                body: ["metadata": ["ideType": "ANTIGRAVITY"]],
                userAgent: ua
            )
            let assistObj = try Self.object(assistData)
            if let discovered = assistObj["cloudaicompanionProject"] as? String, !discovered.isEmpty {
                resolvedProject = discovered
            }
        }
        guard let resolvedProject else { throw AccountQuotaError.noQuota }
        let buckets = try await request(
            url: AntigravityAuth.quotaBaseURL + "retrieveUserQuota",
            authorization: "Bearer \(token)",
            body: ["project": resolvedProject],
            userAgent: ua
        )
        return try Self.parse(data: buckets, provider: .gemini, now: Date())
    }

    private func antigravityAccessToken(_ credentials: AntigravityCredentials, rejectedToken: String? = nil) async throws -> String {
        if rejectedToken == nil, let token = credentials.validAccessToken() { return token }
        guard let refreshToken = credentials.refreshToken else { throw AccountQuotaError.missingAntigravityLogin }
        if let cached = antigravityToken, cached.refreshToken == refreshToken, cached.token != rejectedToken,
           cached.expiresAt.timeIntervalSinceNow > 60 {
            return cached.token
        }
        // The client that issued agy's token is unknown up front; try the remembered one,
        // then any stored alongside the token, then every pair found in the agy executable.
        var candidates: [GeminiOAuthClient] = [antigravityClient, credentials.client].compactMap { $0 }
        if candidates.isEmpty { candidates = antigravityClients() }
        guard !candidates.isEmpty else { throw AccountQuotaError.missingAntigravityClient }
        for client in candidates {
            guard let data = try? await request(url: "https://oauth2.googleapis.com/token", authorization: nil, body: [
                "grant_type": "refresh_token", "refresh_token": refreshToken,
                "client_id": client.id, "client_secret": client.secret
            ], formEncoded: true),
                let response = try? Self.object(data),
                let token = response["access_token"] as? String, !token.isEmpty,
                let lifetime = Self.number(response["expires_in"]), lifetime > 0 else { continue }
            antigravityClient = client
            antigravityToken = (refreshToken, token, Date().addingTimeInterval(lifetime))
            return token
        }
        // A remembered client that stopped working: retry the full list once.
        if antigravityClient != nil {
            antigravityClient = nil
            return try await antigravityAccessToken(credentials, rejectedToken: rejectedToken)
        }
        throw AccountQuotaError.unauthorized
    }

    /// Parses `agy usage --json` (`command.data.groups`) as well as Cloud Code / AICode
    /// `QuotaSummary` responses (`quotaSummary.groups` or top-level `groups` / `buckets`).
    static func parseAntigravityQuotaSummary(data: Data) throws -> [AccountQuotaWindow] {
        let root = try jsonObjectAllowingTrailingJSONLine(data)
        if let status = root["status"] as? String, status != "SUCCESS" {
            throw AccountQuotaError.invalidResponse
        }
        let summary: [String: Any]
        if let command = root["command"] as? [String: Any],
           let commandData = command["data"] as? [String: Any] {
            summary = commandData
        } else if let nested = root["quotaSummary"] as? [String: Any] {
            summary = nested
        } else {
            summary = root
        }

        var windows: [AccountQuotaWindow] = []
        var seen: Set<String> = []
        let groups = summary["groups"] as? [[String: Any]] ?? []
        for (groupIndex, group) in groups.enumerated() {
            let rawGroup = ((group["name"] as? String) ?? (group["displayName"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let shortGroup = shortenAntigravityGroupName(rawGroup)
            var groupEntries: [(priority: Int, index: Int, window: AccountQuotaWindow)] = []

            for (bucketIndex, bucket) in (group["buckets"] as? [[String: Any]] ?? []).enumerated() {
                if bucket["disabled"] as? Bool == true { continue }
                guard let remaining = quotaSummaryRemaining(bucket) else { continue }
                let rawWindow = (bucket["window"] as? String) ?? (bucket["refreshWindowLabel"] as? String) ?? ""
                let rawName = (bucket["name"] as? String) ?? (bucket["displayName"] as? String) ?? ""
                let (windowLabel, priority) = formatAntigravityWindowLabel(window: rawWindow, name: rawName)
                let label = shortGroup.isEmpty ? windowLabel : "\(shortGroup) · \(windowLabel)"
                let rawID = (bucket["id"] as? String) ?? (bucket["bucketId"] as? String) ?? "b\(bucketIndex)"
                let id = "agy-g\(groupIndex)-\(rawID)"
                guard seen.insert(id).inserted else { continue }
                let resetAt = date(bucket["reset_time"] ?? bucket["resetTime"])
                groupEntries.append((priority, bucketIndex, .init(id: id, label: label, remainingFraction: remaining, resetAt: resetAt)))
            }

            groupEntries.sort { lhs, rhs in
                lhs.priority != rhs.priority ? lhs.priority < rhs.priority : lhs.index < rhs.index
            }
            windows.append(contentsOf: groupEntries.map(\.window))
        }

        if windows.isEmpty {
            for (bucketIndex, bucket) in (summary["buckets"] as? [[String: Any]] ?? []).enumerated() {
                if bucket["disabled"] as? Bool == true { continue }
                guard let remaining = quotaSummaryRemaining(bucket) else { continue }
                let rawWindow = (bucket["window"] as? String) ?? (bucket["refreshWindowLabel"] as? String) ?? ""
                let rawName = (bucket["name"] as? String) ?? (bucket["displayName"] as? String)
                    ?? ((bucket["model"] as? [String: Any])?["displayName"] as? String) ?? "Quota"
                let (label, _) = formatAntigravityWindowLabel(window: rawWindow, name: rawName)
                let rawID = (bucket["id"] as? String) ?? (bucket["bucketId"] as? String) ?? "b\(bucketIndex)"
                let id = "agy-" + rawID
                if seen.insert(id).inserted {
                    windows.append(.init(id: id, label: label, remainingFraction: remaining,
                                         resetAt: date(bucket["reset_time"] ?? bucket["resetTime"])))
                }
            }
        }
        return windows
    }

    private static func quotaSummaryRemaining(_ bucket: [String: Any]) -> Double? {
        if let raw = bucket["remaining_fraction"] ?? bucket["remainingFraction"] {
            return fraction(raw)
        }
        // In proto3 JSON an exhausted scalar remainingFraction (0.0) is omitted while the
        // bucket still carries a reset timestamp; an unconfigured/unlimited bucket without
        // either field must not be fabricated as 0%.
        let hasReset = (bucket["reset_time"] ?? bucket["resetTime"]) != nil
        if hasReset && bucket["remaining_amount"] == nil && bucket["remainingAmount"] == nil {
            return 0
        }
        return nil
    }

    private static func shortenAntigravityGroupName(_ name: String) -> String {
        for suffix in [" Models", " models"] where name.hasSuffix(suffix) && name.count > suffix.count {
            return String(name.dropLast(suffix.count))
        }
        return name
    }

    private static func formatAntigravityWindowLabel(window: String, name: String) -> (label: String, priority: Int) {
        let trimmedWindow = window.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmedWindow.lowercased() {
        case "5h": return ("5h", 0)
        case "daily", "24h", "1d": return ("Daily", 1)
        case "weekly", "7d", "1w": return ("Weekly", 2)
        case "monthly", "30d": return ("Monthly", 3)
        case "" :
            var cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            for suffix in [" Limit Remaining", " Remaining"] where cleaned.hasSuffix(suffix) && cleaned.count > suffix.count {
                cleaned = String(cleaned.dropLast(suffix.count))
                break
            }
            if cleaned.caseInsensitiveCompare("Five Hour") == .orderedSame { return ("5h", 0) }
            if cleaned.caseInsensitiveCompare("Weekly") == .orderedSame { return ("Weekly", 2) }
            return (cleaned.isEmpty ? "Quota" : cleaned, 4)
        default:
            return (trimmedWindow, 4)
        }
    }

    private static func jsonObjectAllowingTrailingJSONLine(_ data: Data) throws -> [String: Any] {
        if let direct = try? object(data) { return direct }
        if let text = String(data: data, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("{"), let parsed = try? object(Data(trimmed.utf8)) {
                    return parsed
                }
            }
        }
        throw AccountQuotaError.invalidResponse
    }

    /// Tolerant reader for `fetchAvailableModels`: any object carrying `quotaInfo` is one
    /// quota row, labelled by its display name, model id or map key. In proto3 JSON a zero
    /// `remainingFraction` is omitted, so a quotaInfo without it means an exhausted quota.
    /// Multiple model IDs that alias to the same display label are collapsed to the tightest quota.
    static func parseAntigravityModels(data: Data) throws -> [AccountQuotaWindow] {
        let root = try object(data)
        struct RawModelWindow {
            let id: String
            let label: String
            let remaining: Double
            let resetAt: Date?
            let isUnnamedTabModel: Bool
        }
        var collected: [RawModelWindow] = []
        var seenIDs: Set<String> = []
        func visit(_ value: Any, key: String?) {
            if let dict = value as? [String: Any] {
                if let quota = dict["quotaInfo"] as? [String: Any] {
                    let remaining = quota["remainingFraction"] == nil ? 0 : fraction(quota["remainingFraction"])
                    let displayName = (dict["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    let label = displayName ?? (dict["modelId"] as? String)
                        ?? (dict["model"] as? String) ?? key ?? "Model quota"
                    let id = "agy-" + ((dict["modelId"] as? String) ?? key ?? label)
                    let isUnnamedTab = displayName == nil && (key?.hasPrefix("tab_") == true)
                    if let remaining, seenIDs.insert(id).inserted {
                        collected.append(.init(id: id, label: label, remaining: remaining,
                                               resetAt: date(quota["resetTime"]), isUnnamedTabModel: isUnnamedTab))
                    }
                    return
                }
                for (childKey, child) in dict { visit(child, key: childKey) }
            } else if let array = value as? [Any] {
                for element in array { visit(element, key: nil) }
            }
        }
        visit(root, key: nil)
        let hasNamedModels = collected.contains { !$0.isUnnamedTabModel }
        let filtered = (hasNamedModels ? collected.filter { !$0.isUnnamedTabModel } : collected)
            .sorted { lhs, rhs in
                lhs.label != rhs.label ? lhs.label < rhs.label : lhs.id < rhs.id
            }

        var byLabel: [String: AccountQuotaWindow] = [:]
        for item in filtered {
            let candidate = AccountQuotaWindow(id: item.id, label: item.label,
                                               remainingFraction: item.remaining, resetAt: item.resetAt)
            if let existing = byLabel[item.label] {
                if item.remaining < existing.remainingFraction
                    || (item.remaining == existing.remainingFraction && existing.resetAt == nil && item.resetAt != nil) {
                    byLabel[item.label] = candidate
                }
            } else {
                byLabel[item.label] = candidate
            }
        }
        return byLabel.values.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    private func refreshGoogleToken(credentials: Data) async throws -> (token: String, expiresAt: Date) {
        let object = try Self.object(credentials)
        guard let refreshToken = object["refresh_token"] as? String, !refreshToken.isEmpty else {
            throw AccountQuotaError.missingGeminiLogin
        }
        // Use the installed CLI's OAuth configuration; refreshed access tokens stay in memory.
        let client = try GeminiOAuthClient.load(credentials: object)
        let data = try await request(url: "https://oauth2.googleapis.com/token", authorization: nil, body: [
            "grant_type": "refresh_token", "refresh_token": refreshToken,
            "client_id": client.id,
            "client_secret": client.secret
        ], formEncoded: true)
        let response = try Self.object(data)
        guard let token = response["access_token"] as? String, !token.isEmpty,
              let lifetime = Self.number(response["expires_in"]), lifetime > 0 else {
            throw AccountQuotaError.unauthorized
        }
        return (token, Date().addingTimeInterval(lifetime))
    }

    private func request(url: String, authorization: String?, body: [String: Any]? = nil,
                         formEncoded: Bool = false, userAgent: String = "arabar/1.0") async throws -> Data {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpMethod = "POST"
            if formEncoded {
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
                let encoded = body.sorted { $0.key < $1.key }.map { key, value in
                    let value = String(describing: value).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
                    return "\(key)=\(value)"
                }.joined(separator: "&")
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data(encoded.utf8)
            } else {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AccountQuotaError.invalidResponse }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw AccountQuotaError.unauthorized
        }
        if formEncoded, response.statusCode == 400,
           let error = try? Self.object(data)["error"] as? String, error == "invalid_grant" {
            throw AccountQuotaError.unauthorized
        }
        guard (200..<300).contains(response.statusCode) else { throw AccountQuotaError.http(response.statusCode) }
        return data
    }

    // Schemas: Google Gemini CLI code_assist/types.ts; MoonshotAI/kimi-code managed-usage.ts;
    // zai-org/zai-coding-plugins glm-plan-usage/scripts/query-usage.mjs.
    static func parse(data: Data, provider: Provider, now: Date) throws -> AccountQuotaSnapshot {
        let root = try object(data)
        var windows: [AccountQuotaWindow] = []
        switch provider {
        case .gemini:
            for (index, bucket) in (root["buckets"] as? [[String: Any]] ?? []).enumerated() {
                guard let remaining = fraction(bucket["remainingFraction"]) else { continue }
                let model = bucket["modelId"] as? String ?? "Account quota"
                windows.append(.init(id: "bucket-\(index)", label: model, remainingFraction: remaining,
                                     resetAt: date(bucket["resetTime"])))
            }
        case .kimi:
            // Current Kimi Code shape (kimi-code managed-usage.ts):
            // { usages: { limit_5h: { used_ratio, reset_time }, limit_7d, limit_month_total, limit_month_code } }
            if let usages = root["usages"] as? [String: Any] {
                let entries = [("limit_5h", "5h"), ("limit_7d", "Weekly"),
                               ("limit_month_total", "Monthly total"), ("limit_month_code", "Monthly code")]
                for (key, label) in entries {
                    guard let entry = usages[key] as? [String: Any],
                          let used = fraction(entry["used_ratio"]) else { continue }
                    windows.append(.init(id: key, label: label, remainingFraction: 1 - used,
                                         resetAt: date(entry["reset_time"])))
                }
            }
            // Legacy kimi-cli shape: { usage: {...}, limits: [...] }. The live API returns both
            // shapes for the same quotas, so read it only when the current shape had nothing.
            guard windows.isEmpty else { break }
            if let usage = root["usage"] as? [String: Any], let remaining = remaining(usage) {
                windows.append(.init(id: "weekly", label: usage["name"] as? String ?? "Weekly",
                                     remainingFraction: remaining, resetAt: date(usage["resetTime"])))
            }
            for (index, limit) in (root["limits"] as? [[String: Any]] ?? []).enumerated() {
                guard let detail = limit["detail"] as? [String: Any], let remaining = remaining(detail) else { continue }
                let label = limit["name"] as? String ?? kimiWindowLabel(limit["window"]) ?? "Account limit"
                windows.append(.init(id: "limit-\(index)", label: label, remainingFraction: remaining,
                                     resetAt: date(detail["resetTime"])))
            }
        case .glm:
            if let code = number(root["code"]), code == 401 || code == 403 { throw AccountQuotaError.unauthorized }
            if root["success"] as? Bool == false { throw AccountQuotaError.invalidResponse }
            if let code = number(root["code"]), code != 200 && code != 0 { throw AccountQuotaError.invalidResponse }
            let payload = root["data"] as? [String: Any] ?? root
            for (index, limit) in (payload["limits"] as? [[String: Any]] ?? []).enumerated() {
                let type = limit["type"] as? String ?? ""
                guard ["TOKENS_LIMIT", "CREDIT_LIMIT", "TIME_LIMIT"].contains(type) else { continue }
                let remaining: Double?
                if let percent = number(limit["percentage"]), (0...100).contains(percent) {
                    remaining = 1 - percent / 100
                } else if let used = number(limit["currentValue"]), let total = number(limit["usage"]), total > 0, used >= 0 {
                    remaining = max(0, 1 - used / total)
                } else { remaining = nil }
                guard let remaining else { continue }
                let label = glmWindowLabel(limit, type: type)
                windows.append(.init(id: "limit-\(index)", label: label, remainingFraction: remaining,
                                     resetAt: date(limit["nextResetTime"])))
            }
        case .claude, .codex: throw AccountQuotaError.noQuota
        }
        guard !windows.isEmpty else { throw AccountQuotaError.noQuota }
        return AccountQuotaSnapshot(provider: provider, generatedAt: now, windows: windows)
    }

    private static func remaining(_ object: [String: Any]) -> Double? {
        guard let limit = number(object["limit"]), limit > 0 else { return nil }
        if let used = number(object["used"]), used >= 0 { return max(0, 1 - used / limit) }
        if let remaining = number(object["remaining"]), remaining >= 0 { return min(1, remaining / limit) }
        return nil // Missing usage must never become a fabricated 100% remaining.
    }

    private static func kimiWindowLabel(_ raw: Any?) -> String? {
        guard let window = raw as? [String: Any], let duration = number(window["duration"]),
              duration > 0, duration < 1_000_000 else { return nil }
        switch window["timeUnit"] as? String {
        case "TIME_UNIT_MINUTE": return duration.truncatingRemainder(dividingBy: 60) == 0 ? "\(Int(duration / 60))h" : "\(Int(duration))m"
        case "TIME_UNIT_HOUR": return "\(Int(duration))h"
        case "TIME_UNIT_DAY": return "\(Int(duration))d"
        case "TIME_UNIT_WEEK": return "\(Int(duration))w"
        default: return nil
        }
    }

    private static func glmWindowLabel(_ limit: [String: Any], type: String) -> String {
        if type == "TIME_LIMIT" { return "Monthly tools" }
        if let count = number(limit["number"]), count > 0, count < 1_000_000 {
            switch number(limit["unit"]) {
            case 3: return "\(Int(count))h"
            case 6: return "\(Int(count))w"
            default: break
            }
        }
        return type == "TOKENS_LIMIT" ? "5h" : "Coding quota"
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountQuotaError.invalidResponse
        }
        return value
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func fraction(_ value: Any?) -> Double? {
        guard let value = number(value), (0...1).contains(value) else { return nil }
        return value
    }

    private static func date(_ value: Any?) -> Date? {
        if let milliseconds = number(value), milliseconds > 0 {
            return Date(timeIntervalSince1970: milliseconds / 1000)
        }
        guard let value = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: value) {
            return parsed.timeIntervalSince1970 > 0 ? parsed : nil
        }
        formatter.formatOptions = [.withInternetDateTime]
        if let parsed = formatter.date(from: value) {
            return parsed.timeIntervalSince1970 > 0 ? parsed : nil
        }
        // Go marshals time.Time with nanoseconds, which ISO8601DateFormatter rejects.
        if let dot = value.firstIndex(of: "."),
           let zone = value[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }),
           let parsed = formatter.date(from: String(value[..<dot]) + String(value[zone...])) {
            return parsed.timeIntervalSince1970 > 0 ? parsed : nil
        }
        return nil
    }
}
