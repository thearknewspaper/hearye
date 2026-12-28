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
