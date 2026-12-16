import Foundation
import SwiftUI
import WidgetKit

struct LimitWindow: Codable {
    let name: String
    let usedPercent: Int?
    let resetDate: Date?

    // Localize cached window names at display time, even while polling is paused.
    var displayName: String {
        if name == "weekly" { return String(localized: "weekly") }
        guard let unit = name.last, let amount = Int(name.dropLast()) else { return name }
        return Self.duration(amount, unit: String(unit))
    }

    static func duration(_ amount: Int, unit: String) -> String {
        switch unit {
        case "d": return String(localized: "\(String(amount))d")
        case "h": return String(localized: "\(String(amount))h")
        case "m": return String(localized: "\(String(amount))m")
        default: return "\(amount)\(unit)"
        }
    }

    var remainingPercent: Int? {
        guard let usedPercent else {
            return nil
        }
        return max(0, 100 - usedPercent)
    }
}

struct CreditSummary: Codable {
    let balance: String?
    let hasCredits: Bool?
    let unlimited: Bool?
    let availableResets: Int?

    private static let balanceFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.roundingMode = .halfUp
        formatter.usesGroupingSeparator = false
        return formatter
    }()

    var balanceText: String {
        if unlimited == true {
            return String(localized: "Unlimited")
        }
        if let balance, !balance.isEmpty {
            let numericBalance = balance.filter { $0.isNumber || $0 == "." || $0 == "-" }
            if let value = Decimal(string: numericBalance, locale: Locale(identifier: "en_US_POSIX")) {
                return Self.balanceFormatter.string(from: NSDecimalNumber(decimal: value)) ?? balance
            }
            return balance
        }
        if hasCredits == false {
            return String(localized: "No credits")
        }
        return String(localized: "Unavailable")
    }

    var resetCountText: String {
        guard let availableResets else {
            return String(localized: "Unavailable")
        }
        return "\(availableResets)"
    }
}

struct CodexLimits: Codable {
    let plan: String?
    let primary: LimitWindow?
    let secondary: LimitWindow?
    let credits: CreditSummary?
    let updatedAt: Date?
    let error: String?
    struct AuthFailure: Codable {
        let status: Int
        let isPaused: Bool
    }
    var authFailure: AuthFailure?

    static func empty(error: String? = nil) -> CodexLimits {
        CodexLimits(plan: nil, primary: nil, secondary: nil, credits: nil, updatedAt: nil, error: error)
    }

    static let placeholder = CodexLimits(
        plan: "plus",
        primary: LimitWindow(
            name: "5h",
            usedPercent: 24,
            resetDate: Date().addingTimeInterval(3 * 60 * 60 + 25 * 60)
        ),
        secondary: LimitWindow(
            name: "weekly",
            usedPercent: 10,
            resetDate: Date().addingTimeInterval(6 * 24 * 60 * 60 + 8 * 60 * 60)
        ),
        credits: CreditSummary(
            balance: "24.00",
            hasCredits: true,
            unlimited: false,
            availableResets: 2
        ),
        updatedAt: Date(),
        error: nil
    )
}

struct CodexLimitsEntry: TimelineEntry {
    let date: Date
    let limits: CodexLimits
}

enum ResetDisplayStyle {
    case relative
    case absolute
}

struct CodexLimitsProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodexLimitsEntry {
        CodexLimitsEntry(date: Date(), limits: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (CodexLimitsEntry) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            completion(CodexLimitsEntry(date: Date(), limits: CodexLimitsReader.read()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodexLimitsEntry>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let now = Date()
            let entry = CodexLimitsEntry(date: now, limits: CodexLimitsReader.read())
            let policy: TimelineReloadPolicy = entry.limits.authFailure?.isPaused == true
                ? .never : .after(now.addingTimeInterval(300))
            completion(Timeline(entries: [entry], policy: policy))
        }
    }
}

struct CodexLimitsReader {
    private struct CachedLimits: Codable {
        let accountId: String
        let limits: CodexLimits
    }

    static func read() -> CodexLimits {
        read(storage: WidgetStorage(directory: widgetDirectory())) { auth in
            let result = try callCodexAppServer(codexPath: findCodex(), auth: auth)
            return parseLimits(from: pickCodexBucket(from: result), result: result)
        }
    }

    static func read(storage: WidgetStorage, fetch: (ChatGPTAuthTokens) throws -> CodexLimits) -> CodexLimits {
        do {
            return try storage.withLock {
                let retry = try storage.automaticRetries()
                let status = try storage.lastAuthStatus()
                let auth = try? JSONDecoder().decode(ChatGPTAuthTokens.self, from: Data(contentsOf: storage.authURL))
                if let status, !retry {
                    return cachedLimits(storage: storage, accountId: auth?.accountId, status: status, paused: true)
                }
                guard let auth else { throw WidgetError.authUnavailable }
                do {
                    let limits = try fetch(auth)
                    if status != nil { try storage.clearAuthFailure() }
                    let cache = CachedLimits(accountId: auth.accountId, limits: limits)
                    try? JSONEncoder().encode(cache).write(to: storage.cacheURL, options: .atomic)
                    return limits
                } catch WidgetError.authorization(let status) {
                    try storage.recordAuthFailure(status: status)
                    return cachedLimits(storage: storage, accountId: auth.accountId, status: status, paused: !retry)
                }
            }
        } catch {
            return .empty(error: String(describing: error))
        }
    }

    private static func cachedLimits(
        storage: WidgetStorage, accountId: String?, status: Int, paused: Bool
    ) -> CodexLimits {
        let cached = try? JSONDecoder().decode(CachedLimits.self, from: Data(contentsOf: storage.cacheURL))
        var limits = CodexLimits.empty()
        if let cached, cached.accountId == accountId {
            limits = cached.limits
        }
        limits.authFailure = .init(status: status, isPaused: paused)
        return limits
    }

    private static func findCodex() throws -> String {
        let envPath = ProcessInfo.processInfo.environment["CODEX_BIN"]
        let candidates = [
            envPath,
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/usr/bin/codex"
        ].compactMap { $0 }
        for candidate in candidates {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw WidgetError.codexNotFound
    }

    private static func callCodexAppServer(codexPath: String, auth: ChatGPTAuthTokens) throws -> [String: Any] {
        let codexHomeURL = try makeRuntimeCodexHome()
        let process = Process()
        let environment = codexEnvironment(codexHome: codexHomeURL.path)
        process.executableURL = URL(fileURLWithPath: codexPath)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.environment = environment
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let reader = JSONLineReader(
            stdout: stdout.fileHandleForReading,
            stderr: stderr.fileHandleForReading
        )
        defer {
            try? stdin.fileHandleForWriting.close()
            reader.stop()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: codexHomeURL.deletingLastPathComponent())
        }
        try writeJSON([
            "id": 1,
            "method": "initialize",
            "params": [
                "clientInfo": [
                    "name": "codex-limits-widget",
                    "version": "0.4.0"
                ],
                "capabilities": [
                    "experimentalApi": true
                ]
            ]
        ], to: stdin.fileHandleForWriting)
        let initialization = try reader.waitForMessage(id: 1, process: process, deadline: Date().addingTimeInterval(15))
        if let error = initialization["error"] {
            throw serverFailure(error)
        }
        try writeJSON([
            "id": 2,
            "method": "account/rateLimits/read"
        ], to: stdin.fileHandleForWriting)
        var message = try reader.waitForMessage(id: 2, process: process, deadline: Date().addingTimeInterval(15))
        if let error = message["error"] {
            let failure = serverFailure(error)
            guard case .serverError = failure, isCodexAccountAuthRequired(error) else { throw failure }
            try writeJSON([
                "id": 3,
                "method": "account/login/start",
                "params": [
                    "type": "chatgptAuthTokens",
                    "accessToken": auth.accessToken,
                    "chatgptAccountId": auth.accountId,
                    "chatgptPlanType": auth.planType
                ]
            ], to: stdin.fileHandleForWriting)
            let loginMessage = try reader.waitForMessage(
                id: 3,
                process: process,
                deadline: Date().addingTimeInterval(15)
            )
            if let loginError = loginMessage["error"] {
                throw serverFailure(loginError)
            }
            try writeJSON([
                "id": 4,
                "method": "account/rateLimits/read"
            ], to: stdin.fileHandleForWriting)
            message = try reader.waitForMessage(id: 4, process: process, deadline: Date().addingTimeInterval(15))
        }
        if let error = message["error"] {
            throw serverFailure(error)
        }
        if let result = message["result"] as? [String: Any] {
            return result
        }
        throw WidgetError.missingRateLimits
    }

    private static func makeRuntimeCodexHome() throws -> URL {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexLimits", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let codexHomeURL = rootURL.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(
            at: codexHomeURL,
            withIntermediateDirectories: true
        )
        return codexHomeURL
    }

    private static func codexEnvironment(codexHome: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        environment["HOME"] = home
        environment["CODEX_HOME"] = codexHome
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if environment["USER"] == nil {
            environment["USER"] = NSUserName()
        }
        if environment["LOGNAME"] == nil {
            environment["LOGNAME"] = NSUserName()
        }
        return environment
    }

    private static func isCodexAccountAuthRequired(_ error: Any) -> Bool {
        serverErrorDescription(error).localizedCaseInsensitiveContains(
            "codex account authentication required to read rate limits"
        )
    }

    private static func serverErrorDescription(_ error: Any) -> String {
        if
            let dict = error as? [String: Any],
            let message = dict["message"] as? String
        {
            return message
        }
        return String(describing: error)
    }

    static func serverFailure(_ error: Any) -> WidgetError {
        let message = serverErrorDescription(error)
        if let status = authStatus(in: error) {
            return .authorization(status)
        }
        return .serverError(message)
    }

    private static func authStatus(in value: Any) -> Int? {
        if let fields = value as? [String: Any] {
            for key in ["httpStatusCode", "http_status_code", "statusCode", "status_code", "status", "code"] {
                if let status = number(fields[key]), status == 401 || status == 403 {
                    return status
                }
            }
            for key in ["message", "data", "error", "details"] {
                if let nested = fields[key], let status = authStatus(in: nested) {
                    return status
                }
            }
        } else if let text = value as? String {
            // Avoid treating arbitrary request IDs or counts as HTTP errors.
            let pattern = #"(?i)(?:^\s*|\b(?:http(?:/\d(?:\.\d)?)?|status(?:[ _-]?code)?|error|code)\b[\s:=]*)(401|403)\b|\b(401|403)\s+(?:unauthorized|forbidden)\b"#
            if let range = text.range(of: pattern, options: .regularExpression) {
                return text[range].contains("401") ? 401 : 403
            }
        }
        return nil
    }

    private static func widgetDirectory() -> URL {
        let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        return applicationSupportURL
            .appendingPathComponent("CodexLimits", isDirectory: true)
    }

    private static func writeJSON(_ object: [String: Any], to handle: FileHandle) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let string = String(data: data, encoding: .utf8) else {
            throw WidgetError.invalidOutput
        }
        handle.write(Data((string + "\n").utf8))
    }

    private static func pickCodexBucket(from result: [String: Any]) -> [String: Any] {
        if
            let buckets = result["rateLimitsByLimitId"] as? [String: Any],
            let codex = buckets["codex"] as? [String: Any]
        {
            return codex
        }
        return (result["rateLimits"] as? [String: Any]) ?? result
    }

    private static func parseLimits(from bucket: [String: Any], result: [String: Any]) -> CodexLimits {
        CodexLimits(
            plan: bucket["planType"] as? String,
            primary: parseWindow(bucket["primary"], fallbackName: "5h"),
            secondary: parseWindow(bucket["secondary"], fallbackName: "weekly"),
            credits: parseCredits(bucket["credits"], resetCredits: result["rateLimitResetCredits"]),
            updatedAt: Date(),
            error: nil
        )
    }

    private static func parseCredits(_ value: Any?, resetCredits: Any?) -> CreditSummary? {
        let credits = value as? [String: Any]
        let resets = resetCredits as? [String: Any]
        guard credits != nil || resets != nil else {
            return nil
        }
        return CreditSummary(
            balance: credits?["balance"] as? String,
            hasCredits: bool(credits?["hasCredits"]),
            unlimited: bool(credits?["unlimited"]),
            availableResets: number(resets?["availableCount"])
        )
    }

    private static func parseWindow(_ value: Any?, fallbackName: String) -> LimitWindow? {
        guard let dict = value as? [String: Any] else {
            return nil
        }
        let duration = number(dict["windowDurationMins"])
        let name: String
        switch duration {
        case 300:
            name = "5h"
        case 10080:
            name = "weekly"
        case let minutes? where minutes % 1440 == 0:
            name = "\(minutes / 1440)d"
        case let minutes? where minutes % 60 == 0:
            name = "\(minutes / 60)h"
        case let minutes?:
            name = "\(minutes)m"
        default:
            name = fallbackName
        }
        let resetDate = number(dict["resetsAt"]).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        return LimitWindow(
            name: name,
            usedPercent: number(dict["usedPercent"]),
            resetDate: resetDate
        )
    }

    static func number(_ value: Any?) -> Int? {
        if let value = value as? Int {
            return value
        }
        if let value = value as? NSNumber {
            return value.intValue
        }
        if let value = value as? String {
            return Int(value)
        }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let value = value as? Bool {
            return value
        }
        if let value = value as? NSNumber {
            return value.boolValue
        }
        if let value = value as? String {
            return Bool(value)
        }
        return nil
    }
}

final class JSONLineReader {
    private let stdout: FileHandle
    private let stderr: FileHandle
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var stdoutBuffer = Data()
    private var messages: [[String: Any]] = []
    private var stderrText = ""

    init(stdout: FileHandle, stderr: FileHandle) {
        self.stdout = stdout
        self.stderr = stderr
        stdout.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                return
            }
            self?.appendStdout(data)
        }
        stderr.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                return
            }
            self?.appendStderr(data)
        }
    }

    func stop() {
        stdout.readabilityHandler = nil
        stderr.readabilityHandler = nil
    }

    func waitForMessage(id: Int, process: Process, deadline: Date) throws -> [String: Any] {
        while Date() < deadline {
            if let message = takeMessage(id: id) {
                return message
            }
            if !process.isRunning {
                if let message = takeMessage(id: id) {
                    return message
                }
                throw WidgetError.missingRateLimits
            }
            let milliseconds = max(1, min(200, Int(deadline.timeIntervalSinceNow * 1000)))
            _ = signal.wait(timeout: .now() + .milliseconds(milliseconds))
        }
        if process.isRunning {
            process.terminate()
        }
        throw WidgetError.timeout
    }

    private func appendStdout(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        stdoutBuffer.append(data)
        let newline = Data([0x0A])
        while let range = stdoutBuffer.range(of: newline) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<range.lowerBound)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex..<range.upperBound)
            guard
                !lineData.isEmpty,
                let message = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else {
                continue
            }
            messages.append(message)
            signal.signal()
        }
    }

    private func appendStderr(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if let text = String(data: data, encoding: .utf8) {
            stderrText += text
        }
    }

    private func takeMessage(id: Int) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = messages.firstIndex(where: { CodexLimitsReader.number($0["id"]) == id }) else {
            return nil
        }
        return messages.remove(at: index)
    }
}

enum WidgetError: Error, CustomStringConvertible {
    case authUnavailable
    case codexNotFound
    case invalidAuthToken
    case invalidOutput
    case missingRateLimits
    case authorization(Int)
    case serverError(String)
    case timeout

    var description: String {
        switch self {
        case .authUnavailable:
            return String(localized: "open Codex Limits to sync auth")
        case .codexNotFound:
            return String(localized: "codex was not found")
        case .invalidAuthToken:
            return String(localized: "codex auth token is invalid")
        case .invalidOutput:
            return String(localized: "invalid codex output")
        case .missingRateLimits:
            return String(localized: "rate limits were not returned")
        case .authorization(let status):
            return String(status)
        case .serverError(let message):
            return message
        case .timeout:
            return String(localized: "codex request timed out")
        }
    }
}

struct UpdateLabel: View {
    let limits: CodexLimits

    var body: some View {
        HStack(spacing: 3) {
            Text("Updated")
            if let date = limits.updatedAt {
                Text(date, style: .time)
            } else {
                Text(verbatim: "—")
            }
            if let status = limits.authFailure?.status {
                Text(verbatim: "· \(status)")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
}

struct CodexLimitsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: CodexLimitsEntry
    let resetDisplayStyle: ResetDisplayStyle

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemSmall ? 8 : 10) {
            header
            if let error = entry.limits.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            } else {
                if let primary = entry.limits.primary {
                    LimitRow(window: primary, resetDisplayStyle: resetDisplayStyle)
                }
                if let secondary = entry.limits.secondary {
                    LimitRow(window: secondary, resetDisplayStyle: resetDisplayStyle)
                }
                Spacer(minLength: 0)
                UpdateLabel(limits: entry.limits)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 2)
        .containerBackground(.background, for: .widget)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Codex")
                .font(.headline.weight(.semibold))
            Spacer(minLength: 6)
            if let plan = entry.limits.plan {
                Text(plan.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        }
    }
}

struct LimitRow: View {
    let window: LimitWindow
    let resetDisplayStyle: ResetDisplayStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.displayName)
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Text(percentText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progressValue, total: 100)
                .tint(tint)
            if let resetDate = window.resetDate {
                Text(resetText(for: resetDate))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private var percentText: String {
        if let remaining = window.remainingPercent {
            let percent = "\(remaining)%"
            return String(localized: "\(percent) left")
        }
        return String(localized: "unknown")
    }

    private var progressValue: Double {
        Double(window.remainingPercent ?? 0)
    }

    private var tint: Color {
        guard let remaining = window.remainingPercent else {
            return .gray
        }
        if remaining <= 15 {
            return .red
        }
        if remaining <= 35 {
            return .orange
        }
        return .green
    }

    private func resetText(for date: Date) -> String {
        switch resetDisplayStyle {
        case .relative:
            return String(localized: "resets in \(relativeResetText(until: date))")
        case .absolute:
            let formatter = DateFormatter()
            if Calendar.current.isDate(date, inSameDayAs: Date()) {
                formatter.setLocalizedDateFormatFromTemplate("HH:mm")
                return String(localized: "resets at \(formatter.string(from: date))")
            }
            formatter.dateFormat = "dd.MM HH:mm"
            return String(localized: "resets \(formatter.string(from: date))")
        }
    }

    private func relativeResetText(until date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(Date())))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        let parts = days > 0 ? [(days, "d"), (hours, "h")] : [(hours, "h"), (minutes, "m")]
        let duration = parts.filter { $0.0 > 0 }.map { LimitWindow.duration($0.0, unit: $0.1) }
        return duration.isEmpty ? LimitWindow.duration(0, unit: "m") : duration.joined(separator: " ")
    }
}

struct CodexLimitsWidget: Widget {
    let kind = "CodexLimitsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CodexLimitsProvider()) { entry in
            CodexLimitsWidgetView(entry: entry, resetDisplayStyle: .relative)
        }
        .configurationDisplayName("Codex Limits")
        .description("Shows the remaining Codex 5-hour and weekly limits.")
        .supportedFamilies([.systemSmall])
    }
}

struct CodexLimitsResetTimesWidget: Widget {
    let kind = "CodexLimitsResetTimesWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CodexLimitsProvider()) { entry in
            CodexLimitsWidgetView(entry: entry, resetDisplayStyle: .absolute)
        }
        .configurationDisplayName("Codex Reset Times")
        .description("Shows when the Codex 5-hour and weekly limits reset.")
        .supportedFamilies([.systemSmall])
    }
}

struct CodexCreditsWidgetView: View {
    let entry: CodexLimitsEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let error = entry.limits.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            } else if let credits = entry.limits.credits {
                Text("Credit balance")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(credits.balanceText)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.blue)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text("Available resets")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(credits.resetCountText)
                        .font(.title3.weight(.semibold).monospacedDigit())
                }
                Spacer(minLength: 0)
                UpdateLabel(limits: entry.limits)
            } else if entry.limits.authFailure?.status != nil {
                Spacer(minLength: 0)
                UpdateLabel(limits: entry.limits)
            } else {
                Text("credit details were not returned")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 2)
        .containerBackground(.background, for: .widget)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Codex")
                .font(.headline.weight(.semibold))
            Spacer(minLength: 6)
            Text("CREDITS")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.blue)
        }
    }
}

struct CodexCreditsWidget: Widget {
    let kind = "CodexCreditsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CodexLimitsProvider()) { entry in
            CodexCreditsWidgetView(entry: entry)
        }
        .configurationDisplayName("Codex Credits")
        .description("Shows the Codex credit balance and available rate-limit resets.")
        .supportedFamilies([.systemSmall])
    }
}

struct CodexOverviewWidgetView: View {
    let entry: CodexLimitsEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let error = entry.limits.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            } else {
                if entry.limits.updatedAt != nil {
                    HStack(alignment: .top, spacing: 14) {
                        limits
                        Divider()
                        credits
                    }
                }
                Spacer(minLength: 0)
                UpdateLabel(limits: entry.limits)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 2)
        .containerBackground(.background, for: .widget)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Codex")
                .font(.headline.weight(.semibold))
            Spacer(minLength: 6)
            if let plan = entry.limits.plan {
                Text(plan.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        }
    }

    private var limits: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let primary = entry.limits.primary {
                LimitRow(window: primary, resetDisplayStyle: .relative)
            }
            if let secondary = entry.limits.secondary {
                LimitRow(window: secondary, resetDisplayStyle: .relative)
            }
            if entry.limits.primary == nil && entry.limits.secondary == nil {
                Text("limit details were not returned")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var credits: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Credits")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let credits = entry.limits.credits {
                Text(credits.balanceText)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.blue)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("Available resets")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(credits.resetCountText)
                    .font(.headline.weight(.semibold).monospacedDigit())
            } else {
                Text("Unavailable")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 104, alignment: .leading)
    }
}

struct CodexOverviewWidget: Widget {
    let kind = "CodexOverviewWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CodexLimitsProvider()) { entry in
            CodexOverviewWidgetView(entry: entry)
        }
        .configurationDisplayName("Codex Overview")
        .description("Shows Codex limits, credit balance, and available resets.")
        .supportedFamilies([.systemMedium])
    }
}

#if !WIDGET_TESTS
@main
#endif
struct CodexLimitsWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodexLimitsWidget()
        CodexLimitsResetTimesWidget()
        CodexCreditsWidget()
        CodexOverviewWidget()
    }
}
