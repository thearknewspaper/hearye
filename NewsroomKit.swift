//
//  NewsroomKit.swift — the parts every newsroom edition shares: who this
//  build is (edition, version, links), the About window, the update check,
//  Report a Problem, What's New, Help, and relaunching. HearYe carries a copy
//  of this file; keep the two in step.
//
//  Edition facts come from Info.plist keys that build_app.sh copies in from
//  Editions/<edition>/Edition.plist:
//    NewsroomEdition       "ark" or "public"
//    NewsroomProjectURL    the app's web page
//    NewsroomRepoURL       its GitHub repo (issues), or empty
//    NewsroomUpdateFeed    a GitHub "latest release" API URL, or empty
//    NewsroomSupportEmail  where problem reports go when there is no repo
//    NewsroomUpdateToken   read-only GitHub token for a private release repo, or empty
//

import SwiftUI
import AppKit

enum AppIdentity {
    private static func info(_ key: String) -> String {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? ""
    }
    private static func url(_ key: String) -> URL? {
        URL(string: info(key)).flatMap { $0.scheme == nil ? nil : $0 }
    }
    static var name: String { info("CFBundleName").isEmpty ? "App" : info("CFBundleName") }
    static var version: String { info("CFBundleShortVersionString") }
    static var build: String { info("CFBundleVersion") }
    static var edition: String { info("NewsroomEdition").isEmpty ? "ark" : info("NewsroomEdition") }
    static var isPublic: Bool { edition == "public" }
    /// A branch build for trying out; behaves as the Ark edition.
    static var isTest: Bool { edition == "test" }
    static var editionLabel: String { isPublic ? "Public edition" : isTest ? "Test copy" : "The Ark edition" }
    static var projectURL: URL? { url("NewsroomProjectURL") }
    static var repoURL: URL? { url("NewsroomRepoURL") }
    static var updateFeed: URL? { url("NewsroomUpdateFeed") }
    static var supportEmail: String { info("NewsroomSupportEmail") }
    static var updateToken: String { info("NewsroomUpdateToken") }
    static var macOS: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Reads a text file shipped in the app's Resources, or "".
    static func resource(_ name: String, _ ext: String) -> String {
        Bundle.main.url(forResource: name, withExtension: ext)
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    /// Quits and reopens the app, for settings the engine reads once at launch.
    /// AppKit refuses to quit while a sheet is up, so sheets are closed
    /// first, and the reopen waits until this process has really exited —
    /// `open` on a still-running app only re-activates it.
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 $1 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                          Bundle.main.bundleURL.path, String(ProcessInfo.processInfo.processIdentifier)]
        try? task.run()
        for window in NSApp.windows {
            for sheet in window.sheets { window.endSheet(sheet) }
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
}

// MARK: - Update check

/// Asks the edition's release feed whether a newer version exists and, with
/// automatic updates on (the default), downloads it in the background. The
/// download is installed only if it is signed by the same Developer ID team as
/// the running app and Gatekeeper accepts it; it replaces this copy when the
/// app quits, or at once from "Install and Relaunch".
@MainActor final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum State: Equatable {
        case idle, checking, current
        case available(version: String, page: URL)
        case downloading(version: String)
        case ready(version: String)
        case failed(String)
    }
    @Published var state: State = .idle
    @Published var autoInstall: Bool = UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoInstall, forKey: Self.autoKey) }
    }

    private let lastCheckKey = "newsroomLastUpdateCheck"
    private static let autoKey = "newsroomAutoInstallUpdates"
    /// The verified new app, waiting to replace this one.
    private var staged: URL?
    private var quitHook: NSObjectProtocol?

    var isAvailable: Bool { AppIdentity.updateFeed != nil }

    /// At launch, then every six hours while the app stays open.
    func checkInBackgroundIfDue() {
        guard isAvailable else { return }
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        if Date().timeIntervalSince1970 - last > 21_600 { Task { await check() } }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(21_600))
                guard let self else { return }
                if case .ready = self.state { return }
                await self.check()
            }
        }
    }

    func check() async {
        guard let feed = AppIdentity.updateFeed else { return }
        if case .downloading = state { return }
        if case .ready = state { return }
        state = .checking
        var req = URLRequest(url: feed, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        Self.authorize(&req)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if (resp as? HTTPURLResponse)?.statusCode == 404 {
                // No release published yet: nothing newer than this build.
                state = .current
                return
            }
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                state = .failed("The release page didn't answer as expected.")
                return
            }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckKey)
            let latest = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            guard Self.isNewer(latest, than: AppIdentity.version) else { state = .current; return }
            let page = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? feed
            state = .available(version: latest, page: page)
            if autoInstall, let zip = Self.asset(in: obj) { await download(zip, version: latest, page: page) }
        } catch {
            state = .failed("Couldn't reach the release page. Check the connection and try again.")
        }
    }

    /// A private release repo needs its read-only token on every request.
    private static func authorize(_ req: inout URLRequest) {
        let token = AppIdentity.updateToken
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    }

    /// This edition's app archive among the release's files: HearYe-<v>-macOS-…zip
    /// for the Ark edition, HearYe-Public-<v>-… for the public one.
    private static func asset(in release: [String: Any]) -> URL? {
        let prefix = AppIdentity.name + (AppIdentity.isPublic ? "-Public-" : "-")
        let assets = release["assets"] as? [[String: Any]] ?? []
        return assets.first { a in
            let n = a["name"] as? String ?? ""
            return n.hasPrefix(prefix) && n.hasSuffix(".zip") && n.dropFirst(prefix.count).first?.isNumber == true
        }.flatMap { a in
            // A private repo's public download link answers 404; its API URL serves the file.
            let key = AppIdentity.updateToken.isEmpty ? "browser_download_url" : "url"
            return (a[key] as? String).flatMap(URL.init(string:))
        }
    }

    func download(_ zip: URL, version: String, page: URL) async {
        state = .downloading(version: version)
        do {
            var req = URLRequest(url: zip, timeoutInterval: 600)
            req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            Self.authorize(&req)
            let (file, resp) = try await URLSession.shared.download(for: req, delegate: DropAuthOnRedirect())
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("download failed") }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let app = try await Task.detached { () throws -> URL in
                try Self.run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path])
                guard let found = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                        .first(where: { $0.pathExtension == "app" }) else { throw UpdateError("no app in the archive") }
                try Self.verify(found)
                return found
            }.value
            staged = app
            state = .ready(version: version)
            if quitHook == nil {
                quitHook = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                  object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { UpdateChecker.shared.install(relaunch: false) }
                }
            }
        } catch {
            // Fall back to the manual download link.
            state = .available(version: version, page: page)
        }
    }

    /// Swaps the staged app in once this process has exited, keeping the old
    /// copy in the Trash, and reopens it if asked.
    func install(relaunch: Bool) {
        guard let staged else { return }
        self.staged = nil
        let target = Bundle.main.bundleURL.path
        let trash = (NSHomeDirectory() as NSString).appendingPathComponent(".Trash/\(AppIdentity.name) \(AppIdentity.version).app")
        let script = """
        while /bin/kill -0 $3 2>/dev/null; do sleep 0.2; done
        /bin/rm -rf "$4"; /bin/mv "$1" "$4" && /bin/mv "$0" "$1" || /bin/mv "$4" "$1"
        /usr/bin/xattr -dr com.apple.quarantine "$1" 2>/dev/null
        [ "$2" = 1 ] && /usr/bin/open "$1"
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, staged.path, target, relaunch ? "1" : "0",
                          String(ProcessInfo.processInfo.processIdentifier), trash]
        try? task.run()
        if relaunch {
            for window in NSApp.windows { for sheet in window.sheets { window.endSheet(sheet) } }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// Same signing team as this app, and accepted by Gatekeeper (notarized).
    nonisolated private static func verify(_ app: URL) throws {
        func team(_ path: String) -> String? {
            let out = (try? output("/usr/bin/codesign", ["-dv", path])) ?? ""
            return out.split(separator: "\n").first { $0.hasPrefix("TeamIdentifier=") }
                .map { String($0.dropFirst("TeamIdentifier=".count)) }
        }
        guard let mine = team(Bundle.main.bundlePath), mine != "not set", team(app.path) == mine
        else { throw UpdateError("the download isn't signed by the same developer") }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try run("/usr/sbin/spctl", ["-a", "-t", "exec", app.path])
    }

    nonisolated private static func output(_ tool: String, _ args: [String]) throws -> String {
        let p = Process(); let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError("\(tool) failed") }
        return String(decoding: data, as: UTF8.self)
    }
    nonisolated private static func run(_ tool: String, _ args: [String]) throws { _ = try output(tool, args) }

    /// GitHub hands the file off to storage that refuses the GitHub token.
    private final class DropAuthOnRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            var next = request
            if request.url?.host != task.originalRequest?.url?.host {
                next.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            return next
        }
    }

    struct UpdateError: Error { let message: String; init(_ m: String) { message = m } }

    /// Numeric, part by part: 1.10.0 is newer than 1.9.2.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

// MARK: - Report a problem

enum ProblemReport {
    /// Version, system and the app's recent log lines, for the user to read
    /// before sending anything. `subsystem` is the app's os.Logger subsystem.
    static func compose(subsystem: String) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        task.arguments = ["show", "--last", "2h", "--style", "compact",
                          "--predicate", "subsystem == \"\(subsystem)\""]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        var logTail = ""
        if (try? task.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            logTail = lines.suffix(200).joined(separator: "\n")
        }
        return """
        What happened (please describe):


        What you expected:


        ---
        \(AppIdentity.name) \(AppIdentity.version) (\(AppIdentity.build)), \(AppIdentity.editionLabel)
        macOS \(AppIdentity.macOS), \(machine())

        Recent log:
        \(logTail.isEmpty ? "(none)" : logTail)
        """
    }

    private static func machine() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    /// A GitHub issue with the report filled in, trimmed to fit a URL.
    static func issueURL(body: String) -> URL? {
        guard let repo = AppIdentity.repoURL else { return nil }
        var c = URLComponents(url: repo.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "title", value: "Problem: "),
                         URLQueryItem(name: "body", value: String(body.prefix(6000)))]
        return c?.url
    }

    static func mailURL(body: String) -> URL? {
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = AppIdentity.supportEmail
        c.queryItems = [URLQueryItem(name: "subject", value: "\(AppIdentity.name) \(AppIdentity.version) problem"),
                        URLQueryItem(name: "body", value: String(body.prefix(6000)))]
        return c.url
    }
}

/// Shows the report so the user sees exactly what would be sent, then hands
/// it to GitHub or Mail. Nothing goes anywhere without that click.
struct ProblemReportView: View {
    let subsystem: String
    @State private var text = "Gathering version and recent log…"

    /// Lives in its own window, so closing means closing that window.
    private func dismiss() { NSApp.keyWindow?.close() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Report a Problem").font(.headline)
            Text("Describe what went wrong at the top. Everything below it is the app version, your macOS version and the app's recent log — read it over and delete anything you'd rather not share.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 11, design: .monospaced))
                .frame(minWidth: 560, minHeight: 320)
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let url = ProblemReport.issueURL(body: text) {
                    Button("Open on GitHub…") { NSWorkspace.shared.open(url); dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else if let url = ProblemReport.mailURL(body: text) {
                    Button("Email…") { NSWorkspace.shared.open(url); dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .task {
            let s = subsystem
            text = await Task.detached { ProblemReport.compose(subsystem: s) }.value
        }
    }
}

// MARK: - About

struct AboutView: View {
    /// Third-party notices, plain text; empty hides the section.
    var notices: String = ""
    var pitch: String
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        VStack(spacing: 12) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon).resizable().frame(width: 96, height: 96)
            }
            Text(AppIdentity.name).font(.system(size: 22, weight: .semibold))
            Text("Version \(AppIdentity.version) (\(AppIdentity.build)) · \(AppIdentity.editionLabel)")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Text(pitch).font(.system(size: 12)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                if let u = AppIdentity.projectURL { Link("Website", destination: u) }
                if let u = AppIdentity.repoURL { Link("Source & issues", destination: u) }
            }
            .font(.system(size: 12))
            if updates.isAvailable { UpdateStatusRow() }
            VStack(spacing: 3) {
                Text("By Kevin Hessel")
                    .font(.system(size: 11, weight: .medium))
                Text("Built for The Ark, the weekly newspaper serving Tiburon, Belvedere and Strawberry since 1973.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Link("thearknewspaper.com", destination: URL(string: "https://www.thearknewspaper.com")!)
                    .font(.system(size: 10))
                Text("Free to use · MIT License")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !notices.isEmpty {
                DisclosureGroup("Acknowledgments") {
                    ScrollView {
                        Text(notices).font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 160)
                }
                .font(.system(size: 11))
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}

struct UpdateStatusRow: View {
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        HStack(spacing: 8) {
            switch updates.state {
            case .idle:
                EmptyView()
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking…")
            case .current:
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
                Text("You have the latest version.")
            case .available(let v, let page):
                Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
                Text("Version \(v) is available.")
                Button("Download…") { NSWorkspace.shared.open(page) }
            case .downloading(let v):
                ProgressView().controlSize(.small)
                Text("Downloading version \(v)…")
            case .ready(let v):
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                Text("Version \(v) installs when you quit.")
                Button("Install and Relaunch") { updates.install(relaunch: true) }
            case .failed(let msg):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(msg)
            }
            switch updates.state {
            case .checking, .downloading, .ready: EmptyView()
            default: Button("Check for Updates") { Task { await updates.check() } }
            }
        }
        .font(.system(size: 11))
        Toggle("Download and install updates automatically", isOn: $updates.autoInstall)
            .toggleStyle(.checkbox).font(.system(size: 11))
    }
}

/// One quiet line for the top of the main window: version, edition and the
/// update check, without opening About.
struct AppVersionLine: View {
    @ObservedObject private var updates = UpdateChecker.shared

    private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.bordered).controlSize(.small)
    }

    var body: some View {
        HStack(spacing: 6) {
            Text("Version \(AppIdentity.version) · \(AppIdentity.editionLabel)")
            if AppIdentity.updateFeed != nil {
                Text("·")
                switch updates.state {
                case .checking:
                    ProgressView().controlSize(.mini)
                    Text("Checking…")
                case .available(let v, let page):
                    Text("\(v) is available.")
                    link("Download…") { NSWorkspace.shared.open(page) }
                case .downloading(let v):
                    ProgressView().controlSize(.mini)
                    Text("Downloading \(v)…")
                case .ready(let v):
                    Text("\(v) is ready.")
                    link("Install and Relaunch") { updates.install(relaunch: true) }
                case .current:
                    Text("Up to date.")
                    link("Check Again") { Task { await updates.check() } }
                case .failed(let msg):
                    Text("Couldn't check.").help(msg)
                    link("Try Again") { Task { await updates.check() } }
                case .idle:
                    link("Check for Updates") { Task { await updates.check() } }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

// MARK: - What's New

/// Shown once after each update, from the bundled WhatsNew.txt. Not on a
/// first install — the welcome covers that.
enum WhatsNew {
    private static let key = "newsroomLastSeenVersion"

    /// True when this version is new to a returning user; records it either way.
    static func shouldShow() -> Bool {
        let last = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(AppIdentity.version, forKey: key)
        guard let last, last != AppIdentity.version else { return false }
        return !AppIdentity.resource("WhatsNew", "txt").isEmpty
    }
}

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What's new in \(AppIdentity.name) \(AppIdentity.version)").font(.headline)
            ScrollView {
                Text(AppIdentity.resource("WhatsNew", "txt"))
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(width: 480, height: 280)
            HStack { Spacer(); Button("OK") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(18)
    }
}

// MARK: - Help

enum HelpBook {
    /// Opens the bundled guide (Help.html) in the browser, where ⌘F searches
    /// it and it works offline. Falls back to the web page.
    static func open(anchor: String? = nil) {
        if let url = Bundle.main.url(forResource: "Help", withExtension: "html") {
            var target = url
            if let anchor, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                c.fragment = anchor
                target = c.url ?? url
            }
            NSWorkspace.shared.open(target)
        } else if let u = AppIdentity.projectURL {
            NSWorkspace.shared.open(u)
        }
    }
}

/// The standard Help and app-menu items every edition gets. The app declares
/// Window scenes with ids "about" and "report" for these to open.
struct NewsroomCommands: Commands {
    var appHelp: (() -> Void)?
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About \(AppIdentity.name)") { openWindow(id: "about") }
            if AppIdentity.updateFeed != nil {
                Button("Check for Updates…") {
                    openWindow(id: "about")
                    Task { await UpdateChecker.shared.check() }
                }
            }
        }
        CommandGroup(replacing: .help) {
            if let appHelp {
                Button("\(AppIdentity.name) Quick Tips") { appHelp() }
                    .keyboardShortcut("?", modifiers: .command)
            }
            Button("\(AppIdentity.name) Guide") { HelpBook.open() }
            Divider()
            Button("Report a Problem…") { openWindow(id: "report") }
            if let u = AppIdentity.projectURL {
                Button("\(AppIdentity.name) Website") { NSWorkspace.shared.open(u) }
            }
        }
    }
}
