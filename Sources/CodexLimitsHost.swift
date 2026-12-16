import Darwin
import AppKit
import Foundation
import SwiftUI
import WidgetKit

final class HostAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct CodexLimitsHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Codex Limits", id: "main") {
            HostView()
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Codex Limits") {
                    AboutPanel.show()
                }
            }
        }
    }
}

@MainActor
enum AboutPanel {
    private static let repositoryURL = URL(string: "https://github.com/testpassword/CodexLimitsWidget")!

    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Codex Limits",
            .applicationVersion: appVersion,
            .version: buildVersion,
            .credits: credits
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.0"
    }

    private static var buildVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "6"
    }

    private static var credits: NSAttributedString {
        let description = String(localized: "A native macOS widget for Codex CLI limits.")
        let repository = String(localized: "GitHub Repository")
        let body = NSMutableAttributedString(
            string: "\(description)\n\n\(repository)",
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        let repositoryRange = (body.string as NSString).range(of: repository)
        body.addAttributes(
            [
                .link: repositoryURL,
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ],
            range: repositoryRange
        )
        return body
    }
}

struct HostView: View {
    // Use the property wrapper with Command Line Tools, which lack the State macro.
    private typealias ViewState<Value> = SwiftUI.State<Value>
    @ViewState private var status = String(localized: "Preparing widget...")
    @ViewState private var automaticRetries = false
    @ViewState private var busy = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if #available(macOS 26.0, *) {
                    refreshButton.buttonStyle(.glass)
                } else {
                    refreshButton.buttonStyle(.borderedProminent)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(retryLabel)
                    Spacer()
                    Toggle(retryLabel, isOn: Binding(
                        get: { automaticRetries },
                        set: { enabled in
                            busy = true
                            Task { await setAutomaticRetries(enabled) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                Text("Leave this off to avoid unnecessary server requests when your VPN is off in an unsupported country. Use Refresh Widget to try again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(busy)
        .padding(24)
        .frame(width: 420, alignment: .leading)
        .task {
            await refreshWidget(manual: false)
        }
    }

    private let retryLabel = String(localized: "Retry automatically after 401 or 403")

    private var refreshButton: some View {
        Button {
            busy = true
            Task { await refreshWidget(manual: true) }
        } label: {
            Label("Refresh Widget", systemImage: "arrow.clockwise")
                .labelStyle(.titleAndIcon)
        }
        .controlSize(.large)
        .fixedSize()
    }

    private func setAutomaticRetries(_ enabled: Bool) async {
        defer { busy = false }
        do {
            let lastStatus = try await WidgetHost.setAutomaticRetries(enabled)
            automaticRetries = enabled
            if let lastStatus, !enabled {
                status = pauseMessage(lastStatus)
            } else if lastStatus != nil {
                WidgetCenter.shared.reloadAllTimelines()
                status = String(localized: "Automatic retries enabled. Refresh requested.")
            } else {
                status = enabled ? String(localized: "Automatic retries enabled.") : String(localized: "Automatic retries disabled.")
            }
        } catch {
            status = String(describing: error)
        }
    }

    private func pauseMessage(_ code: Int) -> String {
        String(localized: "Updates paused (\(String(code))). Press Refresh Widget to retry.")
    }

    private func refreshWidget(manual: Bool) async {
        defer { busy = false }
        do {
            automaticRetries = try WidgetHost.storage().automaticRetries()
            let (updatedAt, pausedStatus) = try await WidgetHost.write(manual: manual)
            if let pausedStatus {
                status = pauseMessage(pausedStatus)
                return
            }
            WidgetCenter.shared.reloadAllTimelines()
            let time = DateFormatter.localizedString(from: updatedAt, dateStyle: .none, timeStyle: .short)
            status = String(localized: "Widget auth synced at \(time)")
        } catch {
            status = String(describing: error)
        }
    }
}

enum WidgetHost {
    static func storage() throws -> WidgetStorage {
        WidgetStorage(directory: try widgetDirectory())
    }

    static func setAutomaticRetries(_ enabled: Bool) async throws -> Int? {
        try storage().setAutomaticRetries(enabled)
    }

    static func write(manual: Bool) async throws -> (Date, Int?) {
        let auth = try readCodexAuth()
        let updatedAt = Date()
        let pausedStatus = try storage().syncAuth(auth, updatedAt: updatedAt, manual: manual)
        return (updatedAt, pausedStatus)
    }

    private static func readCodexAuth() throws -> ChatGPTAuthTokens {
        let authURL = URL(fileURLWithPath: realHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("auth.json")
        let data = try Data(contentsOf: authURL)
        guard
            let auth = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = auth["tokens"] as? [String: Any],
            let accessToken = tokens["access_token"] as? String,
            let accountId = tokens["account_id"] as? String
        else {
            throw HostError.authUnavailable
        }
        guard let planType = chatGPTPlanType(from: accessToken)
            ?? (tokens["id_token"] as? String).flatMap(chatGPTPlanType(from:))
        else {
            throw HostError.invalidAuthToken
        }
        return ChatGPTAuthTokens(
            accessToken: accessToken,
            accountId: accountId,
            planType: planType
        )
    }

    private static func widgetDirectory() throws -> URL {
        let widgetIdentifier = try widgetExtensionBundleIdentifier()
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: realHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
        return libraryURL
            .appendingPathComponent("Containers", isDirectory: true)
            .appendingPathComponent(widgetIdentifier, isDirectory: true)
            .appendingPathComponent("Data", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("CodexLimits", isDirectory: true)
    }

    private static func widgetExtensionBundleIdentifier() throws -> String {
        let extensionURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("PlugIns", isDirectory: true)
            .appendingPathComponent("CodexLimitsWidgetExtension.appex", isDirectory: true)
        guard
            let bundle = Bundle(url: extensionURL),
            let identifier = bundle.bundleIdentifier,
            !identifier.isEmpty
        else {
            throw HostError.widgetExtensionUnavailable
        }
        return identifier
    }

    private static func realHomeDirectory() -> String {
        if
            let passwd = getpwuid(getuid()),
            let directory = passwd.pointee.pw_dir
        {
            let path = String(cString: directory)
            if !path.isEmpty {
                return path
            }
        }
        return NSHomeDirectory()
    }

    private static func chatGPTPlanType(from jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else {
            return nil
        }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload += String(repeating: "=", count: 4 - remainder)
        }
        guard
            let data = Data(base64Encoded: payload),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let auth = json["https://api.openai.com/auth"] as? [String: Any],
            let planType = auth["chatgpt_plan_type"] as? String
        else {
            return nil
        }
        return planType
    }
}

enum HostError: Error, CustomStringConvertible {
    case authUnavailable
    case invalidAuthToken
    case widgetExtensionUnavailable

    var description: String {
        switch self {
        case .authUnavailable:
            return String(localized: "Codex auth is unavailable. Run `codex login` first.")
        case .invalidAuthToken:
            return String(localized: "Codex auth token is invalid. Run `codex login` again.")
        case .widgetExtensionUnavailable:
            return String(localized: "Codex Limits widget extension is unavailable. Reinstall the app.")
        }
    }
}
