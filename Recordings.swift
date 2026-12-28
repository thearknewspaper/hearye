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
