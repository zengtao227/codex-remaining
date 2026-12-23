import AppKit
import Foundation
import ServiceManagement
import WebKit
import Darwin

// 每次刷新都要启动一个完整的 codex app-server（会联网并在 ~/.codex/.tmp 留临时目录），
// 30 秒一次时全天约 35MB/小时流量，所以放宽到 5 分钟；点开菜单时超过 5 分钟也会刷新。
private let refreshInterval: TimeInterval = 300
private let fetchTimeout: TimeInterval = 8
private let fiveHourMinutes = 300
private let weeklyMinutes = 10_080

// MARK: - Usage model

private struct UsageWindow: Equatable {
    let remainingPercent: Int
    let resetsAt: Date?
}

private struct UsageSnapshot: Equatable {
    let fiveHour: UsageWindow?
    let weekly: UsageWindow?
}

private struct RPCEnvelope: Decodable {
    let result: RateLimitsResult?
    let error: RPCError?
}

private struct RPCError: Decodable {
    let code: Int?
    let message: String?
}

private struct RateLimitsResult: Decodable {
    let rateLimits: RateLimitBucket?
    let rateLimitsByLimitId: [String: RateLimitBucket]?
}

private struct RateLimitBucket: Decodable {
    let limitId: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
}

private struct RateLimitWindow: Decodable {
    let usedPercent: Double?
    let windowDurationMins: Int?
    let resetsAt: Double?
}

private enum UsageError: LocalizedError {
    case codexNotFound
    case launchFailed
    case timedOut
    case noResponse
    case rpc(String)
    case unsupportedResponse

    var errorDescription: String? {
        switch self {
        case .codexNotFound:
            return "Codex CLI not found"
        case .launchFailed:
            return "Could not start Codex app-server"
        case .timedOut:
            return "Codex usage query timed out"
        case .noResponse:
            return "Codex app-server returned no usage response"
        case .rpc(let message):
            return "Codex app-server error: \(message)"
        case .unsupportedResponse:
            return "Unsupported Codex rate-limit response"
        }
    }
}

private func clampRemaining(from usedPercent: Double) -> Int {
    let remaining = max(0, min(100, 100 - usedPercent))
    return Int(remaining.rounded())
}

private func parseUsageResponse(_ data: Data) throws -> UsageSnapshot {
    let envelope = try JSONDecoder().decode(RPCEnvelope.self, from: data)

    if let rpcError = envelope.error {
        throw UsageError.rpc(rpcError.message ?? "unknown error")
    }

    guard let result = envelope.result else {
        throw UsageError.unsupportedResponse
    }

    let preferredBucket = result.rateLimitsByLimitId?["codex"]
        ?? result.rateLimitsByLimitId?.values.first(where: { $0.limitId == "codex" })
        ?? result.rateLimits

    guard let bucket = preferredBucket else {
        throw UsageError.unsupportedResponse
    }

    var fiveHour: UsageWindow?
    var weekly: UsageWindow?

    for window in [bucket.primary, bucket.secondary].compactMap({ $0 }) {
        guard let duration = window.windowDurationMins,
              let usedPercent = window.usedPercent else {
            continue
        }

        let quota = UsageWindow(
            remainingPercent: clampRemaining(from: usedPercent),
            resetsAt: window.resetsAt.map { Date(timeIntervalSince1970: $0) }
        )

        switch duration {
        case fiveHourMinutes:
            fiveHour = quota
        case weeklyMinutes:
            weekly = quota
        default:
            break
        }
    }

    return UsageSnapshot(fiveHour: fiveHour, weekly: weekly)
}

// MARK: - Codex app-server client

private final class JSONLineWaiter {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var buffer = Data()
    private var response: Data?
    private var finished = false

    func append(_ data: Data) {
        var shouldSignal = false

        lock.lock()
        buffer.append(data)

        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)

            guard !line.isEmpty else { continue }
            guard isTargetResponse(line) else { continue }

            response = line
            finished = true
            shouldSignal = true
            break
        }
        lock.unlock()

        if shouldSignal {
            semaphore.signal()
        }
    }

    func finishEOF() {
        lock.lock()
        let shouldSignal = !finished
        finished = true
        lock.unlock()

        if shouldSignal {
            semaphore.signal()
        }
    }

    func wait(timeout: TimeInterval) throws -> Data {
        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            throw UsageError.timedOut
        }

        lock.lock()
        let value = response
        lock.unlock()

        guard let value else {
            throw UsageError.noResponse
        }
        return value
    }

    private func isTargetResponse(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? NSNumber else {
            return false
        }
        return id.intValue == 2
    }
}

private func sanitizedChildEnvironment(
    _ environment: [String: String] = ProcessInfo.processInfo.environment,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) -> [String: String] {
    var cleaned = environment
    // Apps launched from an agent terminal inherit ephemeral session proxy/cert/home vars
    // that disappear once that session ends; strip them so background refreshes keep working.
    if cleaned["ORCA_WORKTREE_ID"] != nil || cleaned["ORCA_WORKSPACE_ID"] != nil {
        for key in [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "http_proxy", "https_proxy", "all_proxy",
            "SSL_CERT_FILE", "CODEX_CA_CERTIFICATE",
            "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE",
            "NODE_EXTRA_CA_CERTS", "GIT_SSL_CAINFO",
            "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH"
        ] {
            cleaned.removeValue(forKey: key)
        }
        if cleaned["CODEX_HOME"] == cleaned["ORCA_CODEX_HOME"] {
            cleaned.removeValue(forKey: "CODEX_HOME")
        }
    } else {
        for key in ["SSL_CERT_FILE", "CODEX_CA_CERTIFICATE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE"] {
            if let path = cleaned[key], !fileExists(path) {
                cleaned.removeValue(forKey: key)
            }
        }
    }
    return cleaned
}

private struct CodexClient {
    func fetch() throws -> UsageSnapshot {
        guard let codexURL = findCodexExecutable() else {
            throw UsageError.codexNotFound
        }

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let waiter = JSONLineWaiter()

        process.executableURL = codexURL
        process.arguments = ["app-server", "--stdio"]
        process.environment = sanitizedChildEnvironment()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                waiter.finishEOF()
            } else {
                waiter.append(data)
            }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw UsageError.launchFailed
        }

        defer {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
            }
        }

        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-remaining","version":"\#(clientVersion)"}}}"#
        let readLimits = #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":null}"#

        do {
            try writeJSONLine(initialize, to: input.fileHandleForWriting)
            try writeJSONLine(readLimits, to: input.fileHandleForWriting)
        } catch {
            throw UsageError.noResponse
        }

        let response = try waiter.wait(timeout: fetchTimeout)
        return try parseUsageResponse(response)
    }

    private func writeJSONLine(_ line: String, to handle: FileHandle) throws {
        guard let data = (line + "\n").data(using: .utf8) else {
            throw UsageError.noResponse
        }
        try handle.write(contentsOf: data)
    }

    private func findCodexExecutable() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default

        if let override = environment["CODEX_BIN"], fileManager.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }

        var directories = environment["PATH"]?
            .split(separator: ":")
            .map(String.init) ?? []

        let home = fileManager.homeDirectoryForCurrentUser.path
        directories.append(contentsOf: [
            "\(home)/.local/bin",
            "\(home)/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ])

        var seen = Set<String>()
        for directory in directories where seen.insert(directory).inserted {
            let path = URL(fileURLWithPath: directory).appendingPathComponent("codex").path
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }

        // The macOS desktop apps bundle a compatible Codex CLI even when the
        // user's shell PATH is not inherited by a GUI-launched menu-bar app.
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        for relativePath in [
            "Chat" + "GPT.app/Contents/Resources/codex",
            "Chat" + "GPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "Codex.app/Contents/Resources/codex"
        ] {
            let url = applications.appendingPathComponent(relativePath)
            if fileManager.isExecutableFile(atPath: url.path) {
                return url
            }
        }

        return nil
    }
}

// MARK: - Presentation helpers

// nil when unknown or already past: a stale source must not look like "resets in 0h 00m".
private func countdown(_ date: Date?, now: Date = Date()) -> String? {
    guard let date, date > now else { return nil }

    let totalMinutes = Int(date.timeIntervalSince(now)) / 60
    let hours = totalMinutes / 60
    if hours >= 24 {
        return "\(hours / 24)d \(hours % 24)h"
    }
    return "\(hours)h \(String(format: "%02d", totalMinutes % 60))m"
}

private func percentText(_ window: UsageWindow?) -> String {
    guard let window else { return "--" }
    return "\(window.remainingPercent)%"
}

private func quotaColor(remainingPercent: Int) -> NSColor {
    if remainingPercent > 25 { return .systemGreen }
    if remainingPercent > 10 { return .systemOrange }
    return .systemRed
}

private func drawText(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, in rect: NSRect, alignment: NSTextAlignment = .left) {
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineBreakMode = .byTruncatingMiddle
    let string = NSAttributedString(string: text, attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: style
    ])
    let height = ceil(string.size().height)
    string.draw(with: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
}

private let menuRowWidth: CGFloat = 380
// Lines up with standard menu items, which AppKit indents to leave room for a checkmark.
private let menuRowInset: CGFloat = 30

private final class SectionHeaderView: NSView {
    private let title: String
    private let status: String
    private let isWarning: Bool

    init(_ title: String, status: String, isWarning: Bool = false) {
        self.title = title
        self.status = status
        self.isWarning = isWarning
        super.init(frame: NSRect(x: 0, y: 0, width: menuRowWidth, height: 24))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(title), \(status)")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        drawText(title, size: 11, weight: .semibold, color: .secondaryLabelColor, in: NSRect(x: menuRowInset, y: 3, width: 170, height: 20))
        drawText(status, size: 11, color: isWarning ? .systemOrange : .tertiaryLabelColor,
                 in: NSRect(x: 200, y: 3, width: 164, height: 20), alignment: .right)
    }
}

// One quota line: [symbols] label, bar, remaining percent, then reset time or balance.
private final class QuotaRowView: NSView {
    private let label: String
    private let symbols: [String]
    private let percent: Int?
    private let detail: String

    init(_ label: String, percent: Int?, detail: String?, symbols: [String] = [], toolTip: String? = nil) {
        self.label = label
        self.symbols = symbols
        self.percent = percent
        self.detail = detail ?? ""
        super.init(frame: NSRect(x: 0, y: 0, width: menuRowWidth, height: 22))
        self.toolTip = toolTip
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(label), \(percent.map { "\($0)% remaining" } ?? "unavailable"), \(self.detail)")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        var x = menuRowInset
        let symbolStyle = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
        for name in symbols {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(symbolStyle) else { continue }
            image.draw(in: NSRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += image.size.width + 4
        }

        let remaining = percent ?? 0
        let textColor: NSColor = remaining > 0 ? .labelColor : .secondaryLabelColor
        drawText(label, size: 13, color: textColor, in: NSRect(x: x, y: 0, width: 206 - x, height: bounds.height))

        let track = NSRect(x: 214, y: 8.5, width: 58, height: 5)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: 2.5, yRadius: 2.5).fill()
        if remaining > 0 {
            var fill = track
            fill.size.width = max(track.height, track.width * CGFloat(remaining) / 100)
            quotaColor(remainingPercent: remaining).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 2.5, yRadius: 2.5).fill()
        }

        drawText(percent.map { "\($0)%" } ?? "--", size: 13, weight: .medium, color: textColor,
                 in: NSRect(x: 274, y: 0, width: 40, height: bounds.height), alignment: .right)
        drawText(detail, size: 11, color: .secondaryLabelColor,
                 in: NSRect(x: 314, y: 0, width: 50, height: bounds.height), alignment: .right)
    }
}

// MARK: - Antigravity

// Antigravity has no app-server like Codex. Every account's quota comes from the
// Antigravity Tools cache; that app polls each account itself. Nothing here reads or sends credentials.
private let agBucketGemini = "gemini-weekly"

private struct AGAccount: Equatable {
    let email: String
    var buckets: [String: UsageWindow] = [:]
    var updatedAt: Date?
    var isDesktop = false
    var isCLI = false
}

private func agDate(_ text: String?) -> Date? {
    guard let text, let date = ISO8601DateFormatter().date(from: text) else { return nil }
    // Antigravity reports an unused window as 1970-01-01.
    return date.timeIntervalSince1970 > 86_400 ? date : nil
}

private func agPercent(fraction: Double) -> Int {
    max(0, min(100, Int((fraction * 100).rounded())))
}

// Antigravity Tools account file: quota.quota_groups[].buckets[] keyed by stable bucket_id.
private func parseToolsQuota(_ data: Data) -> (buckets: [String: UsageWindow], updatedAt: Date?) {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let quota = root["quota"] as? [String: Any] else { return ([:], nil) }
    var buckets: [String: UsageWindow] = [:]
    for group in quota["quota_groups"] as? [[String: Any]] ?? [] {
        for bucket in group["buckets"] as? [[String: Any]] ?? [] {
            guard let id = bucket["bucket_id"] as? String,
                  let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
            buckets[id] = UsageWindow(remainingPercent: agPercent(fraction: fraction),
                                      resetsAt: agDate(bucket["reset_time"] as? String))
        }
    }
    var updatedAt: Date?
    if let raw = (quota["last_updated"] as? NSNumber)?.doubleValue, raw > 0 {
        updatedAt = Date(timeIntervalSince1970: raw > 1e12 ? raw / 1000 : raw)
    }
    return (buckets, updatedAt)
}

private final class AntigravityReader {
    private let home = FileManager.default.homeDirectoryForCurrentUser

    private func json(_ relativePath: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent(relativePath)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func fetch() -> [AGAccount] {
        // Only the account e-mail is read from these two files.
        let cliEmail = json(".gemini/google_accounts.json")?["active"] as? String
        // A flat key with dots in its name, not a nested object.
        let desktopEmail = json("Library/Application Support/Antigravity/app_storage.json")?[
            "agy.onboarding.lastLoginUsername"] as? String

        var accounts: [AGAccount] = []
        let list = json(".antigravity_tools/accounts.json")?["accounts"] as? [[String: Any]] ?? []
        for entry in list where (entry["disabled"] as? Bool) != true {
            guard let id = entry["id"] as? String, let email = entry["email"] as? String,
                  id.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else { continue }
            var account = AGAccount(email: email)
            if let data = try? Data(contentsOf: home.appendingPathComponent(".antigravity_tools/accounts/\(id).json")) {
                (account.buckets, account.updatedAt) = parseToolsQuota(data)
            }
            accounts.append(account)
        }

        for index in accounts.indices {
            accounts[index].isCLI = accounts[index].email == cliEmail
            accounts[index].isDesktop = accounts[index].email == desktopEmail
        }
        return accounts
    }
}

// Desktop account first, then the CLI's, then the rest.
private func agRank(_ account: AGAccount) -> Int {
    if account.isDesktop { return 0 }
    if account.isCLI { return 1 }
    return 2
}

private func agAge(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "no data" }
    let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes)m ago" }
    if minutes < 2 * 1440 { return "\(minutes / 60)h ago" }
    return "\(minutes / 1440)d ago"
}

// MARK: - Muse

private struct MuseSnapshot: Equatable {
    let weekly: UsageWindow?
    let additionalRemainingPercent: Int?
    let additionalTokensLeft: String?
    let updatedAt: Date?
    var weeklyResetText: String? = nil
}

private func parseMuseUsage(_ data: Data) -> MuseSnapshot? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let formatter = ISO8601DateFormatter()
    let weeklyUsed = (root["weekly_used_percent"] as? NSNumber)?.doubleValue
    let reportedRemaining = (root["weekly_remaining_percent"] as? NSNumber)?.intValue
    let weeklyRemaining = weeklyUsed.map(clampRemaining(from:)) ?? reportedRemaining
    let resetsAt = (root["weekly_resets_at"] as? String).flatMap { formatter.date(from: $0) }
    let weekly: UsageWindow? = weeklyRemaining.map {
        UsageWindow(remainingPercent: max(0, min(100, $0)), resetsAt: resetsAt)
    }
    let additionalRemaining = (root["additional_remaining_percent"] as? NSNumber)?.intValue
    let additionalLeft = root["additional_tokens_left"] as? String
    let updatedAt = (root["updated_at"] as? String).flatMap { formatter.date(from: $0) }
    return MuseSnapshot(weekly: weekly, additionalRemainingPercent: additionalRemaining, additionalTokensLeft: additionalLeft, updatedAt: updatedAt)
}

private final class MuseReader {
    private let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".muse-usage.json")
    func fetch() -> MuseSnapshot? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        var snapshot = parseMuseUsage(data)
        if snapshot?.updatedAt == nil,
           let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
           let mtime = attrs[.modificationDate] as? Date {
            snapshot = snapshot.map { MuseSnapshot(weekly: $0.weekly, additionalRemainingPercent: $0.additionalRemainingPercent, additionalTokensLeft: $0.additionalTokensLeft, updatedAt: mtime) }
        }
        return snapshot
    }
}

private let museResetAnchorKey = "museResetAnchor"

/// Muse's page shows only the reset date. The time comes from one known past reset, repeated weekly at the
/// same local time, and is used only while it falls on the date the page shows.
private func museWeeklyReset(on dateText: String, anchor: Date?, now: Date, calendar: Calendar = .current) -> Date? {
    guard let anchor else { return nil }
    let weeklyTime = calendar.dateComponents([.weekday, .hour, .minute], from: anchor)
    guard let reset = calendar.nextDate(after: now, matching: weeklyTime, matchingPolicy: .nextTime) else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "d MMM"
    return dateText.hasPrefix(formatter.string(from: reset)) ? reset : nil
}

private func parseMuseWebUsage(_ text: String, updatedAt: Date = Date(), resetAnchor: Date? = nil) -> MuseSnapshot? {
    guard let weekly = text.firstMatch(of: #/^Weekly limit resets on ([^\r\n]+)\r?\n(\d{1,3})% used\b/#),
          let used = Double(weekly.2), (0...100).contains(used) else { return nil }
    let additional = text.firstMatch(of: #/\nAdditional tokens\n(\d{1,3})% used(?: \(([^)\r\n]+) tokens left\))?/#)
    let additionalUsed = additional.flatMap { Double($0.1) }.flatMap { (0...100).contains($0) ? $0 : nil }
    let resetsAt = museWeeklyReset(on: String(weekly.1), anchor: resetAnchor, now: updatedAt)
    return MuseSnapshot(
        weekly: UsageWindow(remainingPercent: clampRemaining(from: used), resetsAt: resetsAt),
        additionalRemainingPercent: additionalUsed.map(clampRemaining(from:)),
        additionalTokensLeft: additional?.2.map(String.init),
        updatedAt: updatedAt,
        weeklyResetText: String(weekly.1)
    )
}

@MainActor
private final class MuseWebReader: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private let homeURL = URL(string: "https://muse.ai/")!
    private var signInWindow: NSWindow?
    private var signInClosed: (() -> Void)?
    private var backgroundLoadBlocked = false

    private func makeWebView() -> WKWebView {
        // WebKit keeps the Muse session in this app's own website data store.
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 700))
        view.navigationDelegate = self
        return view
    }

    func showSignIn(onClose: @escaping () -> Void) {
        if let signInWindow {
            signInWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = makeWebView()
        view.uiDelegate = self
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Connect Muse — Sign in, then close this window"
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.delegate = self
        signInWindow = window
        signInClosed = onClose
        view.load(URLRequest(url: homeURL))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        signInWindow = nil
        let onClose = signInClosed
        signInClosed = nil
        onClose?()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, url.scheme == "https", let host = url.host else { return .cancel }
        if action.targetFrame?.isMainFrame == false { return .allow }
        if host == homeURL.host { return .allow }
        // Authentication redirects stay in the explicit sign-in window.
        guard webView === signInWindow?.contentView else {
            backgroundLoadBlocked = true
            return .cancel
        }
        let signInDomains = ["muse.ai", "meta.com", "facebook.com", "instagram.com"]
        return signInDomains.contains { host == $0 || host.hasSuffix("." + $0) } ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    func fetch() async -> MuseSnapshot? {
        backgroundLoadBlocked = false
        let view = makeWebView()
        // Muse leaves its app unrendered while document.visibilityState is hidden.
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
        window.orderBack(nil)
        defer {
            view.stopLoading()
            window.orderOut(nil)
        }
        view.load(URLRequest(url: homeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
        // Settings' usage data arrives after the page and dialog have loaded.
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(500))
            if backgroundLoadBlocked { return nil } // Muse redirected to its sign-in: the session ended.
            guard view.url?.host == homeURL.host else { continue }
            let result = try? await view.evaluateJavaScript(Self.readUsage, in: nil, contentWorld: .defaultClient)
            guard let text = result as? String else { continue }
            if text.isEmpty { return nil } // The sign-in screen is visible.
            let anchor = UserDefaults.standard.object(forKey: museResetAnchorKey) as? Date
            if let snapshot = parseMuseWebUsage(text, resetAnchor: anchor) { return snapshot }
        }
        return nil
    }

    private static let readUsage = #"""
        (() => {
            if (location.origin !== "https://muse.ai") return null;
            const headings = [...document.querySelectorAll("h1, h2, h3, h4, [role=heading]")];
            const visible = node => node.getClientRects().length;
            const heading = name => headings.find(node => node.textContent.trim() === name && visible(node));
            const settings = heading("Settings")?.closest("[role=dialog]");
            const usage = headings.find(node => node.textContent.trim() === "Usage" && settings?.contains(node) && visible(node));
            if (usage) {
                let weeklyOnly = null;
                for (let section = usage.parentElement; section && section !== document.body; section = section.parentElement) {
                    const text = section.innerText || "";
                    const weekly = text.match(/^Weekly limit resets on [^\r\n]+\r?\n\s*(\d{1,3}% used)\b/m);
                    if (!weekly) continue;
                    weeklyOnly = weekly[0].replace(/\r?\n\s*/, "\n");
                    const additional = text.match(/^Additional tokens\r?\n(?:Never expires\r?\n)?\s*\d{1,3}% used(?: \([^)]+\))?/m);
                    if (additional) {
                        return weeklyOnly + "\n" + additional[0].replace(/\r?\n(?:Never expires\r?\n)?\s*/, "\n");
                    }
                    if (section === settings) break;
                }
                return weeklyOnly;
            }
            if (heading("Log in or create an account")) return "";
            if (settings || !document.body?.innerText.trim()) return null;
            const menuItems = [...document.querySelectorAll("[role=menu] [role=menuitem]")];
            const item = menuItems.find(node => visible(node) &&
                node.innerText.split(/\r?\n/).some(line => line.trim() === "Settings"));
            if (item) {
                item.click();
                return null;
            }
            const buttons = [...document.querySelectorAll("button, [role=button]")];
            const label = node => (node.getAttribute("aria-label") || node.innerText || node.title || "").trim();
            const findButton = name => buttons.find(node => label(node) === name && visible(node));
            const button = findButton("Settings") ?? findButton("Menu");
            if (!button || button.getAttribute("aria-expanded") === "true") return null;
            if (button.getAttribute("aria-haspopup") === "menu") {
                button.focus();
                button.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "Enter", code: "Enter" }));
            } else {
                button.click();
            }
            return null;
        })()
        """#
}

// MARK: - Menu bar app

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let client = CodexClient()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    // Everything above this separator is rebuilt from the latest data; the rest is static.
    private let quotaEndSeparator = NSMenuItem.separator()
    private var quotaItems: [NSMenuItem] = []
    private var menuIsOpen = false
    private let failureItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")
    private let loginSettingsItem = NSMenuItem(title: "Open Login Items Settings…", action: nil, keyEquivalent: "")
    private let loginNoticeItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let antigravity = AntigravityReader()
    private var agAccounts: [AGAccount] = []
    private let museReader = MuseReader()
    @MainActor private lazy var museWebReader = MuseWebReader()
    private let museConnectItem = NSMenuItem(title: "Connect Muse…", action: nil, keyEquivalent: "")
    private let museConnectedKey = "museWebConnected"
    private var museSnapshot: MuseSnapshot?
    private var museRefreshInFlight = false
    private var museLiveUnavailable = false

    private var snapshot: UsageSnapshot?
    private var lastSuccessfulUpdate: Date?
    private var lastAttempt: Date?
    private var refreshInFlight = false
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureStatusItem()
        configureMenu()
        updateDisplay()

        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }

        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
    }

    // AppKit allows changing the menu's items here, but not in menuWillOpen.
    func menuNeedsUpdate(_ menu: NSMenu) {
        updateLaunchAtLoginMenu()
        if Date().timeIntervalSince(lastAttempt ?? .distantPast) >= refreshInterval {
            refresh()
        }
        rebuildQuotaItems()
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    @objc private func refreshFromMenu() {
        refresh()
    }

    @MainActor @objc private func connectMuse() {
        museWebReader.showSignIn { [weak self] in
            self?.refreshMuse(afterSignIn: true)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp

        do {
            switch service.status {
            case .enabled, .requiresApproval:
                try service.unregister()
            case .notRegistered, .notFound:
                try service.register()
            @unknown default:
                break
            }
            loginNoticeItem.isHidden = true
        } catch {
            setInfoTitle("⚠︎ Launch at Login: \(error.localizedDescription)", on: loginNoticeItem)
            loginNoticeItem.isHidden = false
        }

        updateLaunchAtLoginMenu(preserveError: true)
    }

    @objc private func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.toolTip = "Codex Remaining"
        statusItem.menu = menu
    }

    // Wraps long messages so an error never stretches the menu. item.title stays unset:
    // AppKit widens the menu to fit it even when the item shows a view.
    private func setInfoTitle(_ title: String, on item: NSMenuItem) {
        let width = menuRowWidth - menuRowInset - 16
        let label = NSTextField(wrappingLabelWithString: title)
        label.font = NSFont.menuFont(ofSize: 0)
        label.isSelectable = false
        let height = ceil(label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
        label.frame = NSRect(x: menuRowInset - 2, y: 4, width: width, height: height)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: menuRowWidth, height: height + 8))
        view.addSubview(label)
        item.view = view
    }

    private func configureMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        failureItem.isEnabled = false
        failureItem.isHidden = true

        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshFromMenu), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.isEnabled = true

        launchAtLoginItem.action = #selector(toggleLaunchAtLogin)
        launchAtLoginItem.target = self
        launchAtLoginItem.isEnabled = true

        loginSettingsItem.action = #selector(openLoginItemsSettings)
        loginSettingsItem.target = self
        loginSettingsItem.isEnabled = true
        loginSettingsItem.isHidden = true

        loginNoticeItem.isEnabled = false
        loginNoticeItem.isHidden = true

        let quitItem = NSMenuItem(title: "Quit Codex Remaining", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        quitItem.isEnabled = true

        museConnectItem.action = #selector(connectMuse)
        museConnectItem.target = self
        museConnectItem.isEnabled = true

        menu.addItem(quotaEndSeparator)
        menu.addItem(refreshItem)
        menu.addItem(launchAtLoginItem)
        menu.addItem(loginSettingsItem)
        menu.addItem(loginNoticeItem)
        menu.addItem(quitItem)
    }

    private func updateLaunchAtLoginMenu(preserveError: Bool = false) {
        let status = SMAppService.mainApp.status

        launchAtLoginItem.title = "Launch at Login"
        launchAtLoginItem.isEnabled = true
        loginSettingsItem.isHidden = true
        if !preserveError {
            loginNoticeItem.isHidden = true
        }

        switch status {
        case .enabled:
            launchAtLoginItem.state = .on
        case .notRegistered:
            launchAtLoginItem.state = .off
        case .requiresApproval:
            launchAtLoginItem.state = .mixed
            loginSettingsItem.isHidden = false
            if !preserveError || loginNoticeItem.isHidden {
                setInfoTitle("Login launch needs approval in System Settings", on: loginNoticeItem)
                loginNoticeItem.isHidden = false
            }
        case .notFound:
            // ServiceManagement can report notFound before it has ever seen
            // this main-app login item. Keep the control actionable and let
            // register() surface a concrete error if registration is invalid.
            launchAtLoginItem.state = .off
        @unknown default:
            launchAtLoginItem.state = .off
            launchAtLoginItem.isEnabled = false
            if !preserveError || loginNoticeItem.isHidden {
                setInfoTitle("Launch at Login status is unavailable", on: loginNoticeItem)
                loginNoticeItem.isHidden = false
            }
        }
    }

    private func refresh() {
        refreshAntigravity()
        refreshMuse()
        guard !refreshInFlight else { return }
        refreshInFlight = true
        lastAttempt = Date()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }

            do {
                let newSnapshot = try self.client.fetch()
                DispatchQueue.main.async {
                    self.applySuccess(newSnapshot)
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.applyFailure(message)
                }
            }
        }
    }

    private func refreshAntigravity() {
        // A handful of small local files, so this is read directly on the main thread.
        let accounts = antigravity.fetch()
        // Keep the last good list if the cache is briefly unavailable.
        if !accounts.isEmpty { agAccounts = accounts }
        updateDisplay()
    }

    private func refreshMuse(afterSignIn: Bool = false) {
        guard !museRefreshInFlight else { return }
        museRefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let cached = self.museReader.fetch()
            Task { @MainActor in
                defer { self.museRefreshInFlight = false }
                if let cached, cached.weekly != nil || cached.additionalRemainingPercent != nil,
                   (cached.updatedAt ?? .distantPast) >= (self.museSnapshot?.updatedAt ?? .distantPast) {
                    self.museSnapshot = cached
                }
                self.updateDisplay()
                guard afterSignIn || UserDefaults.standard.bool(forKey: self.museConnectedKey) else { return }
                let live = await self.museWebReader.fetch()
                self.museLiveUnavailable = live == nil
                if let live {
                    self.museSnapshot = live
                    UserDefaults.standard.set(true, forKey: self.museConnectedKey)
                }
                self.updateDisplay()
            }
        }
    }

    private func rebuildQuotaItems() {
        quotaItems.forEach { menu.removeItem($0) }
        quotaItems = codexItems() + [.separator()] + antigravityItems() + [.separator()] + museItems()
        for (index, item) in quotaItems.enumerated() {
            menu.insertItem(item, at: index)
        }
    }

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = false
        item.view = view
        return item
    }

    private func codexItems() -> [NSMenuItem] {
        let rows = [("5-hour", snapshot?.fiveHour), ("Weekly", snapshot?.weekly)].map { label, window in
            viewItem(QuotaRowView(label, percent: window?.remainingPercent, detail: countdown(window?.resetsAt)))
        }
        return [viewItem(SectionHeaderView("Codex", status: agAge(lastSuccessfulUpdate)))] + rows + [failureItem]
    }

    private func antigravityItems() -> [NSMenuItem] {
        // One shared age for the section: the oldest, so it never looks fresher than it is.
        let oldest = agAccounts.compactMap(\.updatedAt).min()
        let ordered = agAccounts.sorted { (agRank($0), $0.email) < (agRank($1), $1.email) }
        let rows = ordered.map { account in
            let gemini = account.buckets[agBucketGemini]
            let symbols = (account.isDesktop ? ["desktopcomputer"] : []) + (account.isCLI ? ["terminal"] : [])
            return viewItem(QuotaRowView(account.email, percent: gemini?.remainingPercent, detail: countdown(gemini?.resetsAt),
                                         symbols: symbols, toolTip: "\(account.email) · \(agAge(account.updatedAt))"))
        }
        return [viewItem(SectionHeaderView("Antigravity · Gemini weekly", status: agAge(oldest)))] + rows
    }

    private func museItems() -> [NSMenuItem] {
        let weekly = museSnapshot?.weekly
        var status = agAge(museSnapshot?.updatedAt)
        if museLiveUnavailable {
            status = "refresh failed · \(status)"
        } else if museSnapshot != nil, museSnapshot?.weeklyResetText == nil {
            status = "file snapshot · \(status)"
        }
        var items = [
            viewItem(SectionHeaderView("Muse", status: status, isWarning: museLiveUnavailable)),
            viewItem(QuotaRowView("Weekly", percent: weekly?.remainingPercent, detail: countdown(weekly?.resetsAt) ?? museSnapshot?.weeklyResetText))
        ]
        if let extra = museSnapshot?.additionalRemainingPercent {
            items.append(viewItem(QuotaRowView("Additional", percent: extra, detail: museSnapshot?.additionalTokensLeft.map { "\($0) left" })))
        }
        if museLiveUnavailable || !UserDefaults.standard.bool(forKey: museConnectedKey) {
            items.append(museConnectItem)
        }
        return items
    }

    private func applySuccess(_ newSnapshot: UsageSnapshot) {
        snapshot = newSnapshot
        lastSuccessfulUpdate = Date()
        refreshInFlight = false
        failureItem.isHidden = true
        updateDisplay()
    }

    private func applyFailure(_ message: String) {
        refreshInFlight = false
        setInfoTitle("⚠︎ \(message)", on: failureItem)
        failureItem.isHidden = false
        updateDisplay()
    }

    private func updateDisplay() {
        updateStatusTitle()
        if menuIsOpen { rebuildQuotaItems() }
    }

    private func updateStatusTitle() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        var title = "⚡"
        func append(_ label: String, _ window: UsageWindow?) {
            title += " \(label) " + (window == nil ? "–" : percentText(window))
        }

        append("5h", snapshot?.fiveHour)
        if let reset = countdown(snapshot?.fiveHour?.resetsAt) {
            title += " " + reset.replacingOccurrences(of: " ", with: "")
        }
        append(" W", snapshot?.weekly)
        // The bar shows the account the Antigravity desktop app last signed in with, else the CLI's.
        if let main = agAccounts.first(where: { $0.isDesktop }) ?? agAccounts.first(where: { $0.isCLI }) {
            append("  AG", main.buckets[agBucketGemini])
        }
        if let museWeekly = museSnapshot?.weekly {
            append("  M", museWeekly)
        }
        // One full-contrast colour: secondary grey is unreadable on the translucent menu bar.
        statusItem.button?.attributedTitle = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
    }
}

// MARK: - Self-tests

private enum SelfTestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw SelfTestFailure.failed(message)
    }
}

private func runSelfTests() -> Int32 {
    do {
        let preferred = #"{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"legacy","primary":{"usedPercent":90,"windowDurationMins":300,"resetsAt":1000}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":2000},"secondary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":3000}}}}}"#
        let snapshot = try parseUsageResponse(Data(preferred.utf8))
        try require(snapshot.fiveHour?.remainingPercent == 75, "5h remaining should be 75%")
        try require(snapshot.weekly?.remainingPercent == 60, "weekly remaining should be 60%")
        try require(snapshot.fiveHour?.resetsAt == Date(timeIntervalSince1970: 2000), "5h reset should come from codex bucket")

        let fallback = #"{"jsonrpc":"2.0","id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":-5,"windowDurationMins":300,"resetsAt":1000},"secondary":{"usedPercent":105,"windowDurationMins":10080,"resetsAt":2000}}}}"#
        let fallbackSnapshot = try parseUsageResponse(Data(fallback.utf8))
        try require(fallbackSnapshot.fiveHour?.remainingPercent == 100, "remaining must clamp to 100%")
        try require(fallbackSnapshot.weekly?.remainingPercent == 0, "remaining must clamp to 0%")

        let missingWindow = #"{"jsonrpc":"2.0","id":2,"result":{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":10,"windowDurationMins":60,"resetsAt":1000},"secondary":null}}}}"#
        let missingSnapshot = try parseUsageResponse(Data(missingWindow.utf8))
        try require(missingSnapshot.fiveHour == nil, "unknown duration must not be treated as 5h")
        try require(missingSnapshot.weekly == nil, "missing weekly window must stay unavailable")

        let start = Date(timeIntervalSince1970: 0)
        try require(countdown(Date(timeIntervalSince1970: 7_560), now: start) == "2h 06m", "under a day shows hours and minutes")
        try require(countdown(Date(timeIntervalSince1970: 273_600), now: start) == "3d 4h", "over a day shows days and hours")
        try require(countdown(start, now: start) == nil && countdown(nil) == nil, "a past or unknown reset must not show a countdown")

        try require(quotaColor(remainingPercent: 26) == .systemGreen, "above 25% is green")
        try require(quotaColor(remainingPercent: 25) == .systemOrange && quotaColor(remainingPercent: 11) == .systemOrange, "11-25% is orange")
        try require(quotaColor(remainingPercent: 10) == .systemRed, "10% and below is red")

        try require(agDate("1970-01-01T00:00:00Z") == nil, "a 1970 reset means unused, not a date")

        let tools = #"{"quota":{"last_updated":1795798860,"quota_groups":[{"buckets":[{"bucket_id":"gemini-weekly","remaining_fraction":0.7662904,"reset_time":"2026-12-04T15:12:00Z"}]},{"buckets":[{"bucket_id":"extra","remaining_fraction":0.0},{"bucket_id":"clamped","remaining_fraction":1.2}]}]}}"#
        let cached = parseToolsQuota(Data(tools.utf8))
        try require(cached.buckets[agBucketGemini]?.remainingPercent == 77, "Tools fraction 0.766 should round to 77%")
        try require(cached.buckets["extra"]?.remainingPercent == 0, "Tools 0.0 should be 0%")
        try require(cached.buckets["clamped"]?.remainingPercent == 100, "Tools fraction must clamp to 100%")
        try require(cached.updatedAt == Date(timeIntervalSince1970: 1_795_798_860), "seconds timestamp kept as seconds")
        try require(parseToolsQuota(Data("{}".utf8)).buckets.isEmpty, "a file without quota yields no data")

        let museJSON = #"{"weekly_used_percent":7,"weekly_resets_at":"2026-12-09T17:24:00Z","additional_remaining_percent":100,"additional_tokens_left":"1B","updated_at":"2026-12-02T18:41:00Z"}"#
        let muse = parseMuseUsage(Data(museJSON.utf8))
        try require(muse?.weekly?.remainingPercent == 93, "Muse weekly should have 93% remaining after using 7%")
        try require(percentText(muse?.weekly) == "93%", "Muse display must use remaining, not used percent")
        try require(muse?.weekly?.resetsAt == Date(timeIntervalSince1970: 1_796_837_040), "Muse weekly reset should be Dec 9 17:24 UTC")
        try require(muse?.additionalRemainingPercent == 100, "Muse additional remaining should be 100%")
        try require(muse?.additionalTokensLeft == "1B", "Muse additional balance should show 1B")
        try require(parseMuseUsage(Data(#"{"weekly_remaining_percent":93}"#.utf8))?.weekly?.remainingPercent == 93, "Muse should accept remaining-only files")
        try require(parseMuseUsage(Data("{}".utf8))?.weekly == nil, "an empty Muse file yields no weekly window")

        let musePage = "Weekly limit resets on 9 Dec\n14% used\nAdditional tokens\n0% used (2B tokens left)"
        let museWebUsage = parseMuseWebUsage(musePage, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try require(museWebUsage?.weekly?.remainingPercent == 86, "Muse website's used percent must be converted to remaining quota")
        try require(museWebUsage?.weeklyResetText == "9 Dec", "Show the website's reset date")
        try require(museWebUsage?.additionalRemainingPercent == 100 && museWebUsage?.additionalTokensLeft == "2B", "Use the website's additional balance")
        try require(museWebUsage?.weekly?.resetsAt == nil, "Without a known reset time, Muse shows only the date")
        var zurich = Calendar(identifier: .gregorian)
        zurich.timeZone = TimeZone(identifier: "Europe/Zurich")!
        let utc = ISO8601DateFormatter()
        let anchor = utc.date(from: "2026-12-16T17:28:00Z")
        let winter = utc.date(from: "2026-12-23T16:06:00Z")!
        let summer = utc.date(from: "2027-03-29T10:00:00Z")!
        try require(museWeeklyReset(on: "23 Dec", anchor: anchor, now: winter, calendar: zurich) == utc.date(from: "2026-12-23T17:28:00Z"), "Muse reset repeats weekly from the anchor")
        try require(museWeeklyReset(on: "31 Mar", anchor: anchor, now: summer, calendar: zurich) == utc.date(from: "2027-03-31T16:28:00Z"), "Muse reset keeps its local time across daylight saving")
        try require(museWeeklyReset(on: "24 Dec", anchor: anchor, now: winter, calendar: zurich) == nil, "A reset time that disagrees with the page's date must not be shown")
        try require(parseMuseWebUsage("Log in or create an account") == nil, "A signed-out page must not replace the last successful snapshot")
        try require(parseMuseWebUsage("Weekly limit resets on 9 Dec\n0% used")?.additionalRemainingPercent == nil, "Missing additional tokens are unavailable")

        let staleCertEnv = sanitizedChildEnvironment(
            ["SSL_CERT_FILE": "/missing/cert.pem", "CODEX_CA_CERTIFICATE": "/valid/cert.pem", "HTTPS_PROXY": "http://127.0.0.1:7890"],
            fileExists: { $0 == "/valid/cert.pem" }
        )
        try require(staleCertEnv["SSL_CERT_FILE"] == nil, "Missing SSL_CERT_FILE must be stripped")
        try require(staleCertEnv["CODEX_CA_CERTIFICATE"] == "/valid/cert.pem", "Existing CA cert file must be kept")
        try require(staleCertEnv["HTTPS_PROXY"] == "http://127.0.0.1:7890", "User proxy must be preserved outside Orca")

        let orcaEnv = sanitizedChildEnvironment([
            "ORCA_WORKTREE_ID": "abc",
            "ORCA_CODEX_HOME": "/tmp/orca-home",
            "CODEX_HOME": "/tmp/orca-home",
            "HTTPS_PROXY": "http://127.0.0.1:61925",
            "SSL_CERT_FILE": "/tmp/proxy_cert.pem",
            "HOME": "/Users/example"
        ])
        try require(orcaEnv["HTTPS_PROXY"] == nil && orcaEnv["SSL_CERT_FILE"] == nil, "Ephemeral Orca proxy/cert env must be stripped")
        try require(orcaEnv["CODEX_HOME"] == nil && orcaEnv["HOME"] == "/Users/example", "Orca CODEX_HOME must be stripped while preserving HOME")

        print("PASS: Codex Remaining self-tests")
        return 0
    } catch {
        fputs("FAIL: \(error)\n", stderr)
        return 1
    }
}

if CommandLine.arguments.contains("--self-test") {
    Darwin.exit(runSelfTests())
}

let app = NSApplication.shared
private let delegate = AppDelegate()
app.delegate = delegate
app.run()
