import SwiftUI
import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers
import UserNotifications
import os

private let downloaderUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17.0 Safari/605.1.15"

private let downloadLog = Logger(subsystem: "com.kevin.hearye", category: "download")
private let watcherLog = Logger(subsystem: "com.kevin.hearye", category: "watcher")

/// Vimeo walls its watch pages behind a login and its player endpoints behind
/// TLS fingerprinting, but embeddable videos still play anonymously through
/// the embed player. Rewrite a vimeo.com link to the embed player and have
/// yt-dlp impersonate a real browser — the bundled curl_cffi supplies the
/// TLS disguise. Returns nil for anything that is not a Vimeo video link.
private func vimeoAdjustment(for url: String) -> (url: String, extraArguments: [String])? {
    guard let regex = try? NSRegularExpression(
        pattern: #"(?:player\.)?vimeo\.com/(?:video/)?(\d+)(?:/([0-9a-f]+))?"#),
        let match = regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
        let idRange = Range(match.range(at: 1), in: url) else { return nil }
    var playerURL = "https://player.vimeo.com/video/\(url[idRange])"
    if let hashRange = Range(match.range(at: 2), in: url) {
        // Unlisted videos carry their access hash in the path; the embed
        // player wants it as ?h=.
        playerURL += "?h=\(url[hashRange])"
    }
    return (playerURL, ["--impersonate", "chrome"])
}

/// Shared by the GUI model and the headless channel watcher, which runs
/// outside the main actor and therefore cannot use DownloaderModel's statics.
private func bundledExecutable(named name: String) -> String? {
    var candidates: [String] = []
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path {
        candidates.append(bundled)
    }
    candidates += [
        "/opt/homebrew/bin/\(name)",
        "/usr/local/bin/\(name)",
        "/usr/bin/\(name)"
    ]
    return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
}

private enum AudioFormat: String, CaseIterable, Identifiable {
    case m4a
    case wav

    var id: String { rawValue }

    var label: String {
        switch self {
        case .m4a: return "M4A (compact, recommended)"
        case .wav: return "WAV (large, uncompressed)"
        }
    }
}

/// How much the app actually knows about a link before downloading it.
/// Only `.confirmed` earns a verification badge in the UI — anything else is
/// a guess that yt-dlp will test at download time.
private enum ProbeConfidence {
    case confirmed      // a real media source was located
    case likely         // yt-dlp reported a title, so the URL resolves
    case unverified     // nothing was checked; yt-dlp will find out

    var systemImage: String {
        switch self {
        case .confirmed: return "checkmark.seal.fill"
        case .likely: return "checkmark.circle"
        case .unverified: return "questionmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .confirmed: return .green
        case .likely: return .accentColor
        case .unverified: return .secondary
        }
    }
}

private struct ProbeResult {
    let inputURL: URL
    let downloadURL: URL
    let refererURL: URL?
    let title: String
    let kind: String
    let detail: String
    var confidence: ProbeConfidence
    /// The YouTube channel, and the day a live stream aired (yyyy-MM-dd).
    var channelID: String?
    var channelName: String?
    var broadcast: String?
}

private enum ResolverError: LocalizedError {
    case invalidURL
    case unavailable(String)
    case noMediaFound

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a complete public URL, including https://."
        case .unavailable(let message):
            return message
        case .noMediaFound:
            return "The page loaded, but no public audio/video source was found."
        }
    }
}

/// Only http(s) targets may ever be handed to yt-dlp or re-fetched. Scraped page
/// content is untrusted: without this a crafted page could point the downloader at
/// file://, data://, or a host on the loopback/link-local range.
private func isAllowedMediaURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
    guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
    if host == "localhost" || host.hasSuffix(".localhost") { return false }
    if host == "127.0.0.1" || host.hasPrefix("127.") || host == "::1" { return false }
    if host.hasPrefix("169.254.") { return false }          // link-local / cloud metadata
    if host.hasPrefix("10.") || host.hasPrefix("192.168.") { return false }
    return true
}

private func isGranicusHost(_ host: String) -> Bool {
    let h = host.lowercased()
    return h == "granicus.com" || h.hasSuffix(".granicus.com")
}

/// Decode only whole UTF-8 sequences out of `buffer`, leaving any trailing partial
/// sequence in place for the next read. Previously a chunk boundary landing inside a
/// multi-byte character discarded the entire 8 KB read.
private func decodeAvailableUTF8(_ buffer: inout Data) -> String? {
    guard !buffer.isEmpty else { return nil }
    if let whole = String(data: buffer, encoding: .utf8) {
        buffer.removeAll(keepingCapacity: true)
        return whole
    }
    var drop = 1
    while drop <= 3 && drop < buffer.count {
        let head = buffer.prefix(buffer.count - drop)
        if let text = String(data: head, encoding: .utf8) {
            buffer = Data(buffer.suffix(drop))
            return text
        }
        drop += 1
    }
    return nil
}

/// Strip invisible and control characters that ride along when a URL is copied out of
/// a PDF agenda, an email body, or a web page. These are the main reason a pasted URL
/// fails to round-trip through URL(string:).
private func sanitizeURLText(_ raw: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in raw.unicodeScalars {
        if scalar.properties.isDefaultIgnorableCodePoint { continue }
        if CharacterSet.controlCharacters.contains(scalar) { continue }
        scalars.append(scalar)
    }
    return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Resumes a continuation at most once, from whichever of the termination handler,
/// launch failure, or timeout gets there first.
private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

private struct SourceResolver {
    // One session for the process rather than one per inspection, which previously
    // leaked a URLSession on every attempt.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = [
            "User-Agent": downloaderUserAgent,
            "Accept-Language": "en-US,en;q=0.9"
        ]
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        return URLSession(configuration: configuration)
    }()

    private static let maximumPageBytes = 8 * 1024 * 1024

    func resolve(_ input: URL) async throws -> ProbeResult {
        let host = (input.host ?? "").lowercased()
        let path = input.path.lowercased()

        if isGranicusHost(host) {
            // A player redesign must not make the app *less* capable than the generic
            // path every other URL already takes — fall through instead of failing.
            do {
                return try await resolveGranicus(input)
            } catch {
                downloadLog.error("Granicus scrape failed, falling back to yt-dlp: \(String(describing: error), privacy: .public)")
                return ProbeResult(
                    inputURL: input,
                    downloadURL: input,
                    refererURL: nil,
                    title: "Granicus meeting",
                    kind: "Granicus",
                    detail: "The player layout was not recognised, so yt-dlp will resolve this link directly.",
                    confidence: .unverified
                )
            }
        }

        // A Swagit meeting page embeds its stream; find it off the main actor.
        if host.hasSuffix(".swagit.com"), path.range(of: #"/videos/\d+$"#, options: .regularExpression) != nil {
            let target = input.absoluteString
            let stream = await Task.detached { MeetingWatcher.resolvePlayable(target) }.value
            if stream != target, let streamURL = URL(string: stream) {
                return ProbeResult(
                    inputURL: input,
                    downloadURL: streamURL,
                    refererURL: input,
                    title: "Swagit meeting",
                    kind: "Swagit",
                    detail: "Found the meeting's video stream on its Swagit page.",
                    confidence: .likely
                )
            }
        }

        if host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be" {
            return ProbeResult(
                inputURL: input,
                downloadURL: input,
                refererURL: nil,
                title: "YouTube video",
                kind: "YouTube",
                detail: "yt-dlp will resolve the best available audio stream.",
                confidence: .unverified
            )
        }

        if path.hasSuffix(".m3u8") || path.hasSuffix(".mp4") || path.hasSuffix(".webm") || path.hasSuffix(".mp3") {
            return ProbeResult(
                inputURL: input,
                downloadURL: input,
                refererURL: nil,
                title: "Direct media URL",
                kind: "Direct media",
                detail: "The supplied media URL will be downloaded and converted to audio.",
                confidence: .unverified
            )
        }

        return ProbeResult(
            inputURL: input,
            downloadURL: input,
            refererURL: nil,
            title: "Public media URL",
            kind: "Auto-detected",
            detail: "yt-dlp will identify the public media source.",
            confidence: .unverified
        )
    }

    private func resolveGranicus(_ input: URL) async throws -> ProbeResult {
        let page = try await fetch(input)
        // Resolve relative links against the URL actually landed on, not the one
        // requested — municipal vanity URLs commonly 301 onto <city>.granicus.com.
        let playerURL = playerURLFromPage(page.html, baseURL: page.finalURL)
            ?? fallbackPlayerURL(for: page.finalURL)
            ?? page.finalURL

        let playerHTML: String
        let playerBase: URL
        if playerURL == page.finalURL {
            playerHTML = page.html
            playerBase = page.finalURL
        } else {
            guard isAllowedMediaURL(playerURL) else { throw ResolverError.noMediaFound }
            let playerPage = try await fetch(playerURL)
            playerHTML = playerPage.html
            playerBase = playerPage.finalURL
        }

        guard let sourceString = mediaSource(in: playerHTML),
              let sourceURL = normalizedURL(sourceString, baseURL: playerBase),
              isAllowedMediaURL(sourceURL) else {
            throw ResolverError.noMediaFound
        }

        let title = pageTitle(page.html)
            ?? pageTitle(playerHTML)
            ?? "Granicus public meeting"

        return ProbeResult(
            inputURL: input,
            downloadURL: sourceURL,
            refererURL: playerURL,
            title: title,
            kind: "Granicus",
            detail: "Found the public player frame and its HLS media source.",
            confidence: .confirmed
        )
    }

    private func fetch(_ url: URL) async throws -> (html: String, finalURL: URL) {
        var request = URLRequest(url: url)
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await Self.session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                throw ResolverError.unavailable("The public page returned HTTP \(httpResponse.statusCode).")
            }
            guard data.count <= Self.maximumPageBytes else {
                throw ResolverError.unavailable("The public page was too large to inspect.")
            }
            let body = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
            guard let html = body else {
                throw ResolverError.unavailable("The page response was not readable text.")
            }
            let landed = response.url ?? url
            guard isAllowedMediaURL(landed) else {
                throw ResolverError.unavailable("The page redirected somewhere the app will not follow.")
            }
            return (html, landed)
        } catch let error as ResolverError {
            throw error
        } catch {
            throw ResolverError.unavailable("Could not load the public page: \(error.localizedDescription)")
        }
    }

    private func playerURLFromPage(_ html: String, baseURL: URL) -> URL? {
        let pattern = #"<iframe[^>]+src\s*=\s*[\"']([^\"']*\/videos\/[^\"']+)[\"']"#
        guard let value = firstMatch(pattern, in: html, options: [.caseInsensitive]) else { return nil }
        return normalizedURL(value, baseURL: baseURL)
    }

    private func fallbackPlayerURL(for input: URL) -> URL? {
        guard let host = input.host,
              let components = URLComponents(url: input, resolvingAgainstBaseURL: false),
              let clipID = components.queryItems?.first(where: { $0.name == "clip_id" })?.value,
              !clipID.isEmpty else { return nil }

        var player = URLComponents()
        player.scheme = input.scheme ?? "https"
        player.host = host
        player.path = "/videos/\(clipID)/player"
        player.queryItems = [
            URLQueryItem(name: "autoplay", value: "1"),
            URLQueryItem(name: "captions", value: "false")
        ]
        return player.url
    }

    private func mediaSource(in html: String) -> String? {
        let sourcePattern = #"<(?:source|video)[^>]+(?:src|data-src)\s*=\s*[\"']([^\"']+)[\"']"#
        if let source = firstMatch(sourcePattern, in: html, options: [.caseInsensitive]) {
            return decodeHTML(source)
        }

        // Some player versions place the source inside an inline script.
        let mediaURLPattern = #"https?:\\/\\/[^\"'\s<>]+\.(?:m3u8|mp4)(?:[^\"'\s<>]*)"#
        return firstMatch(mediaURLPattern, in: html).map { decodeHTML($0).replacingOccurrences(of: "\\/", with: "/") }
    }

    private func normalizedURL(_ value: String, baseURL: URL) -> URL? {
        let decoded = decodeHTML(value).replacingOccurrences(of: "\\/", with: "/")
        if decoded.hasPrefix("//") {
            return URL(string: "https:\(decoded)")
        }
        return URL(string: decoded, relativeTo: baseURL)?.absoluteURL
    }

    private func pageTitle(_ html: String) -> String? {
        guard let title = firstMatch(#"<title[^>]*>(.*?)</title>"#, in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let cleaned = decodeHTML(title).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private func firstMatch(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, options: [], range: range), match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[valueRange])
    }

    /// Signed CDN URLs routinely carry `&#38;`; leaving it encoded corrupts the query
    /// and the download fails for a video that is actually available.
    private func decodeHTML(_ value: String) -> String {
        var out = value
        let entities = [
            ("&#x2F;", "/"), ("&#47;", "/"),
            ("&quot;", "\""), ("&#34;", "\""),
            ("&apos;", "'"), ("&#39;", "'"),
            ("&lt;", "<"), ("&#60;", "<"),
            ("&gt;", ">"), ("&#62;", ">"),
            ("&#38;", "&"), ("&#x26;", "&"),
            ("&amp;", "&")   // last: so &amp;#38; collapses correctly
        ]
        for (entity, replacement) in entities {
            out = out.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        return out
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

@MainActor
private final class DownloaderModel: ObservableObject {
    /// Set while any window has a download in flight, so the app can warn on quit.
    static var activeDownloadCount = 0

    @Published var urlText = "" {
        didSet {
            guard urlText != oldValue else { return }
            invalidateInspectionForURLChange()
            scheduleAutoInspect()
        }
    }
    @Published var filename: String {
        didSet {
            guard !isApplyingAutomaticFilename, filename != oldValue else { return }
            hasManualFilename = true
        }
    }
    @Published var format: AudioFormat = .m4a
    @Published private(set) var probe: ProbeResult?
    @Published private(set) var isInspecting = false
    @Published private(set) var isDownloading = false
    @Published private(set) var isConverting = false
    @Published private(set) var progress: Double?
    @Published private(set) var status = "Paste a public YouTube or meeting URL to begin."
    @Published private(set) var errorMessage: String?
    @Published private(set) var didFail = false
    @Published private(set) var lastOutputURL: URL?
    /// True once the currently inspected link has been saved, until the link
    /// changes. Drives the post-download button state: a still-prominent
    /// "Download audio" read as "not done yet" and invited a pointless re-run.
    @Published private(set) var hasSavedCurrentLink = false

    private var process: Process?
    private var outputPipe: Pipe?
    private var outputBuffer = ""
    private var inspectionTask: Task<Void, Never>?
    private var autoInspectTask: Task<Void, Never>?
    private var inspectionToken = UUID()
    private var isApplyingAutomaticFilename = false
    private var hasManualFilename = false
    private var wasCancelled = false
    private var didFinishCurrentDownload = false
    private var observedOutputPath: String?
    private var currentInfo: RecordingInfo?
    private var currentLinks: [String] = []
    /// The inspected link's meeting, when HearYe already has it.
    @Published private(set) var alreadySaved: SavedRecording?
    private var skippedExistingFile = false
    /// Waiting for disk space; the download starts itself when there is room.
    @Published private(set) var isHeldForSpace = false
    private var holdTask: Task<Void, Never>?
    private var stagingDirectory: URL?

    init() {
        filename = "meeting-audio-\(Self.filenameDate())"
    }

    var downloadsDirectory: URL { MeetingWatcher.outputDirectory() }

    var canDownload: Bool {
        probe != nil && !isInspecting && !isDownloading && !isHeldForSpace
    }

    // MARK: - Inspection

    func inspect() {
        guard !isDownloading else { return }
        releaseHold()
        autoInspectTask?.cancel()
        inspectionTask?.cancel()
        errorMessage = nil
        didFail = false
        probe = nil
        alreadySaved = nil
        hasSavedCurrentLink = false

        let trimmed = sanitizeURLText(urlText)
        guard let inputURL = URL(string: trimmed),
              let scheme = inputURL.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              inputURL.host != nil else {
            isInspecting = false
            errorMessage = ResolverError.invalidURL.localizedDescription
            didFail = true
            status = "The URL needs attention."
            return
        }

        isInspecting = true
        status = "Inspecting public media source…"

        let token = UUID()
        inspectionToken = token

        inspectionTask = Task { [weak self] in
            // Whatever happens — success, failure, cancellation, or a URL that changed
            // underneath us — the spinner is released as long as this task still owns
            // the inspection. Previously an early return could strand it forever.
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.inspectionToken == token else { return }
                    self.isInspecting = false
                    self.inspectionTask = nil
                }
            }

            do {
                let result = try await SourceResolver().resolve(inputURL)
                try Task.checkCancellation()
                let titled = await Self.titled(result)
                try Task.checkCancellation()

                guard let self, self.inspectionToken == token else { return }
                probe = titled
                alreadySaved = MeetingWatcher.alreadySaved(titled)
                switch titled.confidence {
                case .confirmed:
                    status = "Found a \(titled.kind.lowercased()) media source."
                case .likely:
                    status = "Ready to download \(titled.kind.lowercased()) audio."
                case .unverified:
                    status = "Link accepted — yt-dlp will resolve it when you download."
                }
                if !hasManualFilename {
                    applyAutomaticFilename(titled)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.inspectionToken == token else { return }
                status = "Inspection failed."
                didFail = true
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Debounced auto-inspection. This replaces the old paste interception, so pasting,
    /// typing and dropping a URL all behave identically and Cmd-V keeps its normal
    /// insert-at-cursor semantics.
    private func scheduleAutoInspect() {
        autoInspectTask?.cancel()
        guard !isDownloading else { return }

        let candidate = sanitizeURLText(urlText)
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, host.contains("."), !host.hasSuffix(".") else { return }

        autoInspectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            guard sanitizeURLText(self.urlText) == candidate else { return }
            guard !self.isInspecting, !self.isDownloading else { return }
            self.inspect()
        }
    }

    private func invalidateInspectionForURLChange() {
        releaseHold()
        inspectionToken = UUID()          // orphan any in-flight inspection
        inspectionTask?.cancel()
        inspectionTask = nil
        probe = nil
        alreadySaved = nil
        isInspecting = false
        // A new link deserves a fresh auto-title; this previously latched forever after
        // one manual rename and silently reused the old name for every later meeting.
        hasManualFilename = false

        guard !isDownloading else { return }   // don't stomp a running download's status
        errorMessage = nil
        didFail = false
        progress = nil
        status = sanitizeURLText(urlText).isEmpty
            ? "Paste a public YouTube or meeting URL to begin."
            : "Link changed — inspecting…"
    }

    static func titled(_ result: ProbeResult) async -> ProbeResult {
        let placeholderTitles = ["YouTube video", "Public media URL", "Direct media URL", "Granicus meeting"]
        guard placeholderTitles.contains(result.title),
              let ytDlpPath = Self.executable(named: "yt-dlp") else {
            return result
        }

        var arguments = [
            "--ignore-config",
            "--no-playlist",
            "--no-warnings",
            "--skip-download",
            "--socket-timeout", "15",
            "--print", "%(channel_id)s\t%(channel)s\t%(release_timestamp)s\t%(title)s"
        ]
        if let denoPath = Self.executable(named: "deno") {
            arguments += ["--js-runtimes", "deno:\(denoPath)"]
        }
        if let refererURL = result.refererURL {
            arguments += ["--referer", refererURL.absoluteString]
        }
        var probeTarget = result.downloadURL.absoluteString
        if let adjusted = vimeoAdjustment(for: probeTarget) {
            probeTarget = adjusted.url
            arguments += adjusted.extraArguments
        }
        arguments += ["--", probeTarget]

        guard let line = await Self.runTitleProbe(executable: ytDlpPath, arguments: arguments) else {
            return result
        }
        // Title last, so a tab in it can't shift the others. "NA" = not given.
        let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 4, !fields[3].isEmpty else { return result }

        return ProbeResult(
            inputURL: result.inputURL,
            downloadURL: result.downloadURL,
            refererURL: result.refererURL,
            title: fields[3],
            kind: result.kind,
            detail: result.detail,
            confidence: result.confidence == .confirmed ? .confirmed : .likely,
            channelID: fields[0] == "NA" ? nil : fields[0],
            channelName: fields[1] == "NA" ? nil : fields[1],
            broadcast: Double(fields[2]).map { MeetingWatcher.dayStamp.string(from: Date(timeIntervalSince1970: $0)) }
        )
    }

    /// Cancellable, deadline-bounded title probe. The old version could suspend forever:
    /// its continuation was resumed only from the termination handler, Task.cancel()
    /// could not reach it, and the spawned process was never terminated.
    private static func runTitleProbe(executable: String, arguments: [String]) async -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        let gate = ResumeGate()

        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(25))
            if task.isRunning { task.terminate() }
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                task.terminationHandler = { _ in
                    guard gate.claim() else { return }
                    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                    let value = String(data: data, encoding: .utf8)?
                        .split(whereSeparator: \.isNewline)
                        .first
                        .map(String.init)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { $0.isEmpty ? nil : $0 }
                    continuation.resume(returning: value)
                }
                do {
                    try task.run()
                } catch {
                    if gate.claim() { continuation.resume(returning: nil) }
                }
            }
        } onCancel: {
            if task.isRunning { task.terminate() }
        }
    }

    // MARK: - Download

    func startDownload() {
        guard let probe, !isDownloading else { return }
        autoInspectTask?.cancel()
        errorMessage = nil
        didFail = false
        wasCancelled = false
        didFinishCurrentDownload = false
        observedOutputPath = nil
        currentInfo = MeetingWatcher.recordingInfo(for: probe)
        currentLinks = [probe.inputURL.absoluteString, probe.downloadURL.absoluteString]
        alreadySaved = nil
        skippedExistingFile = false
        hasSavedCurrentLink = false

        guard let ytDlpPath = Self.executable(named: "yt-dlp"),
              let ffmpegPath = Self.executable(named: "ffmpeg") else {
            errorMessage = "This Mac needs yt-dlp and FFmpeg. Install them with: brew install yt-dlp ffmpeg"
            didFail = true
            status = "Required command-line tools are missing."
            return
        }

        let directory = downloadsDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Could not use \(directory.path): \(error.localizedDescription)"
            didFail = true
            status = "The save folder (\(MeetingWatcher.displayPath(directory))) is not available."
            return
        }

        if let free = DiskSpace.shortage(at: directory, wav: format == .wav) {
            holdForSpace(free: free)
            return
        }

        // Never reuse an existing name. yt-dlp with --no-overwrites would skip the
        // download, exit 0, and the app would report a save that never happened.
        let baseName = uniqueBaseName(safeBaseName(filename), extension: format.rawValue, in: directory)
        if baseName != safeBaseName(filename) {
            isApplyingAutomaticFilename = true
            filename = baseName
            isApplyingAutomaticFilename = false
        }
        let outputURL = directory.appendingPathComponent("\(baseName).\(format.rawValue)")
        MeetingWatcher.launchTranscriber()
        stagingDirectory = makeStagingDirectory(for: directory)

        var arguments = [
            "--ignore-config",
            "--no-playlist",
            "--newline",
            "--progress",
            "--no-overwrites",
            "--extract-audio",
            "--audio-format", format.rawValue,
            "--audio-quality", "0",
            "--socket-timeout", "30",
            "--retries", "10",
            "--fragment-retries", "10",
            // YouTube demands a "proof of origin" token for its ordinary players,
            // and no token provider ships with this app. Without one yt-dlp falls
            // back to the android_vr player, whose media URLs YouTube throttles to
            // a standstill and then refuses with HTTP 403. The embedded player
            // needs no token, so ask for it first; "default" stays on the end so
            // videos that forbid embedding still resolve the ordinary way.
            "--extractor-args", "youtube:player_client=web_embedded,default",
            "--ffmpeg-location", ffmpegPath,
            "--paths", "home:\(directory.path)",
            "--output", "\(baseName).%(ext)s"
        ]
        if let stagingDirectory {
            arguments += ["--paths", "temp:\(stagingDirectory.path)"]
        }

        // Solving those player challenges requires a JavaScript runtime. Without
        // one, yt-dlp warns and quietly falls back to formats YouTube rejects
        // with HTTP 403 — invisible on a dev Mac, where Homebrew's deno gets
        // found, and fatal on a reporter's Mac, which has no runtime at all.
        if let denoPath = Self.executable(named: "deno") {
            arguments += ["--js-runtimes", "deno:\(denoPath)"]
        }

        if let refererURL = probe.refererURL {
            arguments += ["--referer", refererURL.absoluteString]
        }
        var downloadTarget = probe.downloadURL.absoluteString
        if let adjusted = vimeoAdjustment(for: downloadTarget) {
            downloadTarget = adjusted.url
            arguments += adjusted.extraArguments
        }
        arguments += ["--", downloadTarget]

        let task = Process()
        task.executableURL = URL(fileURLWithPath: ytDlpPath)
        task.arguments = arguments

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        outputPipe = pipe
        outputBuffer = ""
        process = task
        isDownloading = true
        isConverting = false
        progress = nil
        lastOutputURL = nil
        status = "Starting download…"
        Self.activeDownloadCount += 1

        downloadLog.notice("Starting yt-dlp for \(probe.downloadURL.absoluteString, privacy: .public) -> \(outputURL.path, privacy: .public)")

        do {
            try task.run()

            let readerQueue = DispatchQueue(label: "com.kevin.hearye.ytdlp-output")
            readerQueue.async { [weak self] in
                var pending = Data()
                while true {
                    // availableData, NOT readData(ofLength:) — the latter blocks until it
                    // has filled the whole buffer, so yt-dlp's small progress lines sat
                    // unread until the process exited and the bar jumped straight to 100%.
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    pending.append(data)
                    guard let text = decodeAvailableUTF8(&pending) else { continue }
                    Task { @MainActor [weak self] in
                        self?.consumeOutput(text)
                    }
                }

                // EOF only means the write ends closed. Reading terminationStatus before
                // Foundation has reaped the child raises an ObjC exception that Swift
                // cannot catch, so wait for the exit first.
                task.waitUntilExit()
                let exitCode = task.terminationStatus
                Task { @MainActor [weak self] in
                    self?.finishDownload(exitCode: exitCode, expected: outputURL)
                }
            }
        } catch {
            isDownloading = false
            Self.activeDownloadCount -= 1
            process = nil
            removeStagingDirectory()
            errorMessage = "Could not start yt-dlp: \(error.localizedDescription)"
            didFail = true
            status = "Download did not start."
        }
    }

    /// Holds the download and looks again every few seconds.
    private func holdForSpace(free: Int64) {
        let needed = DiskSpace.needed(wav: format == .wav)
        isHeldForSpace = true
        didFail = true
        progress = nil
        status = "Waiting for disk space."
        errorMessage = "Only \(DiskSpace.text(free)) is free, and HearYe waits for \(DiskSpace.text(needed)). Free up space and the download will start by itself."
        holdTask?.cancel()
        holdTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.isHeldForSpace else { return }
                guard DiskSpace.shortage(at: self.downloadsDirectory, wav: self.format == .wav) == nil else { continue }
                self.isHeldForSpace = false
                self.startDownload()
                return
            }
        }
    }

    private func releaseHold() {
        holdTask?.cancel()
        holdTask = nil
        isHeldForSpace = false
    }

    func cancelHold() {
        releaseHold()
        didFail = false
        errorMessage = nil
        status = "Download cancelled."
    }

    func cancelDownload() {
        guard isDownloading else { return }
        wasCancelled = true
        process?.terminate()
        status = "Cancelling download…"
    }

    /// Called on quit so a download does not outlive the app as an orphan.
    func terminateForQuit() {
        guard isDownloading else { return }
        wasCancelled = true
        process?.terminate()
    }

    /// Shows the earlier recording, or, if it has been moved, the save folder.
    func showAlreadySaved() {
        guard let alreadySaved else { return }
        if FileManager.default.fileExists(atPath: alreadySaved.file) {
            NSWorkspace.shared.activateFileViewerSelecting([alreadySaved.fileURL])
        } else {
            openDownloads()
        }
    }

    func openDownloads() {
        if let lastOutputURL, FileManager.default.fileExists(atPath: lastOutputURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([lastOutputURL])
        } else {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: downloadsDirectory.path)
        }
    }

    private func consumeOutput(_ text: String) {
        outputBuffer += text
        let chunks = outputBuffer.components(separatedBy: .newlines)
        outputBuffer = chunks.last ?? ""
        for rawLine in chunks.dropLast() {
            consumeOutputLine(rawLine)
        }
    }

    private func consumeOutputLine(_ rawLine: String) {
        let line = rawLine.replacingOccurrences(of: "\u{001B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        let compact = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return }

        downloadLog.debug("\(compact, privacy: .public)")

        // Record the real path yt-dlp writes, rather than trusting the predicted one.
        // The file is built in the staging folder, so the destination of the final
        // move into Downloads is the path that counts.
        if compact.hasPrefix("[MoveFiles]"), let separator = compact.range(of: "\" to \"", options: .backwards) {
            let path = compact[separator.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !path.isEmpty { observedOutputPath = path }
        } else if let range = compact.range(of: "Destination: ") {
            let path = String(compact[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { observedOutputPath = path }
        }
        if compact.contains("has already been downloaded") || compact.contains("Cannot move file") {
            skippedExistingFile = true
        }

        if compact.contains("[ExtractAudio]") || compact.contains("Post-process") {
            isConverting = true
            progress = nil            // the bar reached 100%; conversion has no percentage
        }

        if !isConverting,
           let range = line.range(of: #"(\d+(?:\.\d+)?)%"#, options: .regularExpression),
           let percent = Double(line[range].dropLast()) {
            progress = min(max(percent / 100.0, 0), 1)
        }

        if compact.contains("ERROR:") {
            errorMessage = compact
        }
        status = compact.count > 140 ? String(compact.prefix(140)) + "…" : compact
    }

    private func finishDownload(exitCode: Int32, expected: URL) {
        guard !didFinishCurrentDownload else { return }
        didFinishCurrentDownload = true

        if !outputBuffer.isEmpty {
            consumeOutputLine(outputBuffer)
            outputBuffer = ""
        }
        outputPipe = nil
        process = nil
        isDownloading = false
        isConverting = false
        Self.activeDownloadCount = max(0, Self.activeDownloadCount - 1)
        // By now a finished file has been moved out; anything left is debris.
        removeStagingDirectory()

        if wasCancelled {
            status = "Download cancelled."
            errorMessage = nil
            didFail = false
            progress = nil
            cleanUpPartialFiles(for: expected)
            return
        }

        let written = observedOutputPath.map(URL.init(fileURLWithPath:)) ?? expected
        let exists = FileManager.default.fileExists(atPath: written.path)

        if exitCode == 0 && exists && !skippedExistingFile {
            progress = 1
            lastOutputURL = written
            hasSavedCurrentLink = true
            errorMessage = nil
            didFail = false
            status = "Saved \(written.lastPathComponent) to \(MeetingWatcher.displayPath(downloadsDirectory))."
            if let currentInfo { RecordingDetails.write(currentInfo, for: written) }
            MeetingWatcher.handOff(written)
            MacWhisper.track(written, links: currentLinks)
            downloadLog.notice("Saved \(written.path, privacy: .public)")
        } else if exitCode == 0 && (skippedExistingFile || !exists) {
            // Exit 0 is not proof anything was written.
            progress = nil
            didFail = true
            status = "Nothing was saved."
            errorMessage = skippedExistingFile
                ? "yt-dlp skipped this because a file of that name already exists. Rename the file and try again."
                : "yt-dlp reported success but no audio file was written to \(MeetingWatcher.displayPath(downloadsDirectory))."
            downloadLog.error("Exit 0 but no output at \(written.path, privacy: .public)")
        } else if DiskSpace.ranOut(errorMessage ?? "") {
            // The disk filled partway. Hold only if it's still short now that
            // the partial file is gone; otherwise this recording needs more
            // than the usual allowance, and resuming would fill it again.
            cleanUpPartialFiles(for: expected)
            if let free = DiskSpace.shortage(at: downloadsDirectory, wav: format == .wav) {
                holdForSpace(free: free)
            } else {
                progress = nil
                didFail = true
                status = "Download failed."
                errorMessage = "The disk filled up partway through, so this recording needs more room than usual. Free up more space and try again."
            }
        } else {
            progress = nil
            didFail = true
            status = "Download failed."
            if errorMessage == nil {
                errorMessage = "yt-dlp exited with status \(exitCode). Check the URL and try again."
            }
            cleanUpPartialFiles(for: expected)
        }
    }

    private func removeStagingDirectory() {
        guard let stagingDirectory else { return }
        try? FileManager.default.removeItem(at: stagingDirectory)
        self.stagingDirectory = nil
    }

    /// Remove the fragment/part debris a failed or cancelled run leaves behind
    /// when there was no staging folder and the file was built in Downloads.
    private func cleanUpPartialFiles(for expected: URL) {
        let directory = expected.deletingLastPathComponent()
        let base = expected.deletingPathExtension().lastPathComponent
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for entry in entries where entry.hasPrefix(base) {
            guard entry.hasSuffix(".part") || entry.hasSuffix(".ytdl") || entry.contains(".part-Frag") else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry))
        }
    }

    // MARK: - Filenames

    private func safeBaseName(_ value: String) -> String {
        sanitizedBaseName(value)
    }

    private func uniqueBaseName(_ base: String, extension ext: String, in directory: URL) -> String {
        uniqueRecordingBaseName(base, extension: ext, in: directory)
    }

    private func applyAutomaticFilename(_ probe: ProbeResult) {
        let placeholderTitles = ["YouTube video", "Public media URL", "Direct media URL", "Granicus meeting"]
        let automaticTitle = placeholderTitles.contains(probe.title)
            ? "meeting-audio-\(Self.filenameDate())"
            : MeetingWatcher.recordingInfo(for: probe).baseName
        isApplyingAutomaticFilename = true
        filename = safeBaseName(automaticTitle)
        isApplyingAutomaticFilename = false
    }

    private static func executable(named name: String) -> String? {
        bundledExecutable(named: name)
    }

    private static func filenameDate() -> String {
        filenameDatestamp()
    }
}

// MARK: - Shared filename helpers
// File-scope so the headless channel watcher, which runs off the main actor,
// names its downloads exactly the way the GUI does.

private func sanitizedBaseName(_ value: String) -> String {
    let replacements = ["/", "\\", ":", "?", "%", "*", "|", "\"", "<", ">"]
    var cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
    for replacement in replacements {
        cleaned = cleaned.replacingOccurrences(of: replacement, with: "-")
    }
    cleaned = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    // A leading dot makes the download invisible in Finder; a trailing dot or space
    // is silently mangled by the filesystem.
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    while cleaned.hasSuffix(".") || cleaned.hasSuffix(" ") { cleaned.removeLast() }
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return "meeting-audio-\(filenameDatestamp())" }
    // APFS caps a path component at 255 UTF-8 bytes, and yt-dlp appends suffixes
    // like ".f140.m4a.part" — so clamp bytes, not Characters.
    return clampToBytes(cleaned, limit: 180)
}

private func clampToBytes(_ value: String, limit: Int) -> String {
    var result = value
    while result.utf8.count > limit && !result.isEmpty {
        result.removeLast()
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func uniqueAudioBaseName(_ base: String, extension ext: String, in directory: URL) -> String {
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.appendingPathComponent("\(base).\(ext)").path) else {
        return base
    }
    var index = 2
    while index < 1000 {
        let candidate = "\(base) (\(index))"
        if !manager.fileExists(atPath: directory.appendingPathComponent("\(candidate).\(ext)").path) {
            return candidate
        }
        index += 1
    }
    return "\(base)-\(filenameDatestamp())"
}

/// Like `uniqueAudioBaseName`, and clear of details files too, which can stay
/// behind when their audio is moved.
private func uniqueRecordingBaseName(_ base: String, extension ext: String, in directory: URL) -> String {
    var name = uniqueAudioBaseName(base, extension: ext, in: directory)
    var index = 2
    while index < 1000,
          FileManager.default.fileExists(atPath: directory.appendingPathComponent(name + RecordingDetails.suffix).path)
            || FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(name).\(ext)").path) {
        name = "\(base) (\(index))"
        index += 1
    }
    return name
}

private func filenameDatestamp() -> String {
    let formatter = DateFormatter()
    // A fixed format needs a fixed locale, or a Japanese/Buddhist calendar produces
    // filenames like "meeting-audio-0008-08-11-1030".
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd-HHmm"
    return formatter.string(from: Date())
}

/// A private folder on the same volume as `destination` for yt-dlp to
/// download and convert in. MacWhisper watches ~/Downloads, and building the
/// file there let it grab the source .webm and the .m4a FFmpeg was still
/// writing; from here, yt-dlp's final move is a rename, so the audio arrives
/// whole. The folder sits in the system's temporary items, so even a killed
/// run leaves nothing in Downloads. nil means build the file in place.
private func makeStagingDirectory(for destination: URL) -> URL? {
    try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: destination, create: true)
}

private final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The missed-recording alert's button. macOS starts the app to deliver
    /// the click, so the delegate has to be in place before launch finishes.
    static let missedCategory = UNNotificationCategory(
        identifier: "missed", actions: [UNNotificationAction(identifier: "open", title: "Open in MacWhisper")],
        intentIdentifiers: [])

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories([Self.missedCategory])
        MacWhisper.startChecksIfNeeded()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == "open",
              let file = response.notification.request.content.userInfo["file"] as? String,
              let problem = MacWhisper.openByRequest(file) else { return }
        MeetingWatcher.showIconDialog(title: "Not opened", body: problem)
    }

    /// Without this, alerts are swallowed while the window is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Ask for notification permission once the app has actually finished
    /// launching — asking during view construction registered nothing with
    /// Notification Center. The outcome is written to a small support log so
    /// a silent refusal can be diagnosed without a debugger.
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            let line = "\(Date()): notification permission granted=\(granted) error=\(error?.localizedDescription ?? "none")\n"
            watcherLog.notice("\(line, privacy: .public)")
            let logURL = MeetingWatcher.stateDirectory.appendingPathComponent("notifications.log")
            try? FileManager.default.createDirectory(at: MeetingWatcher.stateDirectory, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: logURL)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard MainActor.assumeIsolated({ DownloaderModel.activeDownloadCount > 0 }) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A download is still running."
        alert.informativeText = "Quitting now will stop it and leave the audio unfinished."
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Keep Downloading")
        alert.alertStyle = .warning
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

// MARK: - Channel watcher

/// The watcher's folders, for code in other files (MeetingWatcher is private).
enum MeetingWatcherPaths {
    static var stateDirectory: URL { MeetingWatcher.stateDirectory }
    static var homeDirectory: URL { MeetingWatcher.homeDirectory }
}

private struct WatchedChannel: Codable, Identifiable, Equatable {
    var id: String { channelId }
    /// The human landing page for this source — what the reporter opens.
    let url: String
    /// Stable identity and `seen` key. YouTube: the UC… id. Playlist:
    /// "playlist:" plus the list id. Other kinds: a synthetic stable string.
    let channelId: String
    let title: String
    /// nil or "youtube" = a YouTube channel; "playlist" = one YouTube
    /// playlist, for a body that shares a channel with others; "podcast" =
    /// an RSS feed with audio enclosures (Granicus); "webpage" = a recordings
    /// page whose links are scraped. Optional so state files from 1.6 still
    /// decode.
    var kind: String? = nil
    /// For "podcast": the feed to poll, when it differs from the landing page.
    var feedURL: String? = nil
    /// Where this body posts agendas, when it isn't the recordings source:
    /// a PrimeGov, Granicus, Legistar or WordPress-meetings site. nil = work
    /// it out from the recordings source, if that platform carries agendas.
    var agendaURL: String? = nil
    /// The boards followed at this source; nil = all of them.
    var boards: [String]? = nil
    /// Every board offered when those were picked, ticked or not, so a board
    /// that turns up later can be told apart.
    var knownBoards: [String]? = nil

    var sourceKind: String { kind ?? "youtube" }

    /// Channels and playlists both yield YouTube video ids, and share the
    /// live-stream checks.
    var isYouTube: Bool { sourceKind == "youtube" || sourceKind == "playlist" }
}

/// What the watcher process is doing right now, for the window to display
/// when it happens to be open. Written by the watcher, read by the GUI.
private struct WatcherProgress: Codable {
    var phase: String        // "checking", "downloading", "converting", "idle"
    var channel: String = ""
    var title: String = ""
    var percent: Double = 0
    var updatedAt: Date = Date()
}

/// One meeting recording discovered at a source, whatever the source type.
private struct WatcherEntry {
    let id: String
    let title: String
    /// Direct or extractor-resolvable media URL; nil for YouTube entries,
    /// where the watch URL is built from the id.
    let mediaURL: String?
}

private struct WatcherState: Codable {
    var enabled = false
    var intervalMinutes = 60
    var channels: [WatchedChannel] = []
    /// channelId -> video ids already handled (downloaded, or present before
    /// watching began — the backlog is never downloaded).
    var seen: [String: [String]] = [:]
    /// videoId -> failed download attempts; three strikes ends the retries.
    var attempts: [String: Int] = [:]
    /// channelId -> when its baseline was recorded, i.e. when watching it
    /// began. Optional because a missing key would fail decoding and reset
    /// the watcher; state files from 2.0 have none.
    var watchingSince: [String: Date]?
    var lastCheck: Date?
    var lastResult: String?
    /// Where audio is saved; nil = ~/Downloads. Shared by the window and the
    /// watcher, which is why it lives in the watcher's state file.
    var outputFolder: String?
    /// An app to open each new file in (e.g. a transcription app); nil = none.
    var openWithApp: String?
    /// Save agendas and full packets as they're posted; nil (older state
    /// files) means on.
    var saveAgendas: Bool?
    /// meeting key -> what has been saved for that meeting's agenda.
    var agendas: [String: AgendaRecord]?
    /// Recordings are waiting for disk space, and the reporter has been told.
    var heldForSpace: Bool?
}

/// One meeting's saved agenda: the documents already in its folder, and
/// whether the meeting-time recheck (late mail, supplemental items) has run.
private struct AgendaRecord: Codable {
    var board: String
    var title: String
    var start: Date?
    var folder: String
    var saved: [String]
    /// File names in the folder, in the order they were saved.
    var files: [String] = []
    var rechecked = false
    /// yyyy-MM-dd of the meeting, for pruning old records.
    var date: String = ""
}

/// The headless half of channel watching. launchd re-runs the app's own
/// binary with `--watch-run` on an interval; this reads the shared state
/// file, polls each channel's RSS feed, downloads anything new through the
/// same yt-dlp pipeline as the GUI, and posts a notification. Everything here
/// stays off the main actor: there is no UI in this process.
private enum MeetingWatcher {
    static let feedHost = "www.youtube.com"

    /// Everything the watcher touches hangs off the real home directory —
    /// modern macOS ignores a $HOME override in both NSHomeDirectory and
    /// FileManager — so tests redirect it explicitly with HEARYE_HOME.
    static var homeDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["HEARYE_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// The Ark edition keeps its historical folder so existing watch lists
    /// carry over; any other edition (the public one) gets its own, so the two
    /// on one Mac never share a watch list or race each other's downloads.
    static var stateFolderName: String {
        let id = Bundle.main.bundleIdentifier ?? "com.kevin.hearye"
        return id == "com.kevin.hearye" ? "HearYe" : id
    }

    static var stateDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Application Support/\(stateFolderName)")
    }

    /// Where finished audio lands: the folder chosen in the window, else
    /// ~/Downloads (which MacWhisper and similar apps can watch).
    static func outputDirectory(for state: WatcherState? = nil) -> URL {
        let chosen = (state ?? loadState()).outputFolder
        if let chosen, !chosen.isEmpty {
            return URL(fileURLWithPath: (chosen as NSString).expandingTildeInPath, isDirectory: true)
        }
        return homeDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// "~/Downloads" style, for status lines.
    static func displayPath(_ url: URL) -> String {
        let home = homeDirectory.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }

    /// Opens a finished file in the app chosen in the window (a transcription
    /// app, say), if any.
    static func handOff(_ file: URL, state: WatcherState? = nil) {
        guard let app = (state ?? loadState()).openWithApp, !app.isEmpty,
              FileManager.default.fileExists(atPath: app) else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-g", "-a", app, file.path]
        try? task.run()
    }

    /// The Ark edition: MacWhisper's watch folder only transcribes while the app
    /// is running, so start it, in the background, when a download begins. No file
    /// is passed, or the watch folder and the handoff would each transcribe it.
    /// Does nothing if MacWhisper is already running or isn't installed.
    static func launchTranscriber() {
        guard !AppIdentity.isPublic, MacWhisper.pretend == nil else { return }
        let bundleID = MacWhisper.bundleID
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-g", "-b", bundleID]
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    /// The setup check's lines for the window. The public edition says nothing
    /// about MacWhisper on a Mac without it.
    static func setupNotes(_ state: WatcherState) -> [MacWhisper.SetupNote] {
        guard MacWhisper.isInstalled || !AppIdentity.isPublic else { return [] }
        let opens = state.openWithApp.flatMap { Bundle(path: $0)?.bundleIdentifier } == MacWhisper.bundleID
        return MacWhisper.setupNotes(saveFolder: outputDirectory(for: state), subfolders: state.saveAgendas ?? true, opensInMacWhisper: opens)
    }

    static var stateURL: URL { stateDirectory.appendingPathComponent("watcher.json") }

    static func loadState() -> WatcherState {
        // The decoder must match the encoder's ISO-8601 dates, or the file this
        // process wrote last cycle fails to decode and the watcher silently
        // resets to a disabled default forever.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? decoder.decode(WatcherState.self, from: data) else {
            return WatcherState()
        }
        return state
    }

    static var progressURL: URL { stateDirectory.appendingPathComponent("watcher-progress.json") }

    static func writeProgress(_ progress: WatcherProgress) {
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(progress) else { return }
        try? data.write(to: progressURL, options: .atomic)
    }

    static func loadProgress() -> WatcherProgress? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: progressURL) else { return nil }
        return try? decoder.decode(WatcherProgress.self, from: data)
    }

    static func saveState(_ state: WatcherState) {
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: Process runner

    /// Run a tool to completion, draining both pipes off-thread — yt-dlp's
    /// output would otherwise fill the pipe buffer and deadlock the child.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
        } catch {
            return (-1, "could not start \(executable): \(error.localizedDescription)")
        }

        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Like `run`, but hands each output line to `onLine` as it arrives, so
    /// a long download can report progress instead of going dark for an hour.
    static func runStreaming(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                             onLine: @escaping (String) -> Void) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        let collected = NSMutableString()
        var partial = ""
        let lock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            collected.append(chunk)
            partial += chunk
            // yt-dlp separates progress updates with \r as well as \n.
            var lines = partial.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
            partial = lines.removeLast()
            lock.unlock()
            lines.filter { !$0.isEmpty }.forEach(onLine)
        }

        do {
            try task.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return (-1, "could not start \(executable): \(error.localizedDescription)")
        }
        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        task.waitUntilExit()
        watchdog.cancel()
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        return (task.terminationStatus, collected as String)
    }

    static func ytDlp(_ arguments: [String], timeout: TimeInterval,
                      onLine: ((String) -> Void)? = nil) -> (status: Int32, output: String)? {
        guard let ytDlpPath = bundledExecutable(named: "yt-dlp") else { return nil }
        var fullArguments = ["--ignore-config", "--no-playlist"]
        if let denoPath = bundledExecutable(named: "deno") {
            fullArguments += ["--js-runtimes", "deno:\(denoPath)"]
        }
        fullArguments += arguments
        if let onLine {
            return runStreaming(ytDlpPath, fullArguments, timeout: timeout, onLine: onLine)
        }
        return run(ytDlpPath, fullArguments, timeout: timeout)
    }

    // MARK: Channel resolution and polling

    /// Turn whatever the user pasted — @handle, channel page, /videos page,
    /// or a playlist link — into a watchable source: for a channel, the
    /// stable UC… id the RSS feed needs, plus a display name.
    static func resolveChannel(_ input: String) -> WatchedChannel? {
        var normalized = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let listID = playlistID(in: normalized) {
            return resolvePlaylist(listID)
        }
        if normalized.hasPrefix("@") {
            normalized = "https://www.youtube.com/\(normalized)"
        }
        guard normalized.hasPrefix("http") else { return nil }
        if normalized.contains("youtube.com/"), !normalized.hasSuffix("/videos") {
            normalized += "/videos"
        }
        guard let result = ytDlp([
            "--flat-playlist", "--playlist-items", "1", "--no-warnings",
            "--socket-timeout", "20",
            "--print", "%(playlist_channel_id)s\t%(playlist_channel)s",
            "--", normalized
        ], timeout: 60), result.status == 0 else { return nil }
        let fields = result.output
            .split(whereSeparator: \.isNewline)
            .first.map { $0.split(separator: "\t", maxSplits: 1).map(String.init) } ?? []
        guard fields.count == 2, fields[0].hasPrefix("UC") else { return nil }
        return WatchedChannel(url: normalized, channelId: fields[0], title: fields[1])
    }

    /// Any watchable source: YouTube channels and playlists through yt-dlp;
    /// Granicus archives through their per-body podcast feed; any RSS feed
    /// with audio enclosures; and, last, a web page whose links point at
    /// recordings.
    /// Why the last resolveSource returned nil, when there is something more
    /// useful to say than "not found".
    static var lastResolveHint: String?

    static func resolveSource(_ input: String) async -> WatchedChannel? {
        lastResolveHint = nil
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("@") || lower.contains("youtube.com/") || lower.contains("youtu.be/") {
            return await Task.detached { resolveChannel(trimmed) }.value
        }
        guard let url = URL(string: trimmed), let host = url.host?.lowercased(),
              url.scheme == "http" || url.scheme == "https" else { return nil }

        // Granicus: ViewPublisher.php?view_id=N has a matching Podcast.php feed.
        if host == "granicus.com" || host.hasSuffix(".granicus.com"),
           let viewID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?.first(where: { $0.name == "view_id" })?.value {
            let feed = "https://\(host)/Podcast.php?view_id=\(viewID)"
            if let entries = await fetchPodcastEntries(feedURL: feed), !entries.isEmpty {
                let title = await feedTitle(feed) ?? "\(host.split(separator: ".").first.map(String.init)?.capitalized ?? "Granicus") meetings"
                return WatchedChannel(url: trimmed, channelId: "podcast:\(host):\(viewID)",
                                      title: title, kind: "podcast", feedURL: feed)
            }
            // Some Granicus pages are an index of other archives (San Diego's
            // view 31 lists one per committee) with an empty feed of their own.
            if let html = await fetchText(trimmed) {
                let views = Set(matches(#"ViewPublisher\.php\?view_id=(\d+)"#, in: html)).subtracting([viewID])
                if views.count >= 2 {
                    lastResolveHint = "That Granicus page is an index of \(views.count) separate archives, one per board or committee. Open it, click the body you cover, and paste that archive's address instead."
                    return nil
                }
            }
            // Recordings elsewhere (Tiburon's are on YouTube), agendas here.
            if let meetings = await granicusAgendas(host: host, view: viewID), !meetings.isEmpty {
                let site = (await feedTitle(feed))?.components(separatedBy: ":").first ?? host
                return WatchedChannel(url: trimmed, channelId: "agendas:\(host):\(viewID)", title: site, kind: "agendas",
                                      agendaURL: "https://\(host)/ViewPublisher.php?view_id=\(viewID)")
            }
        }
        // A city page that frames its Granicus archive.
        if !host.hasSuffix(".granicus.com"), let html = await fetchText(trimmed),
           let frame = matches(#"([a-z0-9-]+\.granicus\.com/ViewPublisher\.php\?view_id=\d+)"#, in: html).first {
            return await resolveSource("https://\(frame)")
        }
        if let platform = await resolvePlatform(url: url, host: host, input: trimmed) {
            return platform
        }
        // A feed pasted directly.
        if let entries = await fetchPodcastEntries(feedURL: trimmed), !entries.isEmpty {
            return WatchedChannel(url: trimmed, channelId: "podcast:\(trimmed)",
                                  title: await feedTitle(trimmed) ?? host, kind: "podcast", feedURL: trimmed)
        }
        // A page that links its recordings.
        if let entries = await fetchWebpageEntries(pageURL: trimmed), !entries.isEmpty {
            return WatchedChannel(url: trimmed, channelId: "webpage:\(trimmed)",
                                  title: await pageTitle(trimmed) ?? host, kind: "webpage")
        }
        return nil
    }

    /// The feed's own <channel><title>.
    static func feedTitle(_ feed: String) async -> String? {
        guard let url = URL(string: feed),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8),
              let r = xml.range(of: #"<title>(?:<!\[CDATA\[)?([^<\]]+)"#, options: .regularExpression) else { return nil }
        let raw = xml[r].replacingOccurrences(of: #"<title>(<!\[CDATA\[)?"#, with: "", options: .regularExpression)
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The page's <title>, trimmed of a trailing " | Site name".
    static func pageTitle(_ page: String) async -> String? {
        guard let url = URL(string: page) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let html = String(data: data, encoding: .utf8),
              let r = html.range(of: #"<title[^>]*>[^<]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let raw = html[r].replacingOccurrences(of: #"<title[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "&amp;", with: "&")
        let first = raw.components(separatedBy: " | ").first ?? raw
        let t = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The list id in a playlist link — /playlist?list=…, or a watch or
    /// share link that carries one. Mixes (RD…) and the personal Watch
    /// Later and Liked lists are not playlists anyone else can see.
    static func playlistID(in input: String) -> String? {
        guard let components = URLComponents(string: input),
              let host = components.host?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com"),
              let list = components.queryItems?.first(where: { $0.name == "list" })?.value,
              list.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              !list.hasPrefix("RD"), !["WL", "LL", "LM"].contains(list) else { return nil }
        return list
    }

    /// Confirm the playlist exists and is public, and name it after itself:
    /// alerts then read "New Civilian Oversight Commission meeting saved".
    static func resolvePlaylist(_ listID: String) -> WatchedChannel? {
        let url = "https://www.youtube.com/playlist?list=\(listID)"
        guard let result = ytDlp([
            "--flat-playlist", "--playlist-items", "1", "--no-warnings",
            "--socket-timeout", "20",
            "--print", "playlist:%(id)s\t%(title)s",
            "--", url
        ], timeout: 60), result.status == 0 else { return nil }
        let fields = result.output
            .split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("\(listID)\t") }
            .map { $0.split(separator: "\t", maxSplits: 1).map(String.init) } ?? []
        guard fields.count == 2 else { return nil }
        let title = fields[1] == "NA" ? "YouTube playlist" : fields[1]
        return WatchedChannel(url: url, channelId: "playlist:\(listID)", title: title, kind: "playlist")
    }

    /// The uploads RSS feed: free, tiny, and none of the bot-detection risk
    /// of scraping the channel page. It lists the newest ~15 uploads.
    static func fetchFeedVideoIDs(channelId: String) async -> [WatcherEntry]? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = feedHost
        components.path = "/feeds/videos.xml"
        components.queryItems = [URLQueryItem(name: "channel_id", value: channelId)]
        guard let url = components.url else { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return FeedParser().parse(data)?.map { WatcherEntry(id: $0.id, title: $0.title, mediaURL: nil) }
    }

    /// A podcast RSS feed with audio enclosures — Granicus publishes one per
    /// meeting body, which sidesteps its collapsible archive page entirely.
    static func fetchPodcastEntries(feedURL: String) async -> [WatcherEntry]? {
        guard let url = URL(string: feedURL),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let items = PodcastParser().parse(data)
        guard let items, !items.isEmpty else { return nil }
        return items.map { WatcherEntry(id: $0.enclosure, title: $0.title, mediaURL: $0.enclosure) }
    }

    /// A recordings webpage (Finalsite and the like): pull every anchor whose
    /// target looks like a meeting recording — direct audio/video files
    /// (including Finalsite's extensionless /fs/resource-manager/view/ links,
    /// which redirect to the file), Zoom cloud recordings, Vimeo — and use
    /// the link's own label as the title.
    static func fetchWebpageEntries(pageURL: String) async -> [WatcherEntry]? {
        guard let baseURL = URL(string: pageURL) else { return nil }
        var request = URLRequest(url: baseURL)
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let fullHTML = String(data: data, encoding: .utf8) else { return nil }

        // Read only the page's main content: site menus repeat on every page
        // and carry stray videos (RUSD's nav links a student-technology
        // video on Vimeo) that are not meetings.
        var html = fullHTML
        if let mainStart = fullHTML.range(of: "<main", options: .caseInsensitive) {
            let tail = fullHTML[mainStart.lowerBound...]
            let mainEnd = tail.range(of: "</main>", options: .caseInsensitive)?.upperBound ?? tail.endIndex
            html = String(tail[..<mainEnd])
        }

        func decodeEntities(_ value: String) -> String {
            value.replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"")
        }

        func isMediaFilename(_ name: String) -> Bool {
            let path = (name.split(separator: "?").first.map(String.init) ?? name).lowercased()
            return [".mp3", ".m4a", ".mp4", ".m4v", ".mov", ".wav", ".m3u8"].contains { path.hasSuffix($0) }
        }

        // Finalsite names the file behind a resource-manager link only in
        // data-file-name; the same links also serve agenda PDFs.
        func isRecordingLink(_ href: String, anchor: String) -> Bool {
            if href.contains("zoom.us/rec/") { return true }
            if href.range(of: #"vimeo\.com/\d+"#, options: .regularExpression) != nil { return true }
            if let nameRange = anchor.range(of: #"data-file-name="[^"]+""#, options: .regularExpression),
               isMediaFilename(String(anchor[nameRange].dropFirst(#"data-file-name=""#.count).dropLast())) {
                return true
            }
            return isMediaFilename(href)
        }

        guard let anchorRegex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }

        var entries: [WatcherEntry] = []
        var seenHrefs = Set<String>()
        let range = NSRange(html.startIndex..., in: html)
        anchorRegex.enumerateMatches(in: html, range: range) { match, _, _ in
            guard let match,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let bodyRange = Range(match.range(at: 2), in: html) else { return }
            let anchor = String(html[Range(match.range(at: 0), in: html)!])
            let rawHref = decodeEntities(String(html[hrefRange]))
            guard isRecordingLink(rawHref, anchor: anchor) else { return }
            // Finalsite links are site-relative; download needs the full URL.
            let href = URL(string: rawHref, relativeTo: baseURL)?.absoluteString ?? rawHref
            guard !seenHrefs.contains(href) else { return }
            seenHrefs.insert(href)

            // The visible label wins over the title attribute: RUSD copies
            // links forward and leaves stale titles behind (its Aug. 18
            // recording carried the June 8 title).
            func clean(_ value: String) -> String {
                decodeEntities(value.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
                    .replacingOccurrences(of: "(opens in new window/tab)", with: "")
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var title = clean(String(html[bodyRange]))
            if title.isEmpty,
               let titleMatch = anchor.range(of: #"title="([^"]+)""#, options: .regularExpression) {
                title = clean(String(anchor[titleMatch]).dropFirst(#"title=""#.count).dropLast(1).description)
            }
            if title.isEmpty { title = "Meeting recording \(filenameDatestamp())" }
            entries.append(WatcherEntry(id: href, title: title, mediaURL: href))
        }
        // Players like Cablecast put each recording's stream URL in page data
        // rather than in a link; name the meeting from the file's path.
        if entries.isEmpty,
           let streamRegex = try? NSRegularExpression(pattern: #"https?://[^"'\s<>]+?\.m3u8"#) {
            let full = NSRange(fullHTML.startIndex..., in: fullHTML)
            for match in streamRegex.matches(in: fullHTML, range: full) {
                guard let r = Range(match.range, in: fullHTML) else { continue }
                let href = String(fullHTML[r])
                // A live channel is not a recording.
                guard !href.contains("/live"), seenHrefs.insert(href).inserted else { continue }
                let parts = href.split(separator: "/").map(String.init)
                let slug = parts.count >= 2 ? parts[parts.count - 2] : href
                let title = slug.replacingOccurrences(of: #"^\d+-"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"-v\d+$"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "-", with: " ")
                entries.append(WatcherEntry(id: href, title: title.isEmpty ? "Meeting recording" : title, mediaURL: href))
            }
        }
        return entries.isEmpty ? nil : entries
    }

    private final class PodcastParser: NSObject, XMLParserDelegate {
        private var items: [(title: String, enclosure: String)] = []
        private var inItem = false
        private var currentElement = ""
        private var currentTitle = ""
        private var currentEnclosure = ""

        func parse(_ data: Data) -> [(title: String, enclosure: String)]? {
            let parser = XMLParser(data: data)
            parser.delegate = self
            guard parser.parse() else { return nil }
            return items
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            currentElement = name
            if name == "item" {
                inItem = true
                currentTitle = ""
                currentEnclosure = ""
            }
            if inItem, name == "enclosure", let url = attributes["url"] {
                currentEnclosure = url
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inItem, currentElement == "title" else { return }
            currentTitle += string
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            currentElement = ""
            if name == "item" {
                inItem = false
                let title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !currentEnclosure.isEmpty {
                    items.append((title.isEmpty ? "Meeting recording" : title, currentEnclosure))
                }
            }
        }
    }

    /// When the RSS feed is down — YouTube intermittently serves it errors —
    /// list the channel's newest uploads through yt-dlp instead. Heavier, so
    /// it is only the fallback, but it keeps the watcher alive through feed
    /// outages and would survive the feed being retired outright.
    static func fetchLatestViaYtDlp(url: String) -> [WatcherEntry]? {
        guard let result = ytDlp([
            "--flat-playlist", "--playlist-items", "1-15", "--no-warnings",
            "--socket-timeout", "20",
            "--print", "%(id)s\t%(title)s",
            "--", url
        ], timeout: 180), result.status == 0 else { return nil }
        let entries = result.output.split(whereSeparator: \.isNewline).compactMap { line -> WatcherEntry? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            return WatcherEntry(id: parts[0], title: parts[1], mediaURL: nil)
        }
        return entries.isEmpty ? nil : entries
    }

    /// Every video in a playlist. A playlist runs in its owner's order, and
    /// one that files new meetings at the bottom would hide them from any
    /// newest-N listing, so the whole list is read each time — one request
    /// per hundred videos. Private and deleted placeholders are left out,
    /// so a video that is later made public still counts as new. An empty
    /// list is a real answer: a fresh playlist's first meeting must not
    /// vanish into the baseline.
    static func fetchPlaylistEntries(url: String) -> [WatcherEntry]? {
        guard let result = ytDlp([
            "--flat-playlist", "--no-warnings",
            "--socket-timeout", "20",
            "--print", "%(id)s\t%(title)s",
            "--", url
        ], timeout: 600), result.status == 0 else { return nil }
        let placeholders: Set<String> = ["[Private video]", "[Deleted video]"]
        return result.output.split(whereSeparator: \.isNewline).compactMap { line -> WatcherEntry? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !placeholders.contains(parts[1]) else { return nil }
            return WatcherEntry(id: parts[0], title: parts[1], mediaURL: nil)
        }
    }

    private final class FeedParser: NSObject, XMLParserDelegate {
        private var entries: [(id: String, title: String)] = []
        private var inEntry = false
        private var currentElement = ""
        private var currentID = ""
        private var currentTitle = ""

        func parse(_ data: Data) -> [(id: String, title: String)]? {
            let parser = XMLParser(data: data)
            parser.delegate = self
            guard parser.parse() else { return nil }
            return entries
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            currentElement = name
            if name == "entry" {
                inEntry = true
                currentID = ""
                currentTitle = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inEntry else { return }
            if currentElement == "yt:videoId" { currentID += string }
            if currentElement == "title" { currentTitle += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            currentElement = ""
            if name == "entry" {
                inEntry = false
                let id = currentID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty {
                    entries.append((id, currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
        }
    }

    // MARK: Downloading

    /// A meeting shows up in the feed the moment the stream is scheduled.
    /// Only a finished recording is worth fetching; anything still upcoming,
    /// live, or freshly ended stays unseen and is retried next cycle. The
    /// publish time comes from the same lookup, for the playlist backlog
    /// check; nil when YouTube does not say.
    static func videoStatus(videoId: String) -> (liveStatus: String, published: Date?, aired: Date?)? {
        guard let result = ytDlp([
            "--no-warnings", "--skip-download", "--socket-timeout", "20",
            "--print", "%(live_status)s\t%(timestamp)s\t%(release_timestamp)s",
            "--", "https://www.youtube.com/watch?v=\(videoId)"
        ], timeout: 90), result.status == 0,
              let line = result.output.split(whereSeparator: \.isNewline).first else { return nil }
        let fields = line.split(separator: "\t").map(String.init)
        let published = fields.count > 1 ? Double(fields[1]).map(Date.init(timeIntervalSince1970:)) : nil
        // When a live stream began: the meeting's own day, unlike the day an
        // edited recording was posted.
        let aired = fields.count > 2 ? Double(fields[2]).map(Date.init(timeIntervalSince1970:)) : nil
        return (fields[0], published, aired)
    }

    enum DownloadOutcome {
        case saved, failed
        /// Too little room (free bytes). Not an attempt: it's tried again next
        /// check.
        case noRoom(Int64)
    }

    /// `folder`: the meeting's agenda folder, when it is still there; else
    /// the save folder.
    static func downloadAudio(mediaURL: String, info: RecordingInfo, channelTitle: String, into folder: URL? = nil) -> DownloadOutcome {
        guard let ffmpegPath = bundledExecutable(named: "ffmpeg") else { return .failed }
        let downloads = folder ?? outputDirectory()
        if let free = DiskSpace.shortage(at: downloads) { return .noRoom(free) }
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let base = uniqueRecordingBaseName(sanitizedBaseName(info.baseName), extension: "m4a", in: downloads)
        let outputURL = downloads.appendingPathComponent("\(base).m4a")
        launchTranscriber()

        var targetURL = resolvePlayable(mediaURL)
        var extraArguments: [String] = []
        if let adjusted = vimeoAdjustment(for: targetURL) {
            targetURL = adjusted.url
            extraArguments = adjusted.extraArguments
        }

        // Report which meeting is being fetched and how far along it is; the
        // window shows this when it happens to be open.
        var progress = WatcherProgress(phase: "downloading", channel: channelTitle, title: info.title)
        writeProgress(progress)
        let percentRegex = try? NSRegularExpression(pattern: #"\[download\]\s+([\d.]+)%"#)
        var lastWritten = -1.0
        let onLine: (String) -> Void = { line in
            if let percentRegex,
               let match = percentRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let range = Range(match.range(at: 1), in: line),
               let percent = Double(line[range]) {
                if percent - lastWritten >= 1 || percent >= 100 {
                    lastWritten = percent
                    progress.phase = "downloading"
                    progress.percent = percent
                    progress.updatedAt = Date()
                    writeProgress(progress)
                }
            } else if line.hasPrefix("[ExtractAudio]") {
                progress.phase = "converting"
                progress.percent = 100
                progress.updatedAt = Date()
                writeProgress(progress)
            }
        }

        // Mirrors the GUI's download pipeline: m4a, built in a staging folder
        // and moved into Downloads finished, embedded-player client, bundled
        // JS runtime. The youtube: extractor argument is scoped, so Zoom,
        // Vimeo, Granicus, and direct files pass through yt-dlp's ordinary
        // handling.
        let staging = makeStagingDirectory(for: downloads)
        defer {
            if let staging { try? FileManager.default.removeItem(at: staging) }
        }
        var pathArguments = ["--paths", "home:\(downloads.path)"]
        if let staging {
            pathArguments += ["--paths", "temp:\(staging.path)"]
        }
        let result = ytDlp([
            "--newline", "--no-overwrites",
            "--extract-audio", "--audio-format", "m4a", "--audio-quality", "0",
            "--socket-timeout", "30", "--retries", "10", "--fragment-retries", "10",
            "--extractor-args", "youtube:player_client=web_embedded,default",
            "--ffmpeg-location", ffmpegPath,
        ] + pathArguments + [
            "--output", "\(base).%(ext)s",
        ] + extraArguments + ["--", targetURL], timeout: 3 * 3600, onLine: onLine)

        guard let result, result.status == 0,
              FileManager.default.fileExists(atPath: outputURL.path) else {
            watcherLog.error("Watcher download failed for \(mediaURL, privacy: .public): \(result?.output.suffix(300) ?? "yt-dlp missing", privacy: .public)")
            // The disk filled partway: wait for room, like any other hold. If
            // there's room again once the partial file is gone, it counts as a
            // try, or every check would fill the disk again.
            if let result, DiskSpace.ranOut(result.output) {
                if let staging { try? FileManager.default.removeItem(at: staging) }
                if let free = DiskSpace.shortage(at: downloads) { return .noRoom(free) }
            }
            return .failed
        }
        watcherLog.notice("Watcher saved \(outputURL.lastPathComponent, privacy: .public) for \(channelTitle, privacy: .public)")
        RecordingDetails.write(info, for: outputURL)
        handOff(outputURL)
        MacWhisper.track(outputURL, links: [mediaURL, targetURL])
        return .saved
    }

    // MARK: Alerts

    /// A native notification with the app's icon. Info.plist declares
    /// NSUserNotificationAlertStyle "alert", so once the reporter grants
    /// permission these default to the persistent style — on screen until
    /// dismissed, not a banner that slides away while nobody is at the desk.
    /// `missedFile` adds an Open in MacWhisper button for that recording.
    static func alert(title: String, body: String, missedFile: String? = nil) async {
        // Test runs (HEARYE_HOME sandboxes) print alerts instead of posting them.
        if ProcessInfo.processInfo.environment["HEARYE_PRINT_ALERTS"] != nil {
            print("ALERT: \(title) — \(body)\(missedFile.map { " [Open in MacWhisper: \($0)]" } ?? "")")
            fflush(stdout)
            return
        }
        // Notification Center only accepts posts from an instance of the app
        // that LaunchServices launched — not from this launchd-run watcher
        // process. So hand the alert to a fresh, launched instance, which
        // posts it natively (HearYe icon, persistent alert style) and exits.
        if let bundleID = Bundle.main.bundleIdentifier {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-n", "-b", bundleID, "--args", "--alert", title, body] + (missedFile.map { ["--missed", $0] } ?? [])
            if (try? open.run()) != nil {
                open.waitUntilExit()
                if open.terminationStatus == 0 { return }
            }
        }
        // No launchable bundle — show the dialog from here instead.
        showIconDialog(title: title, body: body, missedFile: missedFile)
    }

    /// A dialog carrying the app's own icon that stays until dismissed. Used
    /// wherever Notification Center is unavailable. Not waited on: the
    /// osascript process lives exactly as long as the dialog does.
    static func showIconDialog(title: String, body: String, missedFile: String? = nil) {
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        // OK stays the default, so Return never opens a file by accident.
        let buttons = missedFile == nil ? "{\"OK\"}" : "{\"Open in MacWhisper\", \"OK\"}"
        var script = "display dialog \"\(escaped(body))\" with title \"\(escaped(title))\" buttons \(buttons) default button \"OK\""
        if let icon = Bundle.main.url(forResource: "HearYe", withExtension: "icns") {
            script += " with icon POSIX file \"\(escaped(icon.path))\""
        }
        if let missedFile, let executable = Bundle.main.executablePath {
            script = "if button returned of (\(script)) is \"Open in MacWhisper\" then do shell script "
                + "quoted form of \"\(escaped(executable))\" & \" --open-in-macwhisper \" & quoted form of \"\(escaped(missedFile))\""
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        try? task.run()
    }

    // MARK: One polling cycle

    /// `force` is the Check Now button: run for the ticked channels even
    /// while scheduled watching is switched off.
    static func runOnce(force: Bool = false) async {
        // Picks up any transcript check a restart cut short.
        MacWhisper.startChecksIfNeeded()
        var state = loadState()
        guard state.enabled || force, !state.channels.isEmpty else {
            watcherLog.notice("Watcher ran with nothing to do (disabled or no channels).")
            return
        }

        writeProgress(WatcherProgress(phase: "checking"))
        defer { writeProgress(WatcherProgress(phase: "idle")) }

        var summary: [String] = []
        var held: [String] = []
        var roomLeft: Int64 = 0
        for channel in state.channels {
            var fetched: [WatcherEntry]?
            switch channel.sourceKind {
            case "podcast":
                fetched = await fetchPodcastEntries(feedURL: channel.feedURL ?? channel.url)
            case "webpage":
                fetched = await fetchWebpageEntries(pageURL: channel.url)
            case "swagit", "primegov", "civicclerk", "legistar", "boarddocs", "proudcity":
                fetched = await fetchPlatformEntries(channel)
            case "playlist":
                fetched = fetchPlaylistEntries(url: channel.url)
            case "agendas":
                continue
            default:
                fetched = await fetchFeedVideoIDs(channelId: channel.channelId)
                if fetched == nil {
                    fetched = fetchLatestViaYtDlp(url: channel.url)
                }
            }
            guard let entries = fetched else {
                summary.append("\(channel.title): feed unavailable")
                continue
            }

            // First sight of a channel records the backlog without fetching
            // it — watching starts at "now", not at 15 old meetings.
            guard var seenIDs = state.seen[channel.channelId] else {
                state.seen[channel.channelId] = entries.map(\.id)
                var since = state.watchingSince ?? [:]
                since[channel.channelId] = Date()
                state.watchingSince = since
                summary.append("\(channel.title): baseline of \(entries.count) recorded")
                continue
            }

            // A board that isn't followed is passed over for good, so
            // following it later starts from then, not from its backlog.
            if !channel.isYouTube {
                if let index = state.channels.firstIndex(where: { $0.channelId == channel.channelId }) {
                    let fresh = newBoards(&state.channels[index], titles: entries.map(\.title))
                    if !fresh.isEmpty {
                        await alert(title: "New board at \(channel.title)",
                                    body: "\(fresh.joined(separator: ", ")) isn't being followed. Click Boards… beside \(channel.title) in HearYe to add it.")
                    }
                }
                let known = Set(seenIDs)
                seenIDs += entries.filter { !known.contains($0.id) && !follows(channel, title: $0.title) }.map(\.id)
            }
            let seenSet = Set(seenIDs)
            let fresh = entries.filter { !seenSet.contains($0.id) }.reversed()  // oldest first
            var savedCount = 0
            var backlogCount = 0
            var heldCount = 0
            for entry in fresh {
                var canDownload = true
                var aired: Date?
                if channel.isYouTube {
                    // A YouTube meeting shows up the moment the stream is
                    // scheduled; only a finished recording is worth fetching.
                    let status = videoStatus(videoId: entry.id)
                    aired = status?.aired
                    switch status?.liveStatus {
                    case "is_upcoming", "is_live", "post_live":
                        continue  // next cycle gets it
                    case nil:
                        canDownload = false
                    default:
                        break
                    }
                    // A playlist can be handed old meetings at any time — a
                    // clerk filing last year's recordings would otherwise
                    // queue every one. Anything published more than a week
                    // before watching began is backlog, left alone like the
                    // baseline. The week covers a recording posted just before
                    // watching began that reached the playlist just after.
                    if channel.sourceKind == "playlist",
                       let published = status?.published,
                       let since = state.watchingSince?[channel.channelId],
                       published < since.addingTimeInterval(-7 * 24 * 3600) {
                        seenIDs.append(entry.id)
                        backlogCount += 1
                        continue
                    }
                }
                let mediaURL = entry.mediaURL ?? "https://www.youtube.com/watch?v=\(entry.id)"
                // Beside the meeting's agenda documents, if that folder is
                // still in the save folder; otherwise in the save folder itself.
                let meetingFolder = agendaFolder(for: entry.title, channel: channel, state: state)
                let outcome = canDownload
                    ? downloadAudio(mediaURL: mediaURL,
                                    info: recordingInfo(title: entry.title, source: mediaURL, channel: channel, aired: aired,
                                                        folder: meetingFolder, state: state),
                                    channelTitle: channel.title, into: meetingFolder) : .failed
                if case .noRoom(let free) = outcome {
                    // Left unseen and uncounted, so the next check retries it.
                    held.append(entry.title)
                    heldCount += 1
                    roomLeft = free
                    continue
                }
                if case .saved = outcome {
                    seenIDs.append(entry.id)
                    state.attempts.removeValue(forKey: entry.id)
                    savedCount += 1
                    await alert(
                        title: "New \(channel.title) meeting saved",
                        body: "\(entry.title) — audio is in \(displayPath(meetingFolder ?? outputDirectory()))."
                    )
                    continue
                }
                state.attempts[entry.id, default: 0] += 1
                if state.attempts[entry.id, default: 0] >= 3 {
                    seenIDs.append(entry.id)  // stop retrying
                    state.attempts.removeValue(forKey: entry.id)
                    await alert(
                        title: "Couldn't fetch a \(channel.title) meeting",
                        body: "\(entry.title) failed three times. Fetch it by hand from the meetings page."
                    )
                }
            }

            // Never forget anything the source still lists — a playlist is
            // read whole, so a flat cap would drop part of it and re-examine
            // those videos every cycle — plus the 200 most recent that have
            // left the listing, in case one returns to it.
            let listed = Set(entries.map(\.id))
            state.seen[channel.channelId] = Array(seenIDs.filter { !listed.contains($0) }.suffix(200))
                + seenIDs.filter { listed.contains($0) }
            var line = "\(channel.title): \(savedCount) saved, \(fresh.count - savedCount - backlogCount) pending"
            if backlogCount > 0 {
                line += ", \(backlogCount) older skipped"
            }
            if heldCount > 0 { line += " (\(heldCount) waiting for disk space)" }
            summary.append(line)
        }

        // Once per shortage, however many checks it lasts.
        if held.isEmpty {
            state.heldForSpace = nil
        } else if state.heldForSpace != true {
            state.heldForSpace = true
            await alert(title: "Not enough disk space",
                        body: "HearYe is holding \(held.count == 1 ? "a recording" : "\(held.count) recordings"): \(held.joined(separator: ", ")). Only \(DiskSpace.text(roomLeft)) is free, and it waits for \(DiskSpace.text(DiskSpace.needed())). Free up space and HearYe will download \(held.count == 1 ? "it" : "them") at the next check, or click Check now.")
        }

        if state.saveAgendas ?? true {
            summary += await runAgendas(&state)
        }

        state.lastCheck = Date()
        state.lastResult = summary.joined(separator: "; ")
        saveState(state)
        watcherLog.notice("Watcher cycle: \(state.lastResult ?? "", privacy: .public)")
    }
}

/// Installs and removes the launchd job that re-runs this app headlessly.
/// A LaunchAgent survives app quit, logout, and reboot — that is what makes
/// this a watcher rather than a timer that dies with the window.
private enum WatcherAgent {
    /// Per edition: the Ark edition's is the historical com.kevin.hearye.watcher.
    static var label: String { "\(Bundle.main.bundleIdentifier ?? "com.kevin.hearye").watcher" }

    static var plistURL: URL {
        MeetingWatcher.homeDirectory.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func install(intervalMinutes: Int) throws {
        guard let executable = Bundle.main.executablePath else {
            throw NSError(domain: "HearYe", code: 1, userInfo: [NSLocalizedDescriptionKey: "The app bundle has no executable path."])
        }
        let logPath = MeetingWatcher.homeDirectory
            .appendingPathComponent("Library/Logs/\(AppIdentity.name)-watcher.log").path
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "--watch-run"],
            "StartInterval": max(5, intervalMinutes) * 60,
            // Fixed morning sweep, local time, on top of whatever interval the
            // reporter picked: overnight postings are on disk before the
            // workday starts. Not surfaced in the UI by design.
            "StartCalendarInterval": [
                ["Hour": 9, "Minute": 0],
                ["Hour": 9, "Minute": 30],
                ["Hour": 10, "Minute": 0]
            ],
            "RunAtLoad": true,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath
        ]
        try FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)

        // Re-bootstrap so an interval or app-path change takes effect now.
        _ = MeetingWatcher.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], timeout: 20)
        let result = MeetingWatcher.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistURL.path], timeout: 20)
        guard result.status == 0 else {
            throw NSError(domain: "HearYe", code: 2, userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap failed: \(result.output)"])
        }
    }

    /// True when the installed job no longer matches this app: a different
    /// executable path (the app was moved or upgraded), a missing morning
    /// sweep, or a different interval. An upgrade that left the old path in
    /// place made launchd fail every scheduled run with EX_CONFIG.
    static func isStale(intervalMinutes: Int) -> Bool {
        guard let executable = Bundle.main.executablePath,
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String],
              arguments.first == executable,
              plist["StartCalendarInterval"] != nil,
              (plist["StartInterval"] as? Int) == max(5, intervalMinutes) * 60 else {
            return true
        }
        return false
    }

    static func uninstall() {
        _ = MeetingWatcher.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], timeout: 20)
        try? FileManager.default.removeItem(at: plistURL)
    }

    static func isLoaded() -> Bool {
        MeetingWatcher.run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"], timeout: 20).status == 0
    }
}

@MainActor
private final class WatcherModel: ObservableObject {
    /// The edition's ready-made sources — identities pre-resolved, so
    /// ticking one needs no network lookup. None is watched until ticked.
    static let presetChannels: [WatchedChannel] = {
        // Each edition ships its own ready-made list in Sources.json (the
        // Ark's home-beat bodies; none for the public edition).
        guard let url = Bundle.main.url(forResource: "Sources", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([WatchedChannel].self, from: data) else { return [] }
        return list
    }()

    @Published private(set) var state: WatcherState
    @Published var newChannelText = ""
    @Published var boardChoice: BoardChoice?

    init() {
        var loaded = MeetingWatcher.loadState()
        // Snap an interval from an older build onto the current choices.
        if ![60, 360, 720, 1440].contains(loaded.intervalMinutes) {
            loaded.intervalMinutes = 60
        }
        state = loaded
        // Self-heal the scheduled job: after an upgrade or a move, the job
        // launchd holds can point at an executable that no longer exists.
        // Only rewrite when something actually differs — re-bootstrapping
        // would kill a download the scheduler has in progress.
        if loaded.enabled, WatcherAgent.isStale(intervalMinutes: loaded.intervalMinutes) {
            do {
                try WatcherAgent.install(intervalMinutes: loaded.intervalMinutes)
                watcherLog.notice("Refreshed the stale watcher agent on launch.")
            } catch {
                watcherLog.error("Could not refresh the watcher agent: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Poll the watcher's progress file while the window is open. A stale
        // file (the watcher died mid-download) is treated as idle.
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let latest = MeetingWatcher.loadProgress()
                let live = latest.flatMap { p -> WatcherProgress? in
                    p.phase == "idle" || Date().timeIntervalSince(p.updatedAt) > 600 ? nil : p
                }
                if live?.phase != self.progress?.phase || live?.percent != self.progress?.percent
                    || live?.title != self.progress?.title {
                    self.progress = live
                }
                self.refreshTranscripts()
                if Date().timeIntervalSince(self.setupCheckedAt) > 10 { self.refreshSetup() }
            }
        }
    }
    @Published private(set) var isResolving = false
    @Published private(set) var isChecking = false
    /// Live view of what the watcher process is doing, whether it was started
    /// by Check now or by the schedule; nil when nothing is happening.
    @Published private(set) var progress: WatcherProgress?
    /// Whether MacWhisper is set up to pick up what HearYe saves.
    @Published private(set) var setupNotes: [MacWhisper.SetupNote] = []
    private var setupCheckedAt = Date.distantPast
    /// Recent recordings whose transcripts are being looked for.
    @Published private(set) var transcripts: [SavedRecording] = []
    private var transcriptsStamp: Date?
    @Published private(set) var noticeText: String?
    @Published private(set) var noticeIsError = false

    /// Reads MacWhisper's settings again, so a fix there shows here in seconds.
    private func refreshSetup() {
        setupCheckedAt = Date()
        let notes = MeetingWatcher.setupNotes(state)
        if notes != setupNotes { setupNotes = notes }
    }

    private func refreshTranscripts() {
        let stamp = RecordingStore.stamp
        guard stamp != transcriptsStamp else { return }
        transcriptsStamp = stamp
        let recent = RecordingStore.all().filter {
            $0.transcript != .untracked && $0.transcript != .unknown && Date().timeIntervalSince($0.savedAt) < 3 * 86_400
        }
        transcripts = Array(recent.prefix(5))
    }

    func openInMacWhisper(_ recording: SavedRecording) {
        if let problem = MacWhisper.openByRequest(recording.file) { notice(problem, isError: false) }
    }

    var enabledBinding: Binding<Bool> {
        Binding(get: { self.state.enabled }, set: { self.setEnabled($0) })
    }

    var agendasBinding: Binding<Bool> {
        Binding(get: { self.state.saveAgendas ?? true },
                set: { self.state.saveAgendas = $0; self.persist() })
    }

    var intervalBinding: Binding<Int> {
        Binding(get: { self.state.intervalMinutes }, set: { self.setInterval($0) })
    }

    /// Channels typed in by the reporter, as opposed to the built-in selectors.
    var customChannels: [WatchedChannel] {
        state.channels.filter { channel in
            !Self.presetChannels.contains { $0.channelId == channel.channelId }
        }
    }

    func presetBinding(_ preset: WatchedChannel) -> Binding<Bool> {
        Binding(
            get: { self.state.channels.contains { $0.channelId == preset.channelId } },
            set: { watched in
                if watched {
                    guard !self.state.channels.contains(where: { $0.channelId == preset.channelId }) else { return }
                    self.state.channels.append(preset)
                    self.persist()
                    self.notice("Watching \(preset.title). Existing videos stay put; only meetings posted from now on are fetched.", isError: false)
                } else {
                    self.removeChannel(preset)
                }
            }
        )
    }

    func addChannel() {
        let input = newChannelText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !isResolving else { return }
        isResolving = true
        noticeText = nil
        Task {
            let resolved = await MeetingWatcher.resolveSource(input)
            guard let resolved else {
                self.isResolving = false
                if let hint = MeetingWatcher.lastResolveHint {
                    self.notice(hint, isError: true)
                    return
                }
                self.notice("HearYe couldn't find meetings there. It can watch a YouTube channel or playlist, a Granicus archive or podcast feed, any podcast-style RSS feed, or a web page that links recordings (audio, video, Zoom or Vimeo links). See Help ▸ HearYe Guide for examples.", isError: true)
                return
            }
            guard !self.state.channels.contains(where: { $0.channelId == resolved.channelId }) else {
                self.isResolving = false
                self.notice("\(resolved.title) is already being watched.", isError: false)
                return
            }
            let boards = await MeetingWatcher.detectBoards(resolved)
            self.isResolving = false
            self.newChannelText = ""
            if boards.count > 1 {
                self.boardChoice = BoardChoice(channel: resolved, boards: boards, picked: Set(boards), isNew: true)
                return
            }
            self.startWatching(resolved)
        }
    }

    private func startWatching(_ channel: WatchedChannel) {
        state.channels.append(channel)
        persist()
        notice(channel.sourceKind == "agendas"
               ? "Watching \(channel.title). This archive has agendas but no recordings; add the body's YouTube channel for audio."
               : "Watching \(channel.title). Existing videos stay put; only meetings posted from now on are fetched.", isError: false)
    }

    /// Opens the board list for a source already being watched.
    func chooseBoards(_ channel: WatchedChannel) {
        guard !isResolving else { return }
        isResolving = true
        Task {
            var boards = await MeetingWatcher.detectBoards(channel)
            boards += (channel.boards ?? []).filter { !boards.contains($0) }
            self.isResolving = false
            guard boards.count > 1 else {
                self.notice("HearYe found only one board at \(channel.title).", isError: false)
                return
            }
            self.boardChoice = BoardChoice(channel: channel, boards: boards, picked: Set(channel.boards ?? boards), isNew: false)
        }
    }

    func applyBoards(_ choice: BoardChoice) {
        var channel = choice.channel
        // Every box ticked means all, including boards that appear later.
        channel.boards = choice.picked.count == choice.boards.count ? nil : choice.boards.filter(choice.picked.contains)
        channel.knownBoards = choice.boards
        boardChoice = nil
        if choice.isNew {
            startWatching(channel)
        } else if let index = state.channels.firstIndex(where: { $0.channelId == channel.channelId }) {
            state.channels[index] = channel
            persist()
        }
    }

    func canChooseBoards(_ channel: WatchedChannel) -> Bool {
        !channel.isYouTube || MeetingWatcher.agendaSource(for: channel) != nil
    }

    /// Check the ticked channels right now, watching on or off. The work runs
    /// in a separate launched instance — the same headless mode the scheduler
    /// uses — so a long download survives closing this window, and alerts are
    /// attributed to the app. The window polls the state file for the result.
    func checkNow() {
        guard !isChecking, !state.channels.isEmpty,
              let bundleID = Bundle.main.bundleIdentifier else {
            if state.channels.isEmpty { notice("Tick a channel first.", isError: true) }
            return
        }
        persist()
        let startedAt = Date()
        isChecking = true
        notice("Checking now…", isError: false)

        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-n", "-b", bundleID, "--args", "--watch-run", "--force"]
        do {
            try open.run()
        } catch {
            isChecking = false
            notice("Could not start the check: \(error.localizedDescription)", isError: true)
            return
        }

        Task { [weak self] in
            // A six-hour meeting can take a while to fetch; give up polling
            // after three hours and let the next launch pick up the result.
            let deadline = Date().addingTimeInterval(3 * 3600)
            while Date() < deadline {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                let latest = MeetingWatcher.loadState()
                if let lastCheck = latest.lastCheck, lastCheck > startedAt {
                    self.state = latest
                    self.isChecking = false
                    self.notice(latest.lastResult ?? "Check finished.", isError: false)
                    return
                }
            }
            self?.isChecking = false
        }
    }

    func removeChannel(_ channel: WatchedChannel) {
        state.channels.removeAll { $0.channelId == channel.channelId }
        state.seen.removeValue(forKey: channel.channelId)
        persist()
        if state.channels.isEmpty && state.enabled {
            setEnabled(false)
        }
    }

    private func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !state.channels.isEmpty else {
                notice("Add a channel first.", isError: true)
                return
            }
            state.enabled = true
            persist()
            // Ask now, in the GUI, so the background watcher can deliver
            // native alerts later; the Info.plist alert style makes them
            // stick until dismissed by default.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            do {
                try WatcherAgent.install(intervalMinutes: state.intervalMinutes)
                notice("Watching runs in the background even after you quit HearYe.", isError: false)
            } catch {
                state.enabled = false
                persist()
                notice("Could not start the watcher: \(error.localizedDescription)", isError: true)
            }
        } else {
            state.enabled = false
            persist()
            WatcherAgent.uninstall()
            notice("Watching stopped.", isError: false)
        }
    }

    private func setInterval(_ minutes: Int) {
        state.intervalMinutes = minutes
        persist()
        if state.enabled {
            try? WatcherAgent.install(intervalMinutes: minutes)
        }
    }

    /// The daemon appends to `seen` between GUI launches; merge before
    /// writing so a settings change can't erase what it already fetched.
    private func persist() {
        var merged = MeetingWatcher.loadState()
        merged.enabled = state.enabled
        merged.intervalMinutes = state.intervalMinutes
        merged.channels = state.channels
        merged.outputFolder = state.outputFolder
        merged.openWithApp = state.openWithApp
        merged.saveAgendas = state.saveAgendas
        merged.seen = merged.seen.filter { key, _ in state.channels.contains { $0.channelId == key } }
        merged.watchingSince = merged.watchingSince?.filter { key, _ in state.channels.contains { $0.channelId == key } }
        MeetingWatcher.saveState(merged)
        state = merged
        refreshSetup()
    }

    private func notice(_ text: String, isError: Bool) {
        noticeText = text
        noticeIsError = isError
    }

    // MARK: Output settings (shared with the watcher through the state file)

    var outputDirectory: URL { MeetingWatcher.outputDirectory(for: state) }

    var openWithAppName: String? {
        guard let path = state.openWithApp, !path.isEmpty else { return nil }
        return FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = outputDirectory
        panel.prompt = "Save Here"
        panel.message = "Choose where HearYe saves meeting audio."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let downloads = MeetingWatcher.homeDirectory.appendingPathComponent("Downloads").standardizedFileURL
        state.outputFolder = url.standardizedFileURL == downloads ? nil : url.path
        persist()
    }

    func chooseOpenWithApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Choose"
        panel.message = "Choose an app to open each new recording in — a transcription app, for example."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.openWithApp = url.path
        persist()
    }

    func clearOpenWithApp() {
        state.openWithApp = nil
        persist()
    }
}

private struct WatcherSectionView: View {
    @ObservedObject var model: WatcherModel

    static func icon(for kind: String) -> String {
        switch kind {
        case "playlist": return "list.and.film"
        case "podcast": return "dot.radiowaves.up.forward"
        case "webpage": return "doc.richtext"
        case "swagit", "primegov", "civicclerk", "legistar", "boarddocs", "proudcity", "agendas": return "building.columns"
        default: return "dot.radiowaves.left.and.right"
        }
    }

    static func kindLabel(for kind: String) -> String {
        switch kind {
        case "playlist": return "Playlist"
        case "podcast": return "Feed"
        case "webpage": return "Recordings page"
        case "swagit": return "Swagit archive"
        case "primegov": return "PrimeGov portal"
        case "civicclerk": return "CivicClerk portal"
        case "boarddocs": return "BoardDocs"
        case "proudcity": return "ProudCity site"
        case "agendas": return "Agendas only"
        case "legistar": return "Legistar calendar"
        default: return "Channel"
        }
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Watch my selected channels for new meetings", isOn: model.enabledBinding)
                    .font(.headline)
                Text(WatcherModel.presetChannels.isEmpty
                     ? "Add the meeting sources for your beat below; nothing is watched until this is turned on."
                     : "Tick the channels for your beat, or add another below; nothing is watched until this is turned on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                    GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(WatcherModel.presetChannels) { preset in
                        HStack(alignment: .center, spacing: 8) {
                            Toggle("", isOn: model.presetBinding(preset))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .accessibilityLabel("Watch \(preset.title)")
                            // The name opens the body's own meetings page, so a
                            // reporter can eyeball what has been posted.
                            if let landing = URL(string: preset.url) {
                                Link(preset.title, destination: landing)
                                    .font(.subheadline)
                            } else {
                                Text(preset.title).font(.subheadline)
                            }
                            Spacer(minLength: 0)
                            if let watched = model.state.channels.first(where: { $0.channelId == preset.channelId }), model.canChooseBoards(watched) {
                                Button(watched.boards.map { "\($0.count) board\($0.count == 1 ? "" : "s")…" } ?? "Boards…") { model.chooseBoards(watched) }
                                    .controlSize(.small)
                                    .disabled(model.isResolving)
                            }
                        }
                    }
                }

                ForEach(model.customChannels) { channel in
                    HStack {
                        Image(systemName: Self.icon(for: channel.sourceKind))
                            .foregroundStyle(model.state.enabled ? Color.green : Color.secondary)
                            .accessibilityLabel(Self.kindLabel(for: channel.sourceKind))
                        if let landing = URL(string: channel.url) {
                            Link(channel.title, destination: landing)
                                .font(.subheadline)
                        } else {
                            Text(channel.title).font(.subheadline)
                        }
                        Spacer()
                        if model.canChooseBoards(channel) {
                            Button(channel.boards.map { "\($0.count) board\($0.count == 1 ? "" : "s")…" } ?? "Boards…") { model.chooseBoards(channel) }
                                .controlSize(.small)
                                .disabled(model.isResolving)
                        }
                        Button("Remove") { model.removeChannel(channel) }
                            .controlSize(.small)
                    }
                }

                HStack {
                    TextField("Paste a YouTube channel or playlist, Granicus archive, podcast feed or recordings page", text: $model.newChannelText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.addChannel() }
                        .accessibilityLabel("Channel or playlist to watch")
                    if model.isResolving {
                        ProgressView().controlSize(.small)
                    }
                    Button("Add") { model.addChannel() }
                        .disabled(model.isResolving || model.newChannelText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .sheet(item: $model.boardChoice) { choice in
                            BoardPicker(choice: choice, onDone: { model.applyBoards($0) }, onCancel: { model.boardChoice = nil })
                        }
                }
                Text("For example a channel's Videos page (https://www.youtube.com/@ChannelName/videos), a playlist for one board on a shared channel (https://www.youtube.com/playlist?list=…), a Granicus archive (https://city.granicus.com/ViewPublisher.php?view_id=2), or a school board's recordings page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                Toggle("Also save agendas and full packets when they're posted, and check again at meeting time for late documents",
                       isOn: model.agendasBinding)
                    .font(.subheadline)

                HStack {
                    Picker("Check every", selection: model.intervalBinding) {
                        Text("hour").tag(60)
                        Text("6 hours").tag(360)
                        Text("12 hours").tag(720)
                        Text("day").tag(1440)
                    }
                    .frame(width: 220)
                    Spacer()
                    if let lastCheck = model.state.lastCheck {
                        Text("Last check: \(lastCheck.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if model.isChecking {
                        ProgressView().controlSize(.small)
                    }
                    // Works with watching on or off: it checks whatever is
                    // ticked, right now.
                    Button(model.isChecking ? "Checking…" : "Check now") { model.checkNow() }
                        .disabled(model.isChecking || model.state.channels.isEmpty)
                }

                if let progress = model.progress {
                    VStack(alignment: .leading, spacing: 4) {
                        switch progress.phase {
                        case "downloading", "converting":
                            Label("New meeting found: \(progress.title)", systemImage: "sparkles")
                                .font(.subheadline)
                            Text(progress.channel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if progress.phase == "converting" {
                                ProgressView()
                                Text("Converting audio…").font(.caption).foregroundStyle(.secondary)
                            } else {
                                ProgressView(value: progress.percent, total: 100)
                                Text("Downloading \(Int(progress.percent))%").font(.caption).foregroundStyle(.secondary)
                            }
                        default:
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Checking channels for new meetings…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                if let noticeText = model.noticeText {
                    Text(noticeText)
                        .font(.caption)
                        .foregroundStyle(model.noticeIsError ? Color.red : Color.secondary)
                }

                Text("New meetings are saved to your save folder as m4a audio, with a notification that stays on screen until you dismiss it — click Allow when HearYe first asks to send notifications. Streams are fetched once the recording is finished; videos posted before you started watching are left alone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(4)
        }
    }
}

/// "Already saved on Dec. 16, 2026", with a way to see it.
private struct AlreadySavedView: View {
    let recording: SavedRecording
    let show: () -> Void

    var body: some View {
        let isThere = FileManager.default.fileExists(atPath: recording.file)
        GroupBox {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "tray.full.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(MeetingWatcher.alreadySavedText(recording)).font(.headline)
                    Text(isThere ? recording.fileURL.lastPathComponent
                         : "\(recording.fileURL.lastPathComponent) has been moved or deleted since.")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button(isThere ? "Show in Finder" : "Open Folder", action: show)
            }
            .padding(4)
        }
    }
}

/// Whether MacWhisper has each recent recording.
private struct TranscriptsView: View {
    @ObservedObject var model: WatcherModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Text("Transcripts").font(.headline)
                ForEach(model.transcripts) { recording in
                    HStack(spacing: 8) {
                        Image(systemName: Self.look(recording.transcript).icon)
                            .foregroundStyle(Self.look(recording.transcript).tint)
                        Text(recording.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(Self.look(recording.transcript).label).font(.caption).foregroundStyle(.secondary)
                        if recording.transcript == .missed || recording.transcript == .closed {
                            Button("Open in MacWhisper") { model.openInMacWhisper(recording) }.controlSize(.small)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private static func look(_ state: SavedRecording.Transcript) -> (icon: String, tint: Color, label: String) {
        switch state {
        case .ready: return ("checkmark.circle.fill", .green, "Transcript ready")
        case .missed: return ("exclamationmark.triangle.fill", .orange, "MacWhisper missed this")
        case .closed: return ("exclamationmark.triangle.fill", .orange, "MacWhisper is closed")
        case .unfinished: return ("exclamationmark.triangle.fill", .orange, "Started but not finished")
        case .waiting, .untracked, .unknown: return ("clock", .secondary, "Waiting for MacWhisper")
        }
    }
}

/// The boards found at a source, and which of them to follow.
private struct BoardChoice: Identifiable {
    let channel: WatchedChannel
    let boards: [String]
    var picked: Set<String>
    let isNew: Bool
    var id: String { channel.channelId }
}

private struct BoardPicker: View {
    @State var choice: BoardChoice
    let onDone: (BoardChoice) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Boards at \(choice.channel.title)").font(.headline)
            Text("Pick the boards to follow. A board that hasn't met lately may not be listed; if a new one appears, HearYe alerts you and leaves it off until you tick it.")
                .font(.caption).foregroundStyle(.secondary)
            if choice.channel.isYouTube {
                Text("This applies to agendas. YouTube recordings are still all saved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("All") { choice.picked = Set(choice.boards) }
                Button("None") { choice.picked = [] }
            }.controlSize(.small)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(choice.boards, id: \.self) { board in
                        Toggle(board, isOn: Binding(
                            get: { choice.picked.contains(board) },
                            set: { on in if on { choice.picked.insert(board) } else { choice.picked.remove(board) } }))
                            .toggleStyle(.checkbox)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 320)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }.keyboardShortcut(.cancelAction)
                Button(choice.isNew ? "Watch" : "Save") { onDone(choice) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct ContentView: View {
    @StateObject private var model = DownloaderModel()
    @StateObject private var watcherModel = WatcherModel()
    @FocusState private var urlFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Public Media URL (YouTube, Granicus)")
                        .font(.headline)
                    // A verbatim prompt: as a string literal the URL became a Markdown link
                    // and the rest of the hint rendered black, unreadable in dark mode.
                    TextField(text: $model.urlText, prompt: Text(verbatim: "https://www.youtube.com/watch?v=… or a Granicus meeting URL")) {
                        Text("Public media URL")
                    }
                        .textFieldStyle(.roundedBorder)
                        .focused($urlFieldFocused)
                        .disabled(model.isDownloading)
                        .onSubmit { submitFromURLField() }
                        .accessibilityLabel("Public media URL")

                    HStack {
                        Button("Inspect link") { model.inspect() }
                            .keyboardShortcut(.return, modifiers: [.command])
                            .disabled(model.isInspecting || model.isDownloading || model.urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if model.isInspecting {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Spacer()
                        Text("Links are inspected automatically as you paste or type.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(4)
            }
            // Dropping a link from Safari or Mail now works the same as pasting one.
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, !model.isDownloading else { return false }
                model.urlText = url.absoluteString
                return true
            }

            if let probe = model.probe {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(probe.title, systemImage: probe.confidence.systemImage)
                            .font(.headline)
                            .foregroundStyle(probe.confidence.tint)
                        Text("Source: \(probe.kind) — \(probe.detail)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Media source: \(probe.downloadURL.absoluteString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    .padding(4)
                }
            }

            if let saved = model.alreadySaved {
                AlreadySavedView(recording: saved) { model.showAlreadySaved() }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Audio output")
                        .font(.headline)
                    HStack {
                        TextField("Filename (defaults to media title)", text: $model.filename)
                            .textFieldStyle(.roundedBorder)
                            .disabled(model.isDownloading)
                            .accessibilityLabel("Output filename")
                        Picker("Format", selection: $model.format) {
                            ForEach(AudioFormat.allCases) { format in
                                Text(format.label).tag(format)
                            }
                        }
                        .frame(width: 240)
                        .disabled(model.isDownloading)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                        Text("Saved to \(MeetingWatcher.displayPath(watcherModel.outputDirectory))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Change…") { watcherModel.chooseOutputFolder() }
                            .controlSize(.small)
                            .help("Where HearYe saves audio, for downloads here and for watched meetings")
                        Spacer()
                        Button(model.lastOutputURL == nil ? "Open Folder" : "Reveal in Finder") {
                            model.openDownloads()
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.forward.app")
                        if let app = watcherModel.openWithAppName {
                            Text("Then open each new file in \(app)")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("Change…") { watcherModel.chooseOpenWithApp() }.controlSize(.small)
                            Button("Don't Open") { watcherModel.clearOpenWithApp() }.controlSize(.small)
                        } else {
                            Text("Optionally open each new file in another app, such as a transcription app")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("Choose App…") { watcherModel.chooseOpenWithApp() }.controlSize(.small)
                        }
                        Spacer()
                    }
                    ForEach(watcherModel.setupNotes, id: \.text) { note in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: note.level == .good ? "checkmark.circle.fill"
                                  : note.level == .fix ? "exclamationmark.triangle.fill" : "questionmark.circle")
                                .foregroundStyle(note.level == .good ? Color.green : note.level == .fix ? .orange : .secondary)
                            Text(note.text).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(4)
            }

            WatcherSectionView(model: watcherModel)

            if !watcherModel.transcripts.isEmpty { TranscriptsView(model: watcherModel) }

            VStack(alignment: .leading, spacing: 8) {
                if let progress = model.progress {
                    ProgressView(value: progress)
                    Text("\(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if model.isConverting {
                    ProgressView()
                    Text("Converting audio — this can take several minutes for a long meeting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if model.isDownloading {
                    ProgressView()
                }

                HStack {
                    Text(model.status)
                        .font(.subheadline)
                        .foregroundStyle(model.didFail ? Color.red : Color.secondary)
                        .lineLimit(2)
                    Spacer()
                    if model.isDownloading {
                        Button("Cancel") { model.cancelDownload() }
                    } else if model.isHeldForSpace {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { model.cancelHold() }
                    } else if model.hasSavedCurrentLink {
                        // The saved file is the payoff now; a re-download is the
                        // rare case and gets the quiet button.
                        Button("Download again") { model.startDownload() }
                            .disabled(!model.canDownload)
                        Button("Reveal in Finder") { model.openDownloads() }
                            .buttonStyle(.borderedProminent)
                    } else if model.alreadySaved != nil {
                        Button("Download again") { model.startDownload() }
                            .disabled(!model.canDownload)
                    } else {
                        Button("Download audio") { model.startDownload() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canDownload)
                    }
                }

                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Divider()
            Label("Use only public media you are allowed to download and transcribe. The app has no built-in duration limit; availability and provider terms still apply.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        // Scrollable, with a modest minimum: the window opens at content
        // height where the screen allows, and on a smaller display it can be
        // shrunk to fit above the Dock and scrolled instead of overflowing.
        .frame(minWidth: 720)
        .modifier(ScrollingContent())
        .onAppear { urlFieldFocused = true }
    }

    /// Wraps the page in a vertical scroller that still reports the content's
    /// own height as its ideal size, so the window opens content-sized.
    private struct ScrollingContent: ViewModifier {
        func body(content: Content) -> some View {
            ScrollView(.vertical) {
                content.fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 560)
        }
    }

    /// Return starts the download once a link has been inspected, instead of
    /// re-inspecting it and throwing the result away.
    private func submitFromURLField() {
        if model.hasSavedCurrentLink {
            // Return after a save shows the file rather than silently
            // downloading the same link twice.
            model.openDownloads()
        } else if model.alreadySaved != nil {
            // Likewise here; Download again takes a click.
            model.showAlreadySaved()
        } else if model.canDownload {
            model.startDownload()
        } else if !model.isHeldForSpace {
            model.inspect()
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(AppIdentity.name)
                    .font(.system(size: 26, weight: .bold))
                Text("Public meetings, preserved.")
                    .foregroundStyle(.secondary)
                AppVersionLine()
            }
            Spacer()
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 32))
                .foregroundStyle(Color.accentColor)
        }
    }
}

@main
private enum HearYeMain {
    /// launchd re-runs this same binary with `--watch-run` to poll watched
    /// channels headlessly; every other launch is the ordinary GUI app.
    static func main() async {
        if CommandLine.arguments.contains("--watch-run") {
            await MeetingWatcher.runOnce(force: CommandLine.arguments.contains("--force"))
            return
        }
        if CommandLine.arguments.contains("--transcript-check") {
            await MacWhisper.runChecks { title, body, missed in
                await MeetingWatcher.alert(title: title, body: body, missedFile: missed)
            }
            return
        }
        // The dialog's Open in MacWhisper button.
        if let index = CommandLine.arguments.firstIndex(of: "--open-in-macwhisper"),
           CommandLine.arguments.count > index + 1 {
            if let problem = MacWhisper.openByRequest(CommandLine.arguments[index + 1]) {
                await MeetingWatcher.alert(title: "Not opened", body: problem)
            }
            return
        }
        // Support diagnostic: inspects a link as the window does, and says how
        // it would be named and whether it's already saved (`--inspect <link>`).
        if let index = CommandLine.arguments.firstIndex(of: "--inspect"), CommandLine.arguments.count > index + 1,
           let url = URL(string: CommandLine.arguments[index + 1]) {
            do {
                let probe = await DownloaderModel.titled(try await SourceResolver().resolve(url))
                print("title: \(probe.title)")
                print("name: \(sanitizedBaseName(MeetingWatcher.recordingInfo(for: probe).baseName))")
                print(MeetingWatcher.alreadySaved(probe).map { "\(MeetingWatcher.alreadySavedText($0)): \($0.file)" } ?? "not saved before")
            } catch { print(error.localizedDescription) }
            return
        }
        // Support diagnostic: how a recording would be named
        // (`HearYe --name <title> [<board>]`).
        if let index = CommandLine.arguments.firstIndex(of: "--name"), CommandLine.arguments.count > index + 1 {
            let title = CommandLine.arguments[index + 1]
            print(sanitizedBaseName(RecordingInfo(
                title: title, board: CommandLine.arguments.count > index + 2 ? CommandLine.arguments[index + 2] : nil,
                date: RecordingInfo.date(in: title), source: "").baseName))
            return
        }
        // Support diagnostic: the setup check, in words.
        if CommandLine.arguments.contains("--macwhisper-setup") {
            for note in MeetingWatcher.setupNotes(MeetingWatcher.loadState()) { print("\(note.level): \(note.text)") }
            return
        }
        // Support diagnostic: what MacWhisper's library says about a file
        // (`HearYe --transcript-status <file>`), counting from its own date.
        if let index = CommandLine.arguments.firstIndex(of: "--transcript-status"),
           CommandLine.arguments.count > index + 1 {
            let file = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            print("installed: \(MacWhisper.isInstalled), running: \(MacWhisper.isRunning)")
            print(MacWhisper.lookup(file, savedAt: created))
            return
        }
        // The watcher hands alerts to a LaunchServices-launched instance of the
        // app (`open -n -b <bundle id> --args --alert <title> <body>`), the
        // only context Notification Center accepts posts from. Post and exit.
        if let index = CommandLine.arguments.firstIndex(of: "--alert"),
           CommandLine.arguments.count > index + 2 {
            let title = CommandLine.arguments[index + 1]
            let body = CommandLine.arguments[index + 2]
            var missedFile: String?
            if let m = CommandLine.arguments.firstIndex(of: "--missed"), CommandLine.arguments.count > m + 1 {
                missedFile = CommandLine.arguments[m + 1]
            }
            let center = UNUserNotificationCenter.current()
            var status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined {
                // First alert on a fresh Mac: this is where the permission
                // prompt appears, so the reporter can grant it in context.
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
                status = await center.notificationSettings().authorizationStatus
            }
            if status == .authorized {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                if let missedFile {
                    center.setNotificationCategories([AppDelegate.missedCategory])
                    content.categoryIdentifier = AppDelegate.missedCategory.identifier
                    content.userInfo = ["file": missedFile]
                }
                let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                if (try? await center.add(request)) != nil { return }
            }
            // Not permitted (a managed Mac can refuse outright, and the daemon
            // then drops posts silently): a dialog with the app's icon that
            // stays until dismissed is the visible alternative.
            MeetingWatcher.showIconDialog(title: title, body: body, missedFile: missedFile)
            return
        }
        // Support diagnostic: post one alert through each channel, from a
        // LaunchServices-launched instance (`open -a HearYe --args --alert-test`).
        if CommandLine.arguments.contains("--alert-test") {
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = "HearYe native test"
            content.body = "Posted through Notification Center."
            let nativeResult: String
            do {
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                nativeResult = "ok"
            } catch {
                nativeResult = error.localizedDescription
            }
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = ["-e", "display notification \"Posted through osascript from a LaunchServices-launched HearYe.\" with title \"HearYe osascript test\""]
            try? osa.run()
            osa.waitUntilExit()
            let line = "\(Date()): alert-test native=\(nativeResult) osascript-exit=\(osa.terminationStatus)\n"
            let logURL = MeetingWatcher.stateDirectory.appendingPathComponent("notifications.log")
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
            } else {
                try? Data(line.utf8).write(to: logURL)
            }
            return
        }
        // Support diagnostic: what a pasted source resolves to, as the
        // watcher would see it (`HearYe --resolve <link>`).
        if let index = CommandLine.arguments.firstIndex(of: "--resolve"),
           CommandLine.arguments.count > index + 1 {
            if let source = await MeetingWatcher.resolveSource(CommandLine.arguments[index + 1]) {
                print("\(source.sourceKind)\t\(source.title)\t\(source.channelId)\t\(source.feedURL ?? "")")
                if CommandLine.arguments.contains("--boards") {
                    for board in await MeetingWatcher.detectBoards(source) { print("  \(board)") }
                }
                // With --entries, also list what the watcher would see.
                if CommandLine.arguments.contains("--entries") {
                    var entries: [WatcherEntry]?
                    switch source.sourceKind {
                    case "podcast": entries = await MeetingWatcher.fetchPodcastEntries(feedURL: source.feedURL ?? source.url)
                    case "webpage": entries = await MeetingWatcher.fetchWebpageEntries(pageURL: source.url)
                    case "swagit", "primegov", "civicclerk", "legistar", "boarddocs", "proudcity": entries = await MeetingWatcher.fetchPlatformEntries(source)
                    default: entries = nil
                    }
                    for e in (entries ?? []).prefix(3) {
                        print("  \(e.title)\t\(e.mediaURL ?? e.id)")
                        if CommandLine.arguments.contains("--playable"), let m = e.mediaURL {
                            print("    -> \(MeetingWatcher.resolvePlayable(m))")
                        }
                    }
                }
            } else {
                print(MeetingWatcher.lastResolveHint ?? "not watchable")
            }
            return
        }
        // Support diagnostic: what macOS thinks of this app's notifications.
        if CommandLine.arguments.contains("--notification-status") {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            print("authorization:", settings.authorizationStatus.rawValue, "(0 undetermined, 1 denied, 2 authorized)")
            print("alertStyle:", settings.alertStyle.rawValue, "(0 none, 1 banner, 2 alert)")
            do {
                print("request granted:", try await center.requestAuthorization(options: [.alert, .sound]))
            } catch {
                print("request error:", error.localizedDescription)
            }
            return
        }
        HearYeApp.main()
    }
}

private struct HearYeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var showWhatsNew = false

    var body: some Scene {
        // A single window: with WindowGroup, Cmd-N opened rival windows that raced for
        // the same output filename.
        Window(AppIdentity.name, id: "main") {
            ContentView()
                .onAppear {
                    UpdateChecker.shared.checkInBackgroundIfDue()
                    EngineUpdater.shared.updateInBackgroundIfDue()
                    if WhatsNew.shouldShow() { showWhatsNew = true }
                }
                .sheet(isPresented: $showWhatsNew) { WhatsNewView() }
        }
        // Resizable down to the content's minimum, so it fits above the Dock
        // on a smaller display and scrolls; 2.0 locked the size to the content.
        .windowResizability(.contentMinSize)
        .commands {
            NewsroomCommands(appHelp: nil)
            CommandGroup(after: .appSettings) {
                EngineMenuButton()
            }
        }

        Window("About HearYe", id: "about") {
            AboutView(notices: AppIdentity.resource("THIRD_PARTY_NOTICES", "txt"),
                      pitch: "Public meetings, preserved: audio from YouTube, Granicus and recordings pages, saved for transcription — and watched for you.")
        }
        .windowResizability(.contentSize)

        Window("Report a Problem", id: "report") {
            ProblemReportView(subsystem: "com.kevin.hearye")
        }
        .windowResizability(.contentSize)

        Window("Download Engine", id: "engine") {
            EngineUpdateView()
        }
        .windowResizability(.contentSize)
    }
}

/// HearYe ▸ Download Engine…, beside Settings.
private struct EngineMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Download Engine…") { openWindow(id: "engine") }
    }
}

// MARK: - Meeting platforms

/// Hosted meeting systems many small governments use. Each lists its
/// recordings in its own way — an archive page (Swagit), a public JSON API
/// (PrimeGov, CivicClerk, Legistar) — and some hand back a player page rather
/// than a media file (Granicus, Swagit), which resolvePlayable turns into the
/// stream yt-dlp can fetch. Tested against Houston, Bryan and Cedar Rapids
/// (Swagit), Oklahoma City and Los Angeles (PrimeGov), Portland, Maine
/// (CivicClerk), St. Paul, Fresno and Seattle (Legistar).
extension MeetingWatcher {

    static func fetchText(_ address: String, timeout: TimeInterval = 30) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func fetchJSON(_ address: String) async -> Any? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// First capture group of every match.
    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            $0.numberOfRanges > 1 ? Range($0.range(at: 1), in: text).map { String(text[$0]) } : nil
        }
    }

    /// The board a meeting belongs to, from its title: "Planning Commission
    /// Meeting- CANCELLED - Nov 11, 2026" -> "Planning Commission".
    static func boardName(_ title: String) -> String {
        var t = decodeEntities(title)
        for (pattern, replacement) in [
            (#"(?i)[-–:]?\s*\b(cancell?ed|postponed)\b"#, ""),
            (#"(?i)[-–:,]?\s*\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2},?\s+\d{4}.*$"#, ""),
            (#"[-–:,]?\s*\b\d{1,2}/\d{1,2}/\d{2,4}.*$"#, ""),
            (#"[-–:,]?\s*\b(\d{4}-\d{2}-\d{2}|\d{1,2}-\d{1,2}-\d{4}).*$"#, ""),
            (#"[-–:,]?\s*\b\d{6}\b.*$"#, ""),
            (#"^[\s*•]+"#, ""),
            (#"(?i)^(hybrid|remote|virtual|in[- ]person)\s+"#, ""),
            (#"(?i)\bemergency\s+(meeting|mtg)\b"#, ""),
            (#"(?i)\b(regular|special|adjourned|meeting|mtg)\b"#, ""),
            (#"\s+"#, " "),
        ] {
            t = t.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " -–:,*"))
    }

    /// Spelling-proof form for comparing boards: "Parks, Open Spaces, and
    /// Lanes" and "Parks, Open Spaces and Lanes" are one board.
    static func boardKey(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: #"\(.*?\)"#, with: " ", options: .regularExpression)
            .filter { $0.isLetter || $0.isNumber || $0 == " " }
            .split(separator: " ").joined(separator: " ")
    }

    /// Whether a meeting is one the journalist follows. "Contains", so a joint
    /// Town Council/Planning Commission meeting counts for both boards.
    static func follows(_ channel: WatchedChannel, title: String) -> Bool {
        guard let boards = channel.boards else { return true }
        let key = boardKey(boardName(title))
        return key.isEmpty || boards.contains { key.contains(boardKey($0)) }
    }

    /// Boards in `titles` the journalist has never been offered, for a source
    /// followed selectively. Each is added to `knownBoards`, so it's told once.
    static func newBoards(_ channel: inout WatchedChannel, titles: [String]) -> [String] {
        guard channel.boards != nil else { return [] }
        var known = (channel.knownBoards ?? channel.boards ?? []).map(boardKey)
        var fresh: [String] = []
        for name in titles.map(boardName) where name.count > 2 {
            let key = boardKey(name)
            if !known.contains(where: { key.contains($0) }) {
                known.append(key)
                fresh.append(name)
            }
        }
        channel.knownBoards = (channel.knownBoards ?? channel.boards ?? []) + fresh
        return fresh
    }

    /// A Granicus archive's own sections, one per board, whether or not the
    /// board has met lately.
    static func granicusBoards(_ channel: WatchedChannel) async -> [String] {
        guard let page = agendaSource(for: channel), page.host?.hasSuffix(".granicus.com") == true,
              let html = await fetchText(page.absoluteString, timeout: 120) else { return [] }
        var seen = Set<String>()
        let sections = matches(#"class="CollapsiblePanelTab"[^>]*>\s*([^<]+?)\s*</div>"#, in: html)
            .map { decodeEntities($0.replacingOccurrences(of: "\\", with: "")) }
            .filter { seen.insert(boardKey($0)).inserted }
        // Sections by year (Marin's) aren't boards.
        return sections.contains { $0.range(of: #"^\d{4}$"#, options: .regularExpression) != nil } ? [] : sections
    }

    /// The boards at a source: the site's own list where it has one, then any
    /// others in its recent recordings and agendas, busiest first.
    static func detectBoards(_ channel: WatchedChannel) async -> [String] {
        var titles: [String] = []
        switch channel.sourceKind {
        case "podcast": titles += (await fetchPodcastEntries(feedURL: channel.feedURL ?? channel.url) ?? []).map(\.title)
        case "webpage": titles += (await fetchWebpageEntries(pageURL: channel.url) ?? []).map(\.title)
        case "swagit", "primegov", "civicclerk", "legistar", "boarddocs", "proudcity":
            titles += (await fetchPlatformEntries(channel) ?? []).map(\.title)
        default: break
        }
        if let source = agendaSource(for: channel) {
            titles += (await fetchAgendaMeetings(source) ?? []).map(\.title)
        }
        // Each board under its most used spelling.
        var spellings: [String: [String: Int]] = [:]
        for name in titles.map(boardName) where name.count > 2 {
            spellings[boardKey(name), default: [:]][name, default: 0] += 1
        }
        let counts = spellings.mapValues { $0.values.reduce(0, +) }
        // "Town Council (Caltrans Forum)" is a Town Council meeting.
        let keys = counts.keys.filter { key in !counts.keys.contains { $0 != key && key.contains($0) } }
        let found = keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }.compactMap { key in
            spellings[key]?.max { $0.value < $1.value }?.key
        }
        let listed = await granicusBoards(channel)
        let listedKeys = listed.map(boardKey)
        return listed + found.filter { name in !listedKeys.contains { boardKey(name).contains($0) } }
    }

    /// "okc.primegov.com" -> "Okc"; good enough for a default name.
    private static func siteName(_ host: String) -> String {
        let first = host.split(separator: ".").first.map(String.init) ?? host
        return first.prefix(1).uppercased() + first.dropFirst()
    }

    /// Watches a platform from whatever page of it the user pasted.
    static func resolvePlatform(url: URL, host: String, input: String) async -> WatchedChannel? {
        let first = host.split(separator: ".").first.map(String.init) ?? host
        var candidate: WatchedChannel?
        if host.hasSuffix(".swagit.com") {
            // Swagit's <title> is often just "SwagitAdmin"; the page heading
            // carries the place ("Houston, TX Video Archive").
            var title = await pageTitle(input) ?? ""
            if title.isEmpty || title.lowercased().contains("swagit"),
               let html = await fetchText(input),
               // The page also links other cities' archives; take the place
               // whose letters match the site's subdomain (houstontx).
               let place = matches(#"([A-Z][A-Za-z .'-]+, [A-Z]{2}) Video Archive"#, in: html).first(where: { p in
                   let letters = p.lowercased().replacingOccurrences(of: "city of ", with: "").filter(\.isLetter)
                   return letters == first
               }) {
                title = "\(place) meetings"
            }
            candidate = WatchedChannel(url: input, channelId: "swagit:\(input)",
                                       title: title.isEmpty || title.lowercased().contains("swagit") ? "\(siteName(host)) meetings" : title,
                                       kind: "swagit")
        } else if host.hasSuffix(".primegov.com") {
            candidate = WatchedChannel(url: "https://\(host)/public/portal", channelId: "primegov:\(host)",
                                       title: "\(siteName(host)) meetings", kind: "primegov", feedURL: host)
        } else if host.hasSuffix(".portal.civicclerk.com") {
            candidate = WatchedChannel(url: "https://\(host)/", channelId: "civicclerk:\(first)",
                                       title: "\(siteName(host)) meetings", kind: "civicclerk", feedURL: first)
        } else if host == "go.boarddocs.com" || host.hasSuffix(".boarddocs.com") {
            // go.boarddocs.com/<state>/<org>/Board.nsf/...
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return nil }
            let site = "\(parts[0])/\(parts[1])"
            candidate = WatchedChannel(url: "https://go.boarddocs.com/\(site)/Board.nsf/Public", channelId: "boarddocs:\(site)",
                                       title: "\(parts[1].uppercased()) board meetings", kind: "boarddocs", feedURL: site)
        } else if host.hasSuffix(".legistar.com") {
            candidate = WatchedChannel(url: "https://\(host)/Calendar.aspx", channelId: "legistar:\(first)",
                                       title: "\(siteName(host)) meetings", kind: "legistar", feedURL: first)
        }
        // ProudCity (WordPress for cities): no telltale host, so look for its
        // scripts on the page, then confirm the "meeting" post type exists.
        var probe: String?
        if candidate == nil { probe = await fetchText(input); if probe == nil { probe = await fetchText("https://\(host)/") } }
        if candidate == nil, let html = probe, html.contains("proud-actions-app") || html.contains("ProudCity"),
           let list = await fetchText("https://\(host)/wp-json/wp/v2/meetings?per_page=1&_fields=type"), list.contains("\"meeting\"") {
            let site = (await pageTitle("https://\(host)/") ?? "").components(separatedBy: CharacterSet(charactersIn: "|–-")).last?
                .trimmingCharacters(in: .whitespaces) ?? ""
            candidate = WatchedChannel(url: "https://\(host)/meetings/", channelId: "proudcity:\(host)",
                                       title: site.isEmpty ? "\(siteName(host)) meetings" : "\(site) meetings", kind: "proudcity", feedURL: host)
        }
        guard let channel = candidate else { return nil }
        guard let entries = await fetchPlatformEntries(channel), !entries.isEmpty else {
            lastResolveHint = channel.sourceKind == "boarddocs"
                ? "This BoardDocs site doesn't attach video to its meetings. Look on the district's website for where it posts recordings (often YouTube) and add that instead."
                : "HearYe recognized \(host) but found no recordings there yet."
            return nil
        }
        return channel
    }

    static func fetchPlatformEntries(_ channel: WatchedChannel) async -> [WatcherEntry]? {
        switch channel.sourceKind {
        case "swagit": return await swagitEntries(page: channel.url)
        case "primegov": return await primeGovEntries(host: channel.feedURL ?? "")
        case "civicclerk": return await civicClerkEntries(tenant: channel.feedURL ?? "")
        case "legistar": return await legistarEntries(client: channel.feedURL ?? "")
        case "boarddocs": return await boardDocsEntries(site: channel.feedURL ?? "")
        case "proudcity": return await proudCityEntries(host: channel.feedURL ?? "")
        default: return nil
        }
    }

    /// Swagit archive pages link each meeting as /videos/<id>; the link text
    /// is the meeting's name and date.
    static func swagitEntries(page: String) async -> [WatcherEntry]? {
        guard let base = URL(string: page), let html = await fetchText(page),
              let regex = try? NSRegularExpression(pattern: #"<a\b[^>]*href="([^"]*/videos/(\d+))"[^>]*>(.*?)</a>"#,
                                                   options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }
        var seen = Set<String>(), entries: [WatcherEntry] = []
        for m in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let hrefR = Range(m.range(at: 1), in: html), let labelR = Range(m.range(at: 3), in: html),
                  let href = URL(string: String(html[hrefR]), relativeTo: base)?.absoluteString else { continue }
            let label = String(html[labelR])
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if seen.contains(href) {
                // The same video is often linked twice (thumbnail, then name);
                // keep the version that carries a name.
                if !label.isEmpty, let i = entries.firstIndex(where: { $0.id == href }), entries[i].title.hasPrefix("Meeting video") {
                    entries[i] = WatcherEntry(id: href, title: label, mediaURL: href)
                }
                continue
            }
            seen.insert(href)
            entries.append(WatcherEntry(id: href, title: label.isEmpty ? "Meeting video \(href.split(separator: "/").last ?? "")" : label, mediaURL: href))
        }
        return entries.isEmpty ? nil : entries
    }

    /// PrimeGov's public portal API: archived meetings for this year and last,
    /// newest first, keeping the ones with a video link.
    static func primeGovEntries(host: String) async -> [WatcherEntry]? {
        guard !host.isEmpty else { return nil }
        let host = primeGovAPIHost(host)
        let year = Calendar.current.component(.year, from: Date())
        var meetings: [[String: Any]] = []
        for y in [year, year - 1] {
            if let list = await fetchJSON("https://\(host)/api/v2/PublicPortal/ListArchivedMeetings?year=\(y)") as? [[String: Any]] {
                meetings += list
            }
        }
        // Newer "OneMeeting" portals (Marin County, Sept. 2026) dropped the
        // by-year list; they answer by days back instead.
        if meetings.isEmpty, let list = await fetchJSON("https://\(host)/api/v2/PublicPortal/ListArchivedMeetingsByDays?days=730") as? [[String: Any]] {
            meetings = list
        }
        // Their video links are protocol-relative (//marin.granicus.com/…).
        meetings = meetings.map { m in
            var m = m
            if let v = m["videoUrl"] as? String, v.hasPrefix("//") { m["videoUrl"] = "https:" + v }
            return m
        }
        let entries = meetings
            .filter { ($0["videoUrl"] as? String)?.hasPrefix("http") == true }
            .sorted { ($0["dateTime"] as? String ?? "") > ($1["dateTime"] as? String ?? "") }
            .prefix(40)
            .map { m -> WatcherEntry in
                let title = [(m["title"] as? String)?.trimmingCharacters(in: .whitespaces), m["date"] as? String]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                return WatcherEntry(id: "primegov:\(host):\(m["id"] ?? "")", title: title, mediaURL: m["videoUrl"] as? String)
            }
        return entries.isEmpty ? nil : Array(entries)
    }

    /// CivicClerk's public API. Meetings carry a media address (full, or a
    /// path in CivicPlus's storage) or a YouTube ID.
    static func civicClerkEntries(tenant: String) async -> [WatcherEntry]? {
        guard !tenant.isEmpty,
              let obj = await fetchJSON("https://\(tenant).api.civicclerk.com/v1/Events?$filter=hasMedia%20eq%20true&$orderby=startDateTime%20desc&$top=40") as? [String: Any],
              let events = obj["value"] as? [[String: Any]] else { return nil }
        let entries = events.compactMap { e -> WatcherEntry? in
            var media = e["externalMediaUrl"] as? String ?? ""
            let streamPath = e["mediaStreamPath"] as? String ?? ""
            if !media.hasPrefix("http"), streamPath.hasPrefix("http") {
                media = streamPath
            } else if !media.hasPrefix("http"), streamPath.hasPrefix("stream/"),
                      let file = streamPath.split(separator: "/").last {
                // Uploaded files: stream/<TENANT>/<file> lives in the tenant's
                // container on CivicPlus's blob storage.
                media = "https://cpmedia.blob.core.windows.net/\(tenant.lowercased())/\(file)"
            }
            if !media.hasPrefix("http"), let yt = e["youtubeVideoId"] as? String, !yt.isEmpty {
                media = "https://www.youtube.com/watch?v=\(yt)"
            }
            guard media.hasPrefix("http") else { return nil }
            let date = (e["startDateTime"] as? String).map { String($0.prefix(10)) } ?? ""
            let name = (e["eventName"] as? String ?? "Meeting").trimmingCharacters(in: .whitespaces)
            return WatcherEntry(id: "civicclerk:\(tenant):\(e["id"] ?? "")", title: "\(name), \(date)", mediaURL: media)
        }
        return entries.isEmpty ? nil : entries
    }

    /// BoardDocs lists every meeting in a JSON feed meant for search engines.
    /// Each meeting's page (a form POST) carries a "Swagit Video" button
    /// (data-client, data-ref) when the district records through Swagit, or
    /// plain links to YouTube, Vimeo or Granicus. Only the newest dozen
    /// meetings are opened, one request each. Tested on Prince George County
    /// Public Schools, Va.
    static func boardDocsEntries(site: String) async -> [WatcherEntry]? {
        guard !site.isEmpty else { return nil }
        let base = "https://go.boarddocs.com/\(site)/Board.nsf"
        guard let text = await fetchText("\(base)/BD-GETMeetingsListForSEO?open"),
              let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return nil }
        let recent = list
            .filter { ($0["Date"] as? String ?? "") <= ISO8601DateFormatter().string(from: Date()) }
            .sorted { ($0["Date"] as? String ?? "") > ($1["Date"] as? String ?? "") }
            .prefix(12)
        var entries: [WatcherEntry] = []
        for m in recent {
            guard let id = m["Unique"] as? String, let html = await postForm("\(base)/BD-GetMeeting?open",
                                                                             body: "id=\(id)&current_committee_id=x") else { continue }
            var media: String?
            if let client = matches(#"btn-meeting-video"[^>]*data-client="([^"]+)""#, in: html).first,
               let ref = matches(#"btn-meeting-video"[^>]*data-ref="(\d+)""#, in: html).first {
                media = "https://\(client).swagit.com/videos/\(ref)"
            } else {
                media = matches(#"(https?://[^"'\s<]*(?:youtube\.com/watch\?v=|youtu\.be/|vimeo\.com/\d|granicus\.com/MediaPlayer|swagit\.com/videos/)[^"'\s<]*)"#, in: html).first?
                    .replacingOccurrences(of: "&amp;", with: "&")
            }
            guard let media else { continue }
            let name = (m["Name"] as? String ?? "Meeting").trimmingCharacters(in: .whitespaces)
            entries.append(WatcherEntry(id: "boarddocs:\(site):\(id)", title: name, mediaURL: media))
        }
        return entries.isEmpty ? nil : entries
    }

    /// ProudCity sites publish each meeting as a WordPress "meeting" post;
    /// once the recording is up (usually on YouTube), it's embedded in that
    /// post's page. The API's newest posts are mostly upcoming meetings, so
    /// this reads the newest 24 and opens each page. Tested on Belvedere, Calif.
    static func proudCityEntries(host: String) async -> [WatcherEntry]? {
        guard !host.isEmpty,
              let text = await fetchText("https://\(host)/wp-json/wp/v2/meetings?per_page=24&_fields=id,link,title"),
              let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return nil }
        var entries: [WatcherEntry] = []
        for m in list {
            guard let link = m["link"] as? String, let html = await fetchText(link) else { continue }
            var media: String?
            if let yt = matches(#"(?:youtube(?:-nocookie)?\.com/(?:embed/|watch\?v=|live/)|youtu\.be/)([A-Za-z0-9_-]{11})"#, in: html).first {
                media = "https://www.youtube.com/watch?v=\(yt)"
            } else if let vimeo = matches(#"vimeo\.com/(?:video/)?(\d{6,})"#, in: html).first {
                media = "https://vimeo.com/\(vimeo)"
            }
            guard let media else { continue }
            let title = ((m["title"] as? [String: Any])?["rendered"] as? String ?? "Meeting")
                .replacingOccurrences(of: "&#8211;", with: "–").replacingOccurrences(of: "&amp;", with: "&")
            entries.append(WatcherEntry(id: "proudcity:\(host):\(m["id"] ?? link)", title: title, mediaURL: media))
        }
        return entries.isEmpty ? nil : entries
    }

    static func postForm(_ address: String, body: String) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Legistar's public Web API. EventMedia is a Granicus clip number on most
    /// sites (played from <client>.granicus.com) or a full link on others.
    static func legistarEntries(client: String) async -> [WatcherEntry]? {
        guard !client.isEmpty else { return nil }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date().addingTimeInterval(86_400))
        guard let events = await fetchJSON("https://webapi.legistar.com/v1/\(client)/events?$top=60&$orderby=EventDate%20desc&$filter=EventDate%20lt%20datetime'\(today)'") as? [[String: Any]] else { return nil }
        let entries = events.compactMap { e -> WatcherEntry? in
            guard let media = e["EventMedia"] as? String, !media.isEmpty else { return nil }
            let mediaURL = media.hasPrefix("http") ? media
                : media.allSatisfy(\.isNumber) ? "https://\(client).granicus.com/MediaPlayer.php?clip_id=\(media)" : nil
            // Links to a city's own video site (Seattle Channel) need a player
            // HearYe doesn't have; keep Granicus, YouTube, Vimeo and files.
            guard let mediaURL, isFetchableMedia(mediaURL) else { return nil }
            let date = (e["EventDate"] as? String).map { String($0.prefix(10)) } ?? ""
            let body = (e["EventBodyName"] as? String ?? "Meeting").trimmingCharacters(in: .whitespaces)
            return WatcherEntry(id: "legistar:\(client):\(e["EventId"] ?? media)", title: "\(body), \(date)", mediaURL: mediaURL)
        }
        return entries.isEmpty ? nil : entries
    }

    static func isFetchableMedia(_ link: String) -> Bool {
        let l = link.lowercased()
        return l.contains("granicus.com") || l.contains("youtube.com") || l.contains("youtu.be")
            || l.contains("vimeo.com") || l.contains("swagit.com")
            || l.range(of: #"\.(mp3|m4a|mp4|m4v|mov|wav|m3u8)(\?|$)"#, options: .regularExpression) != nil
    }

    /// Player pages to the stream inside them: Granicus MediaPlayer.php and
    /// Swagit /videos/<id> pages both embed an HLS playlist. Anything else is
    /// returned unchanged for yt-dlp.
    static func resolvePlayable(_ mediaURL: String) -> String {
        let lower = mediaURL.lowercased()
        guard (lower.contains("granicus.com/mediaplayer.php") || lower.range(of: #"swagit\.com/videos/\d+$"#, options: .regularExpression) != nil),
              let url = URL(string: mediaURL) else { return mediaURL }
        func stream(from page: URL) -> String? {
            var request = URLRequest(url: page, timeoutInterval: 30)
            request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
            let done = DispatchSemaphore(value: 0)
            var html = ""
            URLSession.shared.dataTask(with: request) { data, _, _ in
                html = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                done.signal()
            }.resume()
            _ = done.wait(timeout: .now() + 35)
            return matches(#"(https?://[^"'\s<>]+?\.m3u8)"#, in: html).first
        }
        if let found = stream(from: url) { return found }
        // Older Swagit archives (bryantx.swagit.com) link /videos/<id> pages
        // that only exist on the newer host (bryantx.new.swagit.com).
        if let host = url.host, host.hasSuffix(".swagit.com"), !host.hasSuffix(".new.swagit.com"),
           let sub = host.split(separator: ".").first,
           let newer = URL(string: "https://\(sub).new.swagit.com\(url.path)"),
           let found = stream(from: newer) {
            return found
        }
        return mediaURL
    }
}

// MARK: - Agendas and packets

private struct AgendaDoc {
    let name: String
    let url: String
    /// The agenda item the document belongs to ("CC-1", "CA-1.a"); nil for
    /// the agenda and packet themselves.
    var item: String? = nil
}

private struct AgendaMeeting {
    let key: String
    let title: String
    /// yyyy-MM-dd
    let date: String
    var start: Date?
    /// The meeting's own page, read for attachments and the start time.
    var page: String?
    var docs: [AgendaDoc]
    /// The platform publishes its own full packet (PrimeGov). Either way
    /// every document is saved too, named for its agenda item. (Binding
    /// them into one PDF with PDFKit or Core Graphics re-encodes the scans
    /// at about three times the size, so HearYe doesn't.)
    var hasPacket = false
}

/// Watches the same bodies' agenda sites: saves each agenda and its full
/// packet into a folder per meeting as soon as they're posted, then reads the
/// meeting again at its start time and saves anything added since — late
/// mail, supplemental items, revised staff reports — with an alert.
extension MeetingWatcher {

    /// The edition's Sources.json, read here because WatcherModel's copy is
    /// main-actor bound. Lets an older watch list pick up an agenda site the
    /// preset gained later.
    static let bundledSources: [WatchedChannel] = {
        guard let url = Bundle.main.url(forResource: "Sources", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([WatchedChannel].self, from: data) else { return [] }
        return list
    }()

    /// "portal-marincounty.primegov.com" serves the page; the API answers on
    /// "marincounty.primegov.com".
    static func primeGovAPIHost(_ host: String) -> String {
        host.hasPrefix("portal-") ? String(host.dropFirst("portal-".count)) : host
    }

    /// Where a channel's agendas are posted: its own agenda site, the
    /// preset's, or the recordings platform when that carries agendas too.
    static func agendaSource(for channel: WatchedChannel) -> URL? {
        if let a = channel.agendaURL ?? bundledSources.first(where: { $0.channelId == channel.channelId })?.agendaURL {
            return URL(string: a)
        }
        let feed = channel.feedURL ?? ""
        switch channel.sourceKind {
        case "primegov", "proudcity": return URL(string: "https://\(feed)/")
        case "legistar": return URL(string: "https://\(feed).legistar.com/")
        case "podcast":
            // A Granicus podcast feed's view also lists its agendas.
            guard let u = URL(string: feed), let host = u.host, host.hasSuffix(".granicus.com"),
                  let view = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "view_id" })?.value
            else { return nil }
            return URL(string: "https://\(host)/ViewPublisher.php?view_id=\(view)")
        default: return nil
        }
    }

    static func fetchAgendaMeetings(_ source: URL) async -> [AgendaMeeting]? {
        guard let host = source.host?.lowercased() else { return nil }
        let query = URLComponents(url: source, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if host.hasSuffix(".primegov.com") {
            return await primeGovAgendas(host: primeGovAPIHost(host),
                                         committee: query.first(where: { $0.name.lowercased() == "committeeid" })?.value)
        }
        if host.hasSuffix(".granicus.com") {
            return await granicusAgendas(host: host, view: query.first(where: { $0.name == "view_id" })?.value ?? "1")
        }
        if host.hasSuffix(".legistar.com") {
            return await legistarAgendas(client: String(host.split(separator: ".")[0]))
        }
        return await wordPressAgendas(host: host)
    }

    // MARK: Platforms

    static let localStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// "Nov 5 6.42 PM" — colons can't go in file names.
    static let addedStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d h.mm a"
        return f
    }()

    static let dayStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// yyyy-MM-dd from "Nov 05, 2026", "November 9, 2026" or "11/09/2026".
    static func isoDate(in text: String) -> String? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let pattern = #"\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+(\d{1,2}),?\s+(\d{4})"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let mon = Range(m.range(at: 1), in: text), let day = Range(m.range(at: 2), in: text), let year = Range(m.range(at: 3), in: text),
           let index = months.firstIndex(of: text[mon].prefix(3).lowercased()), let d = Int(text[day]) {
            return String(format: "%@-%02d-%02d", String(text[year]), index + 1, d)
        }
        if let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2})/(\d{1,2})/(\d{4})"#),
           let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let mo = Range(m.range(at: 1), in: text), let d = Range(m.range(at: 2), in: text), let y = Range(m.range(at: 3), in: text),
           let month = Int(text[mo]), let day = Int(text[d]) {
            return String(format: "%@-%02d-%02d", String(text[y]), month, day)
        }
        return nil
    }

    /// The first clock time in a page ("6:30 p.m.", "03:00 pm") on `date`.
    static func startTime(in text: String, date: String) -> Date? {
        guard let regex = try? NSRegularExpression(pattern: #"\b(\d{1,2}):(\d{2})\s*([ap])\.?\s?m\b"#, options: [.caseInsensitive]),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let h = Range(m.range(at: 1), in: text), let mi = Range(m.range(at: 2), in: text), let ap = Range(m.range(at: 3), in: text),
              var hour = Int(text[h]), let minute = Int(text[mi]), hour <= 12, minute < 60 else { return nil }
        hour %= 12
        if text[ap].lowercased() == "p" { hour += 12 }
        return localStamp.date(from: String(format: "%@T%02d:%02d:00", date, hour, minute))
    }

    /// PrimeGov: upcoming meetings plus the last few days of the archive (a
    /// meeting moves there once it starts, which is when it's read again).
    /// Each published document is a compiled agenda (HTML) or PDF, the full
    /// packet among them; item attachments are links in the HTML agenda.
    static func primeGovAgendas(host: String, committee: String?) async -> [AgendaMeeting]? {
        var meetings: [[String: Any]] = []
        var answered = false
        for path in ["ListUpcomingMeetings", "ListArchivedMeetingsByDays?days=3"] {
            if let list = await fetchJSON("https://\(host)/api/v2/PublicPortal/\(path)") as? [[String: Any]] {
                answered = true
                meetings += list
            }
        }
        guard answered else { return nil }
        var seen = Set<String>()
        return meetings.compactMap { m -> AgendaMeeting? in
            let id = "\(m["id"] ?? "")"
            guard !seen.contains(id) else { return nil }
            seen.insert(id)
            if let committee, "\(m["committeeId"] ?? "")" != committee { return nil }
            let title = (m["title"] as? String ?? "Meeting").trimmingCharacters(in: .whitespaces)
            if title.lowercased().hasPrefix("test") { return nil }
            let stamp = m["dateTime"] as? String ?? ""
            var docs: [AgendaDoc] = []
            var page: String?
            for d in m["documentList"] as? [[String: Any]] ?? [] {
                let name = (d["templateName"] as? String ?? "Document").trimmingCharacters(in: .whitespaces)
                let template = "\(d["templateId"] ?? "")"
                switch d["compileOutputType"] as? Int {
                case 1:
                    docs.append(AgendaDoc(name: name, url: "https://\(host)/Public/CompiledDocument?meetingTemplateId=\(template)&compileOutputType=1"))
                case 3:
                    let url = "https://\(host)/Portal/Meeting?meetingTemplateId=\(template)"
                    if page == nil, name.lowercased().contains("agenda") { page = url }
                    docs.append(AgendaDoc(name: name, url: url))
                default: break
                }
            }
            return AgendaMeeting(key: "primegov:\(host):\(id)", title: title, date: String(stamp.prefix(10)),
                                 start: localStamp.date(from: String(stamp.prefix(19))), page: page, docs: docs,
                                 hasPacket: docs.contains { $0.name.lowercased().contains("packet") })
        }
    }

    /// Granicus: the view's agenda feed. Each agenda page links the item
    /// attachments (MetaViewer.php) and says when the meeting starts.
    static func granicusAgendas(host: String, view: String) async -> [AgendaMeeting]? {
        guard let xml = await fetchText("https://\(host)/ViewPublisherRSS.php?view_id=\(view)&mode=agendas") else { return nil }
        let listed = xml.components(separatedBy: "<item>").dropFirst().compactMap { item -> AgendaMeeting? in
            guard let title = matches(#"<title>(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?</title>"#, in: item).first.map(decodeEntities),
                  let link = matches(#"<link>(.*?)</link>"#, in: item).first.map(decodeEntities),
                  let date = isoDate(in: title), !title.lowercased().contains("cancel") else { return nil }
            let event = matches(#"(?:event_id|clip_id)=(\d+)"#, in: link).first ?? link
            return AgendaMeeting(key: "granicus:\(host):\(event)", title: title, date: date, start: nil, page: link,
                                 docs: [AgendaDoc(name: "Agenda", url: link)])
        }
        // Only events: clip and event numbers are separate series, so an old
        // recording can share a number with an upcoming meeting.
        let known = Set(listed.filter { $0.page?.contains("event_id=") == true }.map(\.key))
        return listed + (await granicusUpcoming(host: host, view: view)).filter { !known.contains($0.key) }
    }

    /// The Upcoming Events table on the view's page. The feed can leave out
    /// meetings the table has: Tiburon's listed the Design Review Board but
    /// not the Town Council the same week.
    static func granicusUpcoming(host: String, view: String) async -> [AgendaMeeting] {
        guard let html = await fetchText("https://\(host)/ViewPublisher.php?view_id=\(view)", timeout: 120) else { return [] }
        return html.components(separatedBy: "<tr").dropFirst().compactMap { row -> AgendaMeeting? in
            guard row.contains("listingRow"), let event = matches(#"AgendaViewer\.php\?[^"']*event_id=(\d+)"#, in: row).first else { return nil }
            let cells = matches(#"(?s)<td[^>]*>(.*?)</td>"#, in: row).map {
                decodeEntities($0.replacingOccurrences(of: "&nbsp;", with: " ")
                    .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression))
            }
            guard cells.count >= 2, let date = isoDate(in: cells[1]), !cells[0].lowercased().contains("cancel") else { return nil }
            let link = "https://\(host)/AgendaViewer.php?view_id=\(view)&event_id=\(event)"
            return AgendaMeeting(key: "granicus:\(host):\(event)", title: "\(cells[0]) - \(cells[1].components(separatedBy: " - ")[0])", date: date,
                                 start: startTime(in: cells[1], date: date), page: link, docs: [AgendaDoc(name: "Agenda", url: link)])
        }
    }

    /// Legistar's Web API: the agenda file, and the start time it lists.
    static func legistarAgendas(client: String) async -> [AgendaMeeting]? {
        let from = dayStamp.string(from: Date().addingTimeInterval(-2 * 86_400))
        guard let events = await fetchJSON("https://webapi.legistar.com/v1/\(client)/events?$top=40&$orderby=EventDate%20desc&$filter=EventDate%20ge%20datetime'\(from)'") as? [[String: Any]] else { return nil }
        return events.compactMap { e -> AgendaMeeting? in
            let date = String((e["EventDate"] as? String ?? "").prefix(10))
            guard !date.isEmpty else { return nil }
            let body = (e["EventBodyName"] as? String ?? "Meeting").trimmingCharacters(in: .whitespaces)
            var docs: [AgendaDoc] = []
            if let agenda = e["EventAgendaFile"] as? String, agenda.hasPrefix("http") { docs.append(AgendaDoc(name: "Agenda", url: agenda)) }
            return AgendaMeeting(key: "legistar:\(client):\(e["EventId"] ?? date)", title: "\(body) - \(date)", date: date,
                                 start: startTime(in: e["EventTime"] as? String ?? "", date: date),
                                 page: e["EventInSiteURL"] as? String, docs: docs)
        }
    }

    /// WordPress sites that post each meeting as a "meeting" (ProudCity,
    /// Belvedere): the post goes up early, the agenda PDFs are added to its
    /// page later, so the page itself is the document list.
    static func wordPressAgendas(host: String) async -> [AgendaMeeting]? {
        guard let text = await fetchText("https://\(host)/wp-json/wp/v2/meetings?per_page=30&_fields=id,link,title"),
              let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return nil }
        return list.compactMap { m -> AgendaMeeting? in
            let title = decodeEntities((m["title"] as? [String: Any])?["rendered"] as? String ?? "")
            guard let link = m["link"] as? String, let date = isoDate(in: title),
                  !title.lowercased().contains("cancel") else { return nil }
            return AgendaMeeting(key: "wp:\(host):\(m["id"] ?? link)", title: title, date: date, start: nil, page: link, docs: [])
        }
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#038;", with: "&")
            .replacingOccurrences(of: "&#8211;", with: "–").replacingOccurrences(of: "&#8217;", with: "’")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#039;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads the meeting's page for the documents linked from it and, when the
    /// listing didn't say, the start time.
    static func withPageDocuments(_ meeting: AgendaMeeting) async -> AgendaMeeting {
        guard let page = meeting.page, let base = URL(string: page), let html = await fetchText(page, timeout: 60) else { return meeting }
        var m = meeting
        if m.start == nil {
            let text = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            m.start = startTime(in: text, date: m.date)
        }
        m.docs += attachments(in: html, base: base, skipping: Set(m.docs.map(\.url)))
        // Belvedere lists only the agenda on the page; the staff reports are
        // links inside the agenda PDF.
        for agenda in m.docs where agenda.name == "Agenda" {
            guard let url = URL(string: agenda.url),
                  var (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 120)) else { continue }
            if let file = googleViewerTarget(response.url), let (pdf, _) = try? await URLSession.shared.data(for: URLRequest(url: file, timeoutInterval: 120)) {
                data = pdf
            }
            m.docs += linkedDocuments(inPDF: data, skipping: Set(m.docs.map(\.url)))
        }
        return m
    }

    /// The documents an agenda PDF links to, in order, each under the item
    /// number that starts its line ("4.A.", "3."); a link on an unnumbered
    /// line ("• Correspondence") stays with the item above it.
    static func linkedDocuments(inPDF data: Data, skipping known: Set<String>) -> [AgendaDoc] {
        guard let pdf = PDFDocument(data: data), let numberRx = try? NSRegularExpression(pattern: #"^\s*(\d{1,2}(?:\.[A-Za-z0-9]{1,2})?)[.)]?\s"#) else { return [] }
        var docs: [AgendaDoc] = []
        var seen = known
        var current: String?
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            for note in page.annotations {
                guard let url = (note.action as? PDFActionURL)?.url ?? note.url,
                      url.path.lowercased().hasSuffix(".pdf") || acrobatShare(url),
                      !seen.contains(url.absoluteString) else { continue }
                seen.insert(url.absoluteString)
                let line = page.selectionForLine(at: CGPoint(x: note.bounds.midX, y: note.bounds.midY))?.string ?? ""
                let range = NSRange(line.startIndex..., in: line)
                if let hit = numberRx.firstMatch(in: line, range: range), let r = Range(hit.range(at: 1), in: line) {
                    current = String(line[r])
                }
                docs.append(AgendaDoc(name: "Attachment", url: url.absoluteString, item: current))
            }
        }
        return docs
    }

    /// The file behind a Google Docs viewer page, where Granicus sends agendas
    /// that were uploaded as PDFs.
    static func googleViewerTarget(_ url: URL?) -> URL? {
        guard let url, url.host == "docs.google.com", url.path.hasPrefix("/gview"),
              let inner = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else { return nil }
        return URL(string: inner)
    }

    /// An Adobe Acrobat share link: a viewer page, not the file.
    static func acrobatShare(_ url: URL) -> Bool {
        url.host?.lowercased() == "acrobat.adobe.com" && url.path.hasPrefix("/id/urn:")
    }

    /// The signed file address in an Acrobat share page. It expires, so it's
    /// looked up at download time and the share link stays the document's id.
    static func acrobatDownloadURL(_ share: String) async -> URL? {
        guard let html = await fetchText(share, timeout: 60),
              let r = html.range(of: #""download_url":"[^"]+""#, options: .regularExpression) else { return nil }
        let quoted = String(html[r].dropFirst(#""download_url":"#.count))
        return (try? JSONSerialization.jsonObject(with: Data(quoted.utf8), options: .fragmentsAllowed) as? String).flatMap { URL(string: $0) }
    }

    /// Every document linked from an agenda page, in agenda order, each
    /// tagged with the item number it sits under. Item numbers are short
    /// cells or paragraphs of their own: Granicus "CC-1", "PH-2"; PrimeGov
    /// "CA – 1." then "a." beneath it (→ "CA-1.a"); plain "4." and "B.".
    static func attachments(in html: String, base: URL, skipping known: Set<String>) -> [AgendaDoc] {
        let link = #"href\s*=\s*["']([^"']*(?:historyattachment/\?historyId=[0-9a-fA-F-]+|MetaViewer\.php\?[^"']+|\.pdf(?:\?[^"']*)?))["']"#
        let number = #"<(?:td|p|span|strong|div)\b[^>]*>\s*(?:<[^>]+>\s*)*((?:[A-Z]{1,4}\s*[-–]\s*)?\d{1,2}(?:\.\d{1,2})?|[A-Za-z])[.)]?\s*(?:<[^>]+>\s*)*</(?:td|p|span|strong|div)>"#
        guard let linkRx = try? NSRegularExpression(pattern: link, options: [.caseInsensitive]),
              let numberRx = try? NSRegularExpression(pattern: number) else { return [] }
        let all = NSRange(html.startIndex..., in: html)
        // (offset, item number) and (offset, link), merged in page order.
        var marks: [(Int, String)] = numberRx.matches(in: html, range: all).compactMap { m in
            Range(m.range(at: 1), in: html).map { (m.range.location, String(html[$0])) }
        }
        marks.sort { $0.0 < $1.0 }
        var docs: [AgendaDoc] = []
        var seen = known
        var top: String?, current: String?
        var markIndex = 0
        for m in linkRx.matches(in: html, range: all) {
            while markIndex < marks.count, marks[markIndex].0 < m.range.location {
                let raw = marks[markIndex].1.replacingOccurrences(of: #"\s*[-–]\s*"#, with: "-", options: .regularExpression)
                if raw.count == 1, raw.first!.isLetter {
                    // A lettered sub-item belongs to the last numbered one.
                    current = top.map { "\($0).\(raw.lowercased())" } ?? raw.uppercased()
                } else {
                    top = raw
                    current = raw
                }
                markIndex += 1
            }
            guard let r = Range(m.range(at: 1), in: html),
                  let url = URL(string: decodeEntities(String(html[r])), relativeTo: base)?.absoluteString,
                  !seen.contains(url) else { continue }
            seen.insert(url)
            // A file named as the agenda or packet is that, wherever it sits
            // on the page; a stray number above it is not its item.
            let file = (URL(string: url)?.lastPathComponent ?? "").lowercased()
            if (file.contains("agenda") || file.contains("packet")) && !file.contains("item") {
                docs.append(AgendaDoc(name: file.contains("packet") ? "Packet" : "Agenda", url: url, item: nil))
                continue
            }
            docs.append(AgendaDoc(name: "Attachment", url: url, item: current))
        }
        return docs
    }

    /// Where a meeting's documents go: its own folder in the save folder,
    /// "2026-11-05 Town of Tiburon - Design Review Board Special Meeting".
    static func meetingFolder(_ meeting: AgendaMeeting, board: String, state: WatcherState) -> URL {
        // Titles often repeat the date ("… - Nov 05, 2026", "…: November 9, 2026").
        let title = meeting.title
            .replacingOccurrences(of: #"[\s:,(-]*(?:\(|\b)(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2},?\s+\d{4}.*$"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"[\s:,(-]*\d{1,2}/\d{1,2}/\d{4}.*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return outputDirectory(for: state).appendingPathComponent(
            sanitizedBaseName("\(meeting.date) \(board) - \(title.isEmpty ? "Meeting" : title)"), isDirectory: true)
    }

    /// The agenda folder a newly arrived recording belongs in: the same
    /// board's meeting on the date in the recording's title (or, without one,
    /// the one that started most recently in the last two days), provided the
    /// folder is still where HearYe made it.
    static func agendaFolder(for title: String, channel: WatchedChannel, state: WatcherState) -> URL? {
        let now = Date()
        let mine = (state.agendas ?? [:]).values.filter {
            $0.board == channel.title && FileManager.default.fileExists(atPath: $0.folder)
        }
        var candidates: [AgendaRecord]
        if let date = isoDate(in: title) {
            candidates = mine.filter { $0.date == date }
        } else {
            let from = dayStamp.string(from: now.addingTimeInterval(-2 * 86_400))
            candidates = mine.filter { $0.date >= from && ($0.start ?? now) <= now.addingTimeInterval(3600) }
        }
        guard !candidates.isEmpty else { return nil }
        // Two bodies the same day: the one whose name shares the most words.
        let words = Set(title.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count > 3 })
        let best = candidates.max { a, b in
            let wa = Set(a.title.lowercased().split { !$0.isLetter }.map(String.init)).intersection(words).count
            let wb = Set(b.title.lowercased().split { !$0.isLetter }.map(String.init)).intersection(words).count
            return wa != wb ? wa < wb : (a.start ?? .distantPast) < (b.start ?? .distantPast)
        }
        return best.map { URL(fileURLWithPath: $0.folder, isDirectory: true) }
    }

    // MARK: Naming recordings

    /// A watched recording's board and date. The date is the title's; else
    /// the day it aired live; else its agenda folder's.
    static func recordingInfo(title: String, source: String, channel: WatchedChannel, aired: Date?,
                              folder: URL?, state: WatcherState) -> RecordingInfo {
        let title = decodeEntities(title)
        var info = RecordingInfo(title: title, board: channel.title, source: source, agendaFolder: folder?.path)
        if let date = RecordingInfo.date(in: title) {
            (info.date, info.dateFrom) = (date, "title")
        } else if let aired {
            (info.date, info.dateFrom) = (dayStamp.string(from: aired), "broadcast")
        } else if let folder, let record = (state.agendas ?? [:]).values.first(where: { $0.folder == folder.path }), !record.date.isEmpty {
            (info.date, info.dateFrom) = (record.date, "agenda folder")
        }
        return info
    }

    /// The same for a pasted link. The board is the watched or ready-made
    /// source it belongs to, else the YouTube channel's name, else unknown.
    static func recordingInfo(for probe: ProbeResult) -> RecordingInfo {
        let state = loadState()
        let link = probe.inputURL.absoluteString
        let title = decodeEntities(probe.title)
        let channel = source(of: probe, state: state)
        var info = RecordingInfo(title: title, board: channel?.title ?? probe.channelName, source: link)
        if let date = RecordingInfo.date(in: title) {
            (info.date, info.dateFrom) = (date, "title")
            // Only with a date in the title: without one the folder is a guess.
            if let channel { info.agendaFolder = agendaFolder(for: title, channel: channel, state: state)?.path }
        } else if let aired = probe.broadcast {
            (info.date, info.dateFrom) = (aired, "broadcast")
        }
        return info
    }

    static func alreadySavedText(_ recording: SavedRecording) -> String {
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US")).month(.wide).day().year()
        return "Already saved on \(recording.savedAt.formatted(style))"
    }

    /// The recording HearYe already made of this link's meeting. Recordings
    /// from before HearYe kept a list are recognized by their old name, but
    /// only when the title is dated: "BOS Meeting" could be any week's.
    static func alreadySaved(_ probe: ProbeResult) -> SavedRecording? {
        if let known = RecordingStore.saved(from: [probe.inputURL.absoluteString, probe.downloadURL.absoluteString]) { return known }
        // The same meeting from another address (a county's podcast file and
        // its web player) has the same date, board and name.
        let info = recordingInfo(for: probe)
        let name = sanitizedBaseName(info.baseName)
        if info.date != nil, info.board != nil, let known = RecordingStore.all().first(where: { $0.name == name }) { return known }
        guard RecordingInfo.date(in: probe.title) != nil else { return nil }
        let folder = outputDirectory()
        for ext in ["m4a", "wav"] {
            let file = folder.appendingPathComponent("\(sanitizedBaseName(probe.title)).\(ext)")
            if let made = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate {
                return SavedRecording(file: file.path, savedAt: made, transcript: .untracked)
            }
        }
        return nil
    }

    private static func source(of probe: ProbeResult, state: WatcherState) -> WatchedChannel? {
        let watched = state.channels
        let all = watched + bundledSources.filter { preset in !watched.contains { $0.channelId == preset.channelId } }
        if let id = LinkKey.youTubeID(in: probe.inputURL) {
            // A playlist names the board on a channel that many boards share.
            return watched.first { $0.sourceKind == "playlist" && state.seen[$0.channelId]?.contains(id) == true }
                ?? all.first { $0.channelId == probe.channelID }
        }
        // Elsewhere, the one source on that site; two would be a guess.
        // Granicus hosts every board of a county, so there the archive (view)
        // has to match too.
        func site(_ url: URL?) -> String? {
            guard let url, let host = url.host?.lowercased() else { return nil }
            guard isGranicusHost(host) else { return host }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "view_id" }?.value.map { "\(host) \($0)" }
        }
        guard let mine = site(probe.inputURL) else { return nil }
        let matching = all.filter { channel in
            [channel.url, channel.feedURL, channel.agendaURL].contains { site($0.flatMap { URL(string: $0) }) == mine }
        }
        return matching.count == 1 ? matching[0] : nil
    }

    // MARK: Saving

    /// Downloads one document into `folder`, named from the server's file
    /// name when it gives a real one. Returns the saved file's name.
    /// Downloads one document into `folder` as "<item> - <the file's own
    /// name>": "CC-1 - Action_Minutes_October_15_2026.pdf", "Agenda - …",
    /// "Packet - …". `added` marks a document found after the agenda was
    /// first saved. Returns the saved file's name.
    static func downloadDocument(_ doc: AgendaDoc, into folder: URL, added: String?) async -> String? {
        guard var url = URL(string: doc.url) else { return nil }
        if acrobatShare(url) {
            guard let file = await acrobatDownloadURL(doc.url) else { return nil }
            url = file
        }
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.setValue(downloaderUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (temp, response) = try? await URLSession.shared.download(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        if let file = googleViewerTarget(http.url) {
            return await downloadDocument(AgendaDoc(name: doc.name, url: file.absoluteString, item: doc.item), into: folder, added: added)
        }
        let mime = (http.mimeType ?? "").lowercased()
        let served = (response.suggestedFilename ?? "").removingPercentEncoding ?? ""
        let ext = mime.contains("pdf") ? "pdf" : mime.contains("html") ? "html"
            : URL(fileURLWithPath: served).pathExtension.nilIfEmpty ?? "pdf"
        // The file's own name, unless the server only gave a script's.
        var original = (served as NSString).deletingPathExtension
        let bare = original.replacingOccurrences(of: #"\.(php|aspx?)$"#, with: "", options: [.regularExpression, .caseInsensitive]).lowercased()
        if bare.isEmpty || ["metaviewer", "historyattachment", "generatedagendaviewer", "agendaviewer", "meeting",
                            "compileddocument", "download", "index", "unknown"].contains(bare) {
            original = ""
        }
        let lower = doc.name.lowercased()
        // An attachment outside any item may still be the agenda's own PDF
        // ("PDF_Agenda.pdf" on Granicus), which only its file name tells.
        let named = doc.name == "Attachment" ? original.lowercased() : lower
        let label = doc.item ?? (named.contains("packet") ? "Packet" : named.contains("agenda") ? "Agenda"
                                 : doc.name == "Attachment" ? "Other" : doc.name)
        var base = original.isEmpty || label == original ? label : "\(label) - \(original)"
        if let added { base += " (added \(added))" }
        base = sanitizedBaseName(base)
        let name = uniqueAudioBaseName(base, extension: ext, in: folder) + ".\(ext)"
        do {
            try FileManager.default.moveItem(at: temp, to: folder.appendingPathComponent(name))
            return name
        } catch {
            return nil
        }
    }

    // MARK: Agenda cycle

    static func runAgendas(_ state: inout WatcherState) async -> [String] {
        // HEARYE_NOW (ISO 8601) lets a test run stand at meeting time.
        let now = ProcessInfo.processInfo.environment["HEARYE_NOW"].flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        let today = dayStamp.string(from: now)
        let earliest = dayStamp.string(from: now.addingTimeInterval(-86_400))
        let latest = dayStamp.string(from: now.addingTimeInterval(45 * 86_400))
        var records = state.agendas ?? [:]
        var lines: [String] = []

        for channel in state.channels {
            guard let source = agendaSource(for: channel) else { continue }
            guard let listed = await fetchAgendaMeetings(source) else {
                lines.append("\(channel.title) agendas: site unavailable")
                continue
            }
            if let index = state.channels.firstIndex(where: { $0.channelId == channel.channelId }) {
                let fresh = newBoards(&state.channels[index], titles: listed.map(\.title))
                if !fresh.isEmpty {
                    await alert(title: "New board at \(channel.title)",
                                body: "\(fresh.joined(separator: ", ")) isn't being followed. Click Boards… beside \(channel.title) in HearYe to add it.")
                }
            }
            let readsPages = !(source.host ?? "").contains("primegov") && !(source.host ?? "").contains("legistar")
            var posted = 0, added = 0
            for var meeting in listed where meeting.date >= earliest && meeting.date <= latest && follows(channel, title: meeting.title) {
                let record = records[meeting.key]
                // The meeting-time read: from half an hour before the start to
                // a day after (all day, when no start time is known).
                func recheckDue(_ start: Date?) -> Bool {
                    if let start { return now >= start.addingTimeInterval(-30 * 60) && now < start.addingTimeInterval(86_400) }
                    return meeting.date == today
                }
                let due = record.map { !$0.rechecked && recheckDue(meeting.start ?? $0.start) } ?? false
                // Only a new agenda or the meeting-time read opens the page,
                // except where the page is the only document list there is.
                if record == nil ? (readsPages || !meeting.docs.isEmpty) : (due || readsPages) {
                    meeting = await withPageDocuments(meeting)
                }
                if record == nil, meeting.docs.isEmpty { continue }  // nothing posted yet

                let folder = meetingFolder(meeting, board: channel.title, state: state)
                var r = record ?? AgendaRecord(board: channel.title, title: meeting.title, start: meeting.start,
                                               folder: folder.path, saved: [], date: meeting.date)
                let have = Set(r.saved)
                let fresh = meeting.docs.filter { !have.contains($0.url) }
                if !fresh.isEmpty {
                    try? FileManager.default.createDirectory(at: URL(fileURLWithPath: r.folder), withIntermediateDirectories: true)
                    let addedNote = record == nil ? nil : addedStamp.string(from: now)
                    var got: [String] = []
                    writeProgress(WatcherProgress(phase: "checking", channel: channel.title, title: meeting.title))
                    for doc in fresh {
                        if let name = await downloadDocument(doc, into: URL(fileURLWithPath: r.folder), added: addedNote) {
                            r.saved.append(doc.url)
                            got.append(name)
                        }
                    }
                    if record == nil, got.isEmpty { continue }  // try again next cycle
                    r.files += got
                    let where_ = displayPath(URL(fileURLWithPath: r.folder))
                    if record == nil {
                        posted += 1
                        await alert(title: "\(channel.title) agenda posted",
                                    body: "\(meeting.title): \(got.count == 1 ? "the agenda is" : "the agenda\(meeting.hasPacket ? ", full packet" : "") and all \(got.count) documents are") in \(where_).")
                    } else if !got.isEmpty {
                        added += got.count
                        await alert(title: "\(got.count) new document\(got.count == 1 ? "" : "s") for \(channel.title)",
                                    body: "\(meeting.title): \(got.joined(separator: ", ")) — in \(where_).")
                    }
                }
                r.start = meeting.start ?? r.start
                // Seen for the first time at or after its start: this read
                // is the meeting-time read.
                if due || (record == nil && recheckDue(r.start) && (r.start.map { now >= $0.addingTimeInterval(-30 * 60) } ?? true)) {
                    r.rechecked = true
                }
                records[meeting.key] = r
            }
            if posted + added > 0 {
                lines.append("\(channel.title) agendas: \(posted) posted, \(added) late documents")
            }
        }

        let cutoff = dayStamp.string(from: now.addingTimeInterval(-30 * 86_400))
        state.agendas = records.filter { $0.value.date >= cutoff }
        return lines
    }
}
