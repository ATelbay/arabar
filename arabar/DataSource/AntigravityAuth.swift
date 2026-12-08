import Foundation

/// Read-only access to the Antigravity CLI (`agy`) Google sign-in.
///
/// agy saves its OAuth token with zalando/go-keyring, which on macOS writes a generic
/// password (service "gemini", account "antigravity") through `/usr/bin/security`. Reading
/// it back through the same tool therefore needs no extra Keychain approval. Google does not
/// rotate refresh tokens, so refreshing the access token in memory never signs agy out;
/// arabar never writes the item back.
struct AntigravityCredentials: Equatable {
    let accessToken: String?
    let refreshToken: String?
    let expiry: Date?
    /// Present only if agy stored the client alongside the token.
    let client: GeminiOAuthClient?

    func validAccessToken(now: Date = Date()) -> String? {
        guard let accessToken, !accessToken.isEmpty, let expiry,
              expiry.timeIntervalSince(now) > 60 else { return nil }
        return accessToken
    }
}

enum AntigravityAuth {
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let quotaBaseURL = "https://daily-cloudcode-pa.googleapis.com/v1internal:"
    private static let fallbackVersion = "1.5.26"
    private static let detectedVersion: String = {
        guard let binary = binaryURL() else { return fallbackVersion }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--version"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return fallbackVersion }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let raw = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              let match = raw.range(of: #"[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression) else {
            return fallbackVersion
        }
        return String(raw[match])
    }()
    static var userAgent: String {
        #if arch(arm64)
        return "antigravity/\(detectedVersion) darwin/arm64"
        #else
        return "antigravity/\(detectedVersion) darwin/amd64"
        #endif
    }
    private static let placeholderProjectIDs: Set<String> = ["default-cli-project"]

    // MARK: - Keychain

    /// True when agy has a saved sign-in. Reads attributes only (no secret).
    static func hasSavedLogin() -> Bool {
        runSecurity(["find-generic-password", "-s", keychainService, "-a", keychainAccount]) != nil
    }

    static func readCredentials() -> AntigravityCredentials? {
        guard let raw = runSecurity(["find-generic-password", "-w", "-s", keychainService, "-a", keychainAccount]) else {
            return nil
        }
        return decode(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func runSecurity(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Accepts go-keyring's encodings (`go-keyring-base64:` / `go-keyring-encoded:` hex) and
    /// the common token JSON spellings (Go oauth2.Token and Node-style fields).
    static func decode(_ raw: String) -> AntigravityCredentials? {
        var payload = raw
        if payload.hasPrefix("go-keyring-base64:") {
            guard let data = Data(base64Encoded: String(payload.dropFirst("go-keyring-base64:".count))),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            payload = text
        } else if payload.hasPrefix("go-keyring-encoded:") {
            let hex = Array(payload.dropFirst("go-keyring-encoded:".count))
            guard hex.count.isMultiple(of: 2) else { return nil }
            var bytes: [UInt8] = []
            for index in stride(from: 0, to: hex.count, by: 2) {
                guard let byte = UInt8(String(hex[index...index + 1]), radix: 16) else { return nil }
                bytes.append(byte)
            }
            guard let text = String(bytes: bytes, encoding: .utf8) else { return nil }
            payload = text
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
            return nil
        }
        // Some wrappers nest the oauth2 token one level down.
        let token = (object["token"] as? [String: Any]) ?? (object["tokens"] as? [String: Any]) ?? object
        func string(_ keys: String...) -> String? {
            for key in keys {
                if let value = token[key] as? String, !value.isEmpty { return value }
                if let value = object[key] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        let expiry: Date? = {
            for key in ["expiry", "expires_at", "expiresAt", "expiry_date", "expiryDate"] {
                let value = token[key] ?? object[key]
                if let text = value as? String, let date = parseDate(text) { return date }
                if let number = value as? NSNumber, number.doubleValue > 0 {
                    let seconds = number.doubleValue > 10_000_000_000 ? number.doubleValue / 1000 : number.doubleValue
                    return Date(timeIntervalSince1970: seconds)
                }
            }
            return nil
        }()
        let access = string("access_token", "accessToken")
        let refresh = string("refresh_token", "refreshToken")
        guard access != nil || refresh != nil else { return nil }
        let client = string("client_id", "clientId").flatMap { id in
            string("client_secret", "clientSecret").map { GeminiOAuthClient(id: id, secret: $0) }
        }
        return AntigravityCredentials(accessToken: access, refreshToken: refresh, expiry: expiry, client: client)
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        // Go marshals time.Time with nanoseconds, which ISO8601DateFormatter rejects.
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            return formatter.date(from: String(text[..<dot]) + String(text[zone...]))
        }
        return nil
    }

    // MARK: - Project

    static func projectId(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let url = home.appendingPathComponent(".gemini/antigravity-cli/cache/default_project_id.txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !placeholderProjectIDs.contains(trimmed) else { return nil }
        return trimmed
    }

    // MARK: - CLI quota query

    /// Queries `agy usage --json` in a per-call temporary directory with logging suppressed
    /// and stdout redirected to a temporary file (avoiding pipe EOF hangs if a child process
    /// inherits stdout). Cleans up the temporary directory before returning.
    static func fetchUsageCommandJSON(
        project: String = "",
        binary: URL? = binaryURL(),
        timeoutSeconds: TimeInterval = 15
    ) async -> Data? {
        guard let binary else { return nil }
        let fileManager = FileManager.default
        let runDir = fileManager.temporaryDirectory.appendingPathComponent("arabar-agy-\(UUID().uuidString)", isDirectory: true)
        let outputFile = runDir.appendingPathComponent("usage.json")
        do {
            try fileManager.createDirectory(at: runDir, withIntermediateDirectories: true)
            _ = fileManager.createFile(atPath: outputFile.path, contents: nil)
        } catch {
            try? fileManager.removeItem(at: runDir)
            return nil
        }
        guard let outputHandle = try? FileHandle(forWritingTo: outputFile) else {
            try? fileManager.removeItem(at: runDir)
            return nil
        }

        let process = Process()
        process.executableURL = binary
        let trimmedProject = project.trimmingCharacters(in: .whitespacesAndNewlines)
        var arguments = ["--log-file", "/dev/null"]
        if !trimmedProject.isEmpty {
            arguments += ["--project", trimmedProject]
        }
        arguments += ["usage", "--json"]
        process.arguments = arguments
        process.currentDirectoryURL = runDir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = FileHandle.nullDevice

        let home = fileManager.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        if env["HOME"]?.isEmpty != false { env["HOME"] = home }
        let fallbackPath = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        if let existingPath = env["PATH"], !existingPath.isEmpty {
            env["PATH"] = "\(existingPath):\(fallbackPath)"
        } else {
            env["PATH"] = fallbackPath
        }
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        env["AGY_DISABLE_AUTO_UPDATE"] = "1"
        env["ANTIGRAVITY_DISABLE_AUTO_UPDATE"] = "1"
        process.environment = env

        final class ProcessBox: @unchecked Sendable {
            let lock = NSLock()
            let process: Process
            let outputHandle: FileHandle
            let outputFile: URL
            let runDir: URL
            var resumed = false
            var cancelled = false
            var started = false

            init(process: Process, outputHandle: FileHandle, outputFile: URL, runDir: URL) {
                self.process = process
                self.outputHandle = outputHandle
                self.outputFile = outputFile
                self.runDir = runDir
            }

            func finish(succeeded: Bool, continuation: CheckedContinuation<Data?, Never>) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                lock.unlock()

                try? outputHandle.close()
                let data: Data?
                if succeeded,
                   let size = (try? outputFile.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > 0, size <= 1_048_576 {
                    data = try? Data(contentsOf: outputFile)
                } else {
                    data = nil
                }
                try? FileManager.default.removeItem(at: runDir)
                continuation.resume(returning: data)
            }

            func cancelAndTerminate() {
                lock.lock()
                cancelled = true
                let wasStarted = started
                lock.unlock()
                guard wasStarted else { return }
                terminateRunningProcess()
            }

            func terminateRunningProcess() {
                guard process.isRunning else { return }
                process.terminate()
                let pid = process.processIdentifier
                if pid > 0 {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [process] in
                        if process.isRunning { kill(pid, SIGKILL) }
                    }
                }
            }
        }

        let box = ProcessBox(process: process, outputHandle: outputHandle, outputFile: outputFile, runDir: runDir)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                process.terminationHandler = { terminated in
                    box.finish(succeeded: terminated.terminationStatus == 0, continuation: continuation)
                }

                box.lock.lock()
                if box.cancelled {
                    box.lock.unlock()
                    process.terminationHandler = nil
                    box.finish(succeeded: false, continuation: continuation)
                    return
                }
                do {
                    try process.run()
                    box.started = true
                    let cancelledDuringStart = box.cancelled
                    box.lock.unlock()
                    if cancelledDuringStart {
                        box.terminateRunningProcess()
                    }
                } catch {
                    box.lock.unlock()
                    process.terminationHandler = nil
                    box.finish(succeeded: false, continuation: continuation)
                    return
                }

                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                    box.lock.lock()
                    let alreadyDone = box.resumed
                    box.lock.unlock()
                    guard !alreadyDone else { return }
                    box.terminateRunningProcess()
                    box.finish(succeeded: false, continuation: continuation)
                }
            }
        } onCancel: {
            box.cancelAndTerminate()
        }
    }

    // MARK: - OAuth client

    static func binaryURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
            + path.split(separator: ":").map(String.init)
        for dir in dirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("agy").resolvingSymlinksInPath()
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Candidate installed-app OAuth clients found in the agy executable. Client IDs and
    /// secrets are not stored next to each other, and Go packs `.rodata` string literals by
    /// length without null terminators, so boundary parsing must not bleed into adjacent strings.
    static func oauthClients(in binary: URL?) -> [GeminiOAuthClient] {
        guard let binary, let data = try? Data(contentsOf: binary, options: .mappedIfSafe) else { return [] }
        let ids = clientIDs(in: data)
        let secrets = clientSecrets(in: data)
        return ids.flatMap { id in secrets.map { GeminiOAuthClient(id: id, secret: $0) } }
    }

    private static func clientIDs(in data: Data) -> [String] {
        let suffix = Data(".apps.googleusercontent.com".utf8)
        func isLowerAlnum(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (97...122).contains(byte)
        }
        func isDigit(_ byte: UInt8) -> Bool {
            (48...57).contains(byte)
        }
        var found: [String] = []
        var searchStart = data.startIndex
        while let range = data.range(of: suffix, in: searchStart..<data.endIndex) {
            searchStart = range.upperBound
            var cursor = range.lowerBound
            let hashEnd = cursor
            while cursor > data.startIndex, isLowerAlnum(data[data.index(before: cursor)]) {
                cursor = data.index(before: cursor)
            }
            let hashCount = data.distance(from: cursor, to: hashEnd)
            guard hashCount >= 20, cursor > data.startIndex,
                  data[data.index(before: cursor)] == UInt8(ascii: "-") else { continue }
            cursor = data.index(before: cursor)
            let digitsEnd = cursor
            while cursor > data.startIndex, isDigit(data[data.index(before: cursor)]) {
                cursor = data.index(before: cursor)
            }
            let digitsCount = data.distance(from: cursor, to: digitsEnd)
            guard (6...16).contains(digitsCount),
                  let text = String(data: data[cursor..<range.upperBound], encoding: .ascii),
                  !found.contains(text) else { continue }
            found.append(text)
        }
        return found
    }

    private static func clientSecrets(in data: Data) -> [String] {
        let prefix = Data("GOCSPX-".utf8)
        // Google installed-app OAuth secrets are "GOCSPX-" (7) + 28 base64url chars = 35 bytes.
        // In Go's packed string table, the next literal follows immediately with no NUL separator,
        // so slice the canonical 35-byte secret first while still accepting delimiter-terminated
        // 30..<35 fixtures.
        let canonicalLength = 35
        func isTokenByte(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
        var found: [String] = []
        var searchStart = data.startIndex
        while let range = data.range(of: prefix, in: searchStart..<data.endIndex) {
            searchStart = range.upperBound
            var end = range.upperBound
            while end < data.endIndex, isTokenByte(data[end]),
                  data.distance(from: range.lowerBound, to: end) < 64 {
                end = data.index(after: end)
            }
            guard let text = String(data: data[range.lowerBound..<end], encoding: .ascii) else { continue }
            let candidate: String?
            if text.count >= canonicalLength {
                candidate = String(text.prefix(canonicalLength))
            } else if text.count >= 30 {
                candidate = text
            } else {
                candidate = nil
            }
            if let candidate, !found.contains(candidate) { found.append(candidate) }
        }
        return found
    }
}
