import Foundation

/// A recording HearYe has saved, and what is known about its transcript. One
/// small file each in the app's support folder, so the window, the watcher and
/// the transcript check (three processes) never overwrite each other's list.
struct SavedRecording: Codable, Identifiable, Equatable {
    enum Transcript: String, Codable {
        case untracked   // nothing to check: MacWhisper isn't in use here
        case waiting     // not in MacWhisper's library yet
        case ready
        case missed      // MacWhisper was open long enough and never took it
        case unfinished  // MacWhisper started it, and a day later isn't done
        case closed      // a day on, MacWhisper hasn't been open to take it
        case unknown     // the library couldn't be read, so nothing is claimed
    }

    var id = UUID().uuidString
    var file: String
    var savedAt: Date
    /// Seconds of audio, when it could be read.
    var duration: Double?
    var transcript: Transcript
    /// How long MacWhisper has been open, and the Mac awake, since it was saved.
    var openSeconds: Double = 0
    /// `LinkKey`s of where it came from: the page and the media behind it.
    var links: [String]?

    var fileURL: URL { URL(fileURLWithPath: file) }
    var name: String { fileURL.deletingPathExtension().lastPathComponent }
}

enum RecordingStore {
    static var directory: URL { MeetingWatcherPaths.stateDirectory.appendingPathComponent("recordings", isDirectory: true) }

    static func save(_ recording: SavedRecording) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(recording) else { return }
        try? data.write(to: directory.appendingPathComponent("\(recording.id).json"), options: .atomic)
    }

    /// Newest first. A file that can't be read is skipped, not deleted.
    static func all() -> [SavedRecording] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(SavedRecording.self, from: Data(contentsOf: $0)) }
            .sorted { $0.savedAt > $1.savedAt }
    }

    /// The latest recording made from any of `links`.
    static func saved(from links: [String]) -> SavedRecording? {
        let keys = Set(links.map(LinkKey.of))
        return all().first { !keys.isDisjoint(with: $0.links ?? []) }
    }

    /// Changes whenever a record is added or rewritten, so the window can tell
    /// cheaply whether to read them again.
    static var stamp: Date? {
        (try? FileManager.default.attributesOfItem(atPath: directory.path))?[.modificationDate] as? Date
    }
}

/// Room on the disk a recording is headed for.
enum DiskSpace {
    /// What has to be free before a download starts. A recording's size isn't
    /// known beforehand: a long meeting's audio is under 1 GB, but some sites
    /// serve only video, which sits beside the audio while it's converted. WAV
    /// is about 0.7 GB an hour on top.
    static func needed(wav: Bool = false) -> Int64 { wav ? 8_000_000_000 : 4_000_000_000 }

    /// Free bytes on `folder`'s disk, counting what macOS would clear for a
    /// download; nil when the disk doesn't say, which never holds anything.
    static func free(at folder: URL) -> Int64? {
        // Tests name a file holding the number, so it can change mid-run.
        if let file = ProcessInfo.processInfo.environment["HEARYE_FREE_BYTES_FILE"] {
            return (try? String(contentsOfFile: file, encoding: .utf8)).flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        var place = folder
        while !FileManager.default.fileExists(atPath: place.path), place.pathComponents.count > 1 { place.deleteLastPathComponent() }
        place.removeAllCachedResourceValues()
        guard let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else { return nil }
        // The first is 0 on disks that don't support it (network, exFAT).
        if let bytes = values.volumeAvailableCapacityForImportantUsage, bytes > 0 { return bytes }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    /// Free bytes when that's too little to start; nil when there's room.
    static func shortage(at folder: URL, wav: Bool = false) -> Int64? {
        guard let free = free(at: folder), free < needed(wav: wav) else { return nil }
        return free
    }

    static func ranOut(_ output: String) -> Bool {
        output.contains("No space left on device") || output.contains("Errno 28")
    }

    static func text(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// What is known about a recording before it's downloaded: enough to name it
/// and to write its details file.
struct RecordingInfo {
    /// The source's own title, untouched.
    var title: String
    var board: String?
    /// yyyy-MM-dd of the meeting; nil when nothing says.
    var date: String?
    /// Where the date came from: "title", "broadcast" or "agenda folder".
    var dateFrom: String?
    /// The page or file the recording came from.
    var source: String
    var agendaFolder: String?

    /// "2026-12-15 City of Belvedere - Planning Commission Meeting", the way
    /// agenda folders are named. Whatever isn't known is left out.
    var baseName: String {
        var name = Self.titleWithoutDate(title)
        if name.isEmpty { name = "Meeting" }
        // "Civilian Oversight Commission Meeting" already says the board.
        if let board, name.range(of: "(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: board))(?![\\p{L}\\p{N}])",
                                 options: [.regularExpression, .caseInsensitive]) == nil {
            name = "\(board) - \(name)"
        }
        return date.map { "\($0) \(name)" } ?? name
    }

    // MARK: Dates in titles

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    /// Month name, ISO, then numeric in U.S. order; the last takes 2- or
    /// 4-digit years.
    private static let patterns = [
        #"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\b"#,
        #"\b(\d{4})-(\d{1,2})-(\d{1,2})\b"#,
        #"(?<![\d/.-])(\d{1,2})[/.-](\d{1,2})[/.-](\d{4}|\d{2})(?![\d/.-]*\d)"#,
    ]

    /// The first real date in a title and where it sits.
    private static func find(in title: String) -> (date: String, range: Range<String.Index>)? {
        for (index, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            for match in regex.matches(in: title, range: NSRange(title.startIndex..., in: title)) {
                let part = (1...3).compactMap { Range(match.range(at: $0), in: title).map { String(title[$0]).lowercased() } }
                guard part.count == 3, let whole = Range(match.range, in: title) else { continue }
                let year, month, day: Int?
                switch index {
                case 0: (year, month, day) = (Int(part[2]), months.firstIndex(of: part[0]).map { $0 + 1 }, Int(part[1]))
                case 1: (year, month, day) = (Int(part[0]), Int(part[1]), Int(part[2]))
                default: (year, month, day) = (Int(part[2]).map { $0 < 100 ? 2000 + $0 : $0 }, Int(part[0]), Int(part[1]))
                }
                guard let year, let month, let day, (1990...2099).contains(year) else { continue }
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: "UTC")!
                let real = DateComponents(calendar: calendar, year: year, month: month, day: day)
                guard real.isValidDate else { continue }
                return (String(format: "%04d-%02d-%02d", year, month, day), whole)
            }
        }
        return nil
    }

    static func date(in title: String) -> String? { find(in: title)?.date }

    /// The title less its date, the weekday before it and the punctuation
    /// that joined them.
    static func titleWithoutDate(_ title: String) -> String {
        var text = title
        if let found = find(in: title) {
            let before = String(title[..<found.range.lowerBound])
                .replacingOccurrences(of: #"(?i)\b(mon|tues|wednes|thurs|fri|satur|sun)day,?\s*$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[\s\-–—:,|(\[]+$"#, with: "", options: .regularExpression)
            let after = String(title[found.range.upperBound...])
                .replacingOccurrences(of: #"^[\s\-–—:,|)\]]+"#, with: "", options: .regularExpression)
            text = before.isEmpty || after.isEmpty ? before + after : "\(before) - \(after)"
        }
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—:,|"))
    }
}

/// The small file beside each recording that says what it is, for matching a
/// transcript to its meeting. JSON, so nothing watching for audio takes it.
struct RecordingDetails: Codable {
    var audio: String
    var title: String
    var board: String?
    var date: String?
    var dateFrom: String?
    var source: String
    var agendaFolder: String?
    var savedAt: Date

    static let suffix = ".details.json"

    static func url(for audio: URL) -> URL {
        audio.deletingLastPathComponent().appendingPathComponent(audio.deletingPathExtension().lastPathComponent + suffix)
    }

    /// Written after the audio is in place, never over a file already there.
    static func write(_ info: RecordingInfo, for audio: URL) {
        let details = RecordingDetails(audio: audio.lastPathComponent, title: info.title, board: info.board, date: info.date,
                                       dateFrom: info.dateFrom, source: info.source, agendaFolder: info.agendaFolder, savedAt: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(details) else { return }
        try? data.write(to: url(for: audio), options: .withoutOverwriting)
    }
}

/// One name for a meeting's recording, however its link is written.
enum LinkKey {
    static func of(_ link: String) -> String {
        guard let url = URL(string: link), let host = url.host?.lowercased() else { return link }
        if let id = youTubeID(in: url) { return "youtube:\(id)" }
        if host == "vimeo.com" || host.hasSuffix(".vimeo.com"),
           let id = url.pathComponents.first(where: { $0.count > 5 && $0.allSatisfy(\.isNumber) }) {
            return "vimeo:\(id)"
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if host == "granicus.com" || host.hasSuffix(".granicus.com") {
            // /player/clip/123, /videos/123/player, MediaPlayer.php?clip_id=123
            let parts = url.pathComponents
            let inPath = parts.firstIndex { $0 == "clip" || $0 == "videos" }.flatMap { $0 + 1 < parts.count ? parts[$0 + 1] : nil }
            if let clip = query.first(where: { $0.name == "clip_id" })?.value ?? inPath, !clip.isEmpty, clip.allSatisfy(\.isNumber) {
                return "granicus:\(host):\(clip)"
            }
        }
        // Anything else is itself, less what doesn't change the page. The
        // query stays: on many sites it's what names the meeting.
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let port = url.port.map { ":\($0)" } ?? ""
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        let kept = query.filter { !$0.name.lowercased().hasPrefix("utm_") }
            .map { "\($0.name)=\($0.value ?? "")" }.sorted().joined(separator: "&")
        return site + port + path + (kept.isEmpty ? "" : "?\(kept)")
    }

    /// The video id in any form of YouTube link.
    static func youTubeID(in url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        var id: String?
        if host == "youtu.be" {
            id = parts.first
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com") || host.hasSuffix("youtube-nocookie.com") {
            if let first = parts.first, ["live", "embed", "shorts", "v"].contains(first) {
                id = parts.dropFirst().first
            } else {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            }
        }
        return id.flatMap { $0.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) == nil ? nil : $0 }
    }
}
