import Darwin
import Foundation

struct ChatGPTAuthTokens: Codable {
    let accessToken: String
    let accountId: String
    let planType: String
}

struct WidgetStorage {
    let directory: URL

    var authURL: URL { directory.appendingPathComponent("external-auth.json") }
    var cacheURL: URL { directory.appendingPathComponent("last-limits.json") }
    private var retryURL: URL { directory.appendingPathComponent("automatic-retries.json") }
    private var pauseURL: URL { directory.appendingPathComponent("paused-status.json") }

    // Serialize all widget kinds and the host's manual reset, even across processes.
    func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("refresh.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try body()
    }

    func automaticRetries() throws -> Bool {
        do {
            return try JSONDecoder().decode(Bool.self, from: Data(contentsOf: retryURL))
        } catch CocoaError.fileReadNoSuchFile {
            return false
        }
    }

    // Keep the last failure so switching retries off can stop the next request.
    func setAutomaticRetries(_ enabled: Bool) throws -> Int? {
        try withLock {
            let status = try lastAuthStatus()
            try JSONEncoder().encode(enabled).write(to: retryURL, options: .atomic)
            return status
        }
    }

    func lastAuthStatus() throws -> Int? {
        do {
            return try JSONDecoder().decode(Int.self, from: Data(contentsOf: pauseURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func recordAuthFailure(status: Int) throws {
        try JSONEncoder().encode(status).write(to: pauseURL, options: .atomic)
    }

    func clearAuthFailure() throws {
        do {
            try FileManager.default.removeItem(at: pauseURL)
        } catch CocoaError.fileNoSuchFile {
            // No outstanding failure.
        }
    }

    func syncAuth(_ auth: ChatGPTAuthTokens, updatedAt: Date, manual: Bool) throws -> Int? {
        try withLock {
            let payload: [String: Any] = [
                "accessToken": auth.accessToken,
                "accountId": auth.accountId,
                "planType": auth.planType,
                "updatedAt": Int(updatedAt.timeIntervalSince1970)
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: authURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
            if manual {
                try clearAuthFailure()
                return nil
            }
            return try automaticRetries() ? nil : lastAuthStatus()
        }
    }
}
