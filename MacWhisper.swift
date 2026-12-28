import AppKit
import AVFoundation
import Foundation
import SQLite3

/// Everything HearYe knows about MacWhisper, learned by reading. Nothing here
/// writes to MacWhisper's library or settings, or hands it a file unless the
/// reporter clicks a button that says so: a recording passed to it on top of
/// its watch folder would be transcribed twice.
enum MacWhisper {
    static let bundleID = "com.goodsnooze.MacWhisper"

    /// Tests stand in for the real app: "running", "closed" or "missing".
    static var pretend: String? { ProcessInfo.processInfo.environment["HEARYE_MACWHISPER"] }

    static var isInstalled: Bool {
        if let pretend { return pretend != "missing" }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    /// Asked of the process table, because NSRunningApplication's list goes
    /// stale in a process with no run loop, such as the transcript check.
    static var isRunning: Bool {
        if let pretend { return pretend == "running" }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-x", "MacWhisper"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    // MARK: Library

    enum Lookup: Equatable {
        case ready
        case working                          // it has the file but isn't done
        case absent(othersInProgress: Bool)
        /// Locked, missing, or a layout this version doesn't know. Never read
        /// as "not there".
        case unavailable(String)
    }

    static var libraryURL: URL {
        MeetingWatcherPaths.homeDirectory.appendingPathComponent("Library/Application Support/MacWhisper/Database/main.sqlite")
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Looks for `file` among the transcripts begun since it was saved. The
    /// date matters: many boards reuse one title for every meeting.
    static func lookup(_ file: URL, savedAt: Date, now: Date = Date()) -> Lookup {
        let path = libraryURL.path
        guard FileManager.default.fileExists(atPath: path) else { return .unavailable("no library") }
        // With MacWhisper open its latest work is in the -wal file, read here
        // through a shared-memory index that is itself opened read-only. A
        // write-ahead library with no -wal is closed and whole; "immutable"
        // stops SQLite making one in MacWhisper's folder. It also ignores
        // locks, so it's used only then (byte 18 of the header is 2).
        let wal = (try? FileManager.default.attributesOfItem(atPath: path + "-wal"))?[.size] as? Int ?? 0
        let header = (try? FileHandle(forReadingFrom: libraryURL))?.readData(ofLength: 20) ?? Data()
        let closed = wal == 0 && header.count == 20 && header[18] == 2
        let uri = libraryURL.absoluteString + (closed ? "?mode=ro&immutable=1" : "?mode=ro&readonly_shm=1")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            return .unavailable("can't open the library")
        }
        sqlite3_busy_timeout(db, 2000)

        /// nil = the query failed (locked, damaged, unknown layout).
        func rows(_ sql: String, _ bind: String? = nil) -> [[String?]]? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            if let bind {
                sqlite3_bind_text(statement, 1, bind, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            var out: [[String?]] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    out.append((0..<sqlite3_column_count(statement)).map { column in
                        sqlite3_column_text(statement, column).map { String(cString: $0) }
                    })
                case SQLITE_DONE: return out
                default: return nil
                }
            }
        }

        guard let columns = rows("PRAGMA table_info(session)") else { return .unavailable("the library is busy") }
        let needed: Set<String> = ["originalFilename", "originalExtension", "dateCreated", "transcriptionDidSucceed", "dateDeleted"]
        guard needed.isSubset(of: Set(columns.compactMap { $0.count > 1 ? $0[1] : nil })) else {
            return .unavailable("the library's layout has changed")
        }
        guard let newest = rows("SELECT typeof(dateCreated), dateCreated FROM session ORDER BY rowid DESC LIMIT 1") else {
            return .unavailable("the library is busy")
        }
        if let row = newest.first, row[0] != "text" || row[1].flatMap({ stamp.date(from: $0) }) == nil {
            return .unavailable("the library's dates have changed form")
        }
        // Two minutes' slack: the file lands just before HearYe notes the time.
        guard let sessions = rows("""
            SELECT originalFilename, originalExtension, transcriptionDidSucceed, dateDeleted IS NOT NULL, dateCreated
            FROM session WHERE dateCreated >= ?1 ORDER BY dateCreated DESC
            """, stamp.string(from: savedAt.addingTimeInterval(-120))) else { return .unavailable("the library is busy") }

        let name = key(file.deletingPathExtension().lastPathComponent), ext = key(file.pathExtension)
        var started = false, others = false
        for row in sessions {
            let done = row[2] == "1", deleted = row[3] == "1"
            // Some layouts keep the extension on the name; accept either.
            let found = row[0].map(key) ?? ""
            let mine = (found == name && (row[1] == nil || row[1].map(key) == ext)) || found == "\(name).\(ext)"
            if mine {
                if done { return .ready }
                if !deleted { started = true }
            } else if !done, !deleted, let begun = row[4].flatMap({ stamp.date(from: $0) }), now.timeIntervalSince(begun) < 3 * 3600 {
                others = true   // busy with something else, so this may be queued
            }
        }
        return started ? .working : .absent(othersInProgress: others)
    }

    // MARK: Deciding

    private static let day = 86_400.0

    /// How long MacWhisper gets, while open, before an absent recording counts
    /// as missed: half an hour, plus half the recording's own length. It
    /// lists a file as soon as it starts on it, and even its slow runs took
    /// under half the audio's length.
    static func patience(for duration: Double?) -> Double {
        if let test = ProcessInfo.processInfo.environment["HEARYE_PATIENCE"].flatMap(Double.init) { return test }
        return 1800 + (duration ?? 3 * 3600) / 2
    }

    /// The recording's next state. Only `.absent`, with MacWhisper open the
    /// whole allowance and nothing else in its queue, is ever called missed.
    static func verdict(for r: SavedRecording, lookup: Lookup, running: Bool, fileExists: Bool, now: Date) -> SavedRecording.Transcript {
        let age = now.timeIntervalSince(r.savedAt)
        switch lookup {
        case .ready:
            return .ready
        case .working:
            return age > day ? .unfinished : r.transcript
        case .unavailable:
            return age > day && r.transcript == .waiting ? .unknown : r.transcript
        case .absent(let othersInProgress):
            guard fileExists else { return r.transcript == .waiting && age > day ? .unknown : r.transcript }
            let limit = patience(for: r.duration) + (othersInProgress ? 12 * 3600 : 0)
            if running, r.openSeconds >= limit { return .missed }
            if !running, age > day, r.transcript == .waiting { return .closed }
            return r.transcript
        }
    }

    /// Settled ones are looked at for another day, in case the reporter
    /// opened the file by hand.
    static func needsChecking(_ r: SavedRecording, now: Date = Date()) -> Bool {
        switch r.transcript {
        case .waiting: return true
        case .missed, .closed, .unfinished: return now.timeIntervalSince(r.savedAt) < 3 * day
        case .untracked, .ready, .unknown: return false
        }
    }

    // MARK: The check

    /// `HearYe --transcript-check`: looks for each waiting recording once a
    /// minute until all are settled, then exits. One at a time per edition.
    static func runChecks(alert: (_ title: String, _ body: String, _ missedFile: String?) async -> Void) async {
        try? FileManager.default.createDirectory(at: RecordingStore.directory, withIntermediateDirectories: true)
        let lock = open(MeetingWatcherPaths.stateDirectory.appendingPathComponent("transcript-check.lock").path, O_CREAT | O_RDWR, 0o644)
        guard lock >= 0 else { return }
        defer { close(lock) }
        // Another check may be on the point of finishing, having not seen the
        // recording this one was started for; wait it out before leaving.
        var held = false
        for _ in 0..<10 where !held {
            held = flock(lock, LOCK_EX | LOCK_NB) == 0
            if !held { try? await Task.sleep(for: .seconds(1)) }
        }
        guard held else { return }

        let interval = ProcessInfo.processInfo.environment["HEARYE_CHECK_SECONDS"].flatMap(Double.init) ?? 60
        // systemUptime stands still while the Mac sleeps, as MacWhisper does.
        var last = ProcessInfo.processInfo.systemUptime
        while true {
            let waiting = RecordingStore.all().filter { needsChecking($0) }
            if waiting.isEmpty { return }
            let running = isRunning
            let uptime = ProcessInfo.processInfo.systemUptime
            let elapsed = min(uptime - last, interval * 2)
            last = uptime
            for var recording in waiting {
                if running, uptime > 0 { recording.openSeconds += elapsed }
                let found = lookup(recording.fileURL, savedAt: recording.savedAt)
                let next = verdict(for: recording, lookup: found, running: running,
                                   fileExists: FileManager.default.fileExists(atPath: recording.file), now: Date())
                let changed = next != recording.transcript
                recording.transcript = next
                RecordingStore.save(recording)
                guard changed else { continue }
                switch next {
                case .ready:
                    await alert("Transcript ready", "\(recording.name) is in MacWhisper.", nil)
                case .missed:
                    await alert("MacWhisper missed this", "\(recording.name) isn't in MacWhisper's library, though MacWhisper has been open. Open it there to transcribe it.", recording.file)
                case .closed:
                    await alert("No transcript yet", "\(recording.name) was saved a day ago, and MacWhisper is closed. It skips recordings that arrive while it's closed, so this one may need opening by hand.", recording.file)
                case .unfinished:
                    await alert("MacWhisper hasn't finished", "MacWhisper started on \(recording.name) but has no finished transcript a day later. Look for it in MacWhisper.", nil)
                case .waiting, .untracked, .unknown:
                    break
                }
            }
            try? await Task.sleep(for: .seconds(interval))
        }
    }

    /// Starts the check as a process of its own, in its own session: launchd
    /// ends whatever is left in the watcher's group when the watcher exits,
    /// and a transcript can take longer than either it or the window lasts.
    static func startChecksIfNeeded() {
        guard let executable = Bundle.main.executablePath,
              RecordingStore.all().contains(where: { needsChecking($0) }) else { return }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // This may run on a worker thread, whose blocked signals the child
        // would inherit, and then ignore a logout's request to quit.
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // Test runs print their alerts, so they keep the caller's output.
        if ProcessInfo.processInfo.environment["HEARYE_PRINT_ALERTS"] == nil {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        } else {
            posix_spawn_file_actions_addinherit_np(&actions, 1)
            posix_spawn_file_actions_addinherit_np(&actions, 2)
        }
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup("--transcript-check"), nil]
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        posix_spawn(&pid, executable, &actions, &attributes, &arguments, environ)
    }

    /// Notes a finished recording and starts watching for its transcript.
    static func track(_ file: URL, links: [String]) {
        let follow = follows(file)
        var recording = SavedRecording(file: file.path, savedAt: Date(), transcript: follow ? .waiting : .untracked, links: links.map(LinkKey.of))
        if let audio = try? AVAudioFile(forReading: file), audio.fileFormat.sampleRate > 0 {
            recording.duration = Double(audio.length) / audio.fileFormat.sampleRate
        }
        RecordingStore.save(recording)
        if follow { startChecksIfNeeded() }
    }

    /// The "Open in MacWhisper" button. Looks once more first, so a transcript
    /// that arrived after the alert isn't made twice. Returns what to tell the
    /// reporter when the file wasn't opened.
    static func openByRequest(_ path: String) -> String? {
        let file = URL(fileURLWithPath: path)
        let name = file.deletingPathExtension().lastPathComponent
        if let saved = RecordingStore.all().first(where: { $0.file == path })?.savedAt {
            switch lookup(file, savedAt: saved) {
            case .ready: return "\(name) already has a transcript in MacWhisper, so HearYe didn't open it again."
            case .working: return "MacWhisper is already working on \(name), so HearYe didn't open it again."
            default: break
            }
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return "\(name) isn't where HearYe saved it. If you moved it, open it in MacWhisper from its new place."
        }
        if pretend != nil { print("OPEN: \(path)"); return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-b", bundleID, path]
        guard (try? task.run()) != nil else { return "HearYe couldn't open MacWhisper." }
        task.waitUntilExit()
        return task.terminationStatus == 0 ? nil : "HearYe couldn't open MacWhisper."
    }
}

// MARK: - Setup check

extension MacWhisper {
    /// One thing the setup check found.
    struct SetupNote: Equatable {
        enum Level { case good, fix, unconfirmed }
        let level: Level
        let text: String
    }

    /// MacWhisper's own settings, read-only; nil when there are none to read.
    static func settings() -> [String: Any]? {
        if ProcessInfo.processInfo.environment["HEARYE_HOME"] != nil {
            let file = MeetingWatcherPaths.homeDirectory.appendingPathComponent("Library/Preferences/\(bundleID).plist")
            guard let data = try? Data(contentsOf: file) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        }
        return UserDefaults.standard.persistentDomain(forName: bundleID)
    }

    private struct WatchedFolder { let path: String; let isOn: Bool }

    /// nil when the setting is in a form this version doesn't know. No
    /// setting at all means no folders were ever added.
    private static func watchedFolders(_ settings: [String: Any]) -> [WatchedFolder]? {
        guard let raw = settings["watchedFolders"] else { return [] }
        guard let list = raw as? [Any] else { return nil }
        var out: [WatchedFolder] = []
        for item in list {
            // Each is a JSON string: {"path": …, "isEnabled": …, …}.
            guard let text = item as? String,
                  let folder = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  let path = folder["path"] as? String, let isOn = folder["isEnabled"] as? Bool else { return nil }
            out.append(WatchedFolder(path: path, isOn: isOn))
        }
        return out
    }

    private static func parts(_ path: String) -> [String] {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.pathComponents
            .map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// Whether a switched-on watched folder holds the save folder or is it.
    static func watches(_ folder: URL) -> Bool {
        guard isInstalled, let settings = settings(), let folders = watchedFolders(settings) else { return false }
        let mine = parts(folder.path)
        return folders.contains { $0.isOn && mine.starts(with: parts($0.path)) }
    }

    /// What stands between a saved recording and its transcript, in plain
    /// words. `subfolders`: recordings can land in a meeting's own folder.
    static func setupNotes(saveFolder: URL, subfolders: Bool, opensInMacWhisper: Bool) -> [SetupNote] {
        guard isInstalled else {
            return [SetupNote(level: .fix, text: "MacWhisper isn't installed on this Mac, so recordings won't be transcribed on their own.")]
        }
        let place = "“\(saveFolder.lastPathComponent)”"
        guard let settings = settings(), let folders = watchedFolders(settings) else {
            return [SetupNote(level: .unconfirmed, text: "HearYe couldn't read MacWhisper's settings. In MacWhisper ▸ Settings ▸ Watched Folders, check that \(place) is listed and that Folder Depth is at least 1 layer deep.")]
        }
        let mine = parts(saveFolder.path)
        let covering = folders.filter { mine.starts(with: parts($0.path)) }
        guard let best = covering.filter(\.isOn).max(by: { parts($0.path).count < parts($1.path).count }) else {
            if opensInMacWhisper {
                return [SetupNote(level: .good, text: "MacWhisper isn't watching \(place), but HearYe opens each recording in it.")]
            }
            return [SetupNote(level: .fix, text: covering.isEmpty
                ? "MacWhisper isn't watching HearYe's save folder. In MacWhisper ▸ Settings ▸ Watched Folders, add \(place)."
                : "MacWhisper has HearYe's save folder on its list, but switched off. In MacWhisper ▸ Settings ▸ Watched Folders, turn on \(place).")]
        }

        var notes: [SetupNote] = []
        // How many levels below the watched folder a recording can be.
        let needed = mine.count - parts(best.path).count + (subfolders ? 1 : 0)
        if needed > 0 {
            let raw = settings["watchFolderSubfolderDepth"]
            // MacWhisper saves nothing until this is changed, and shows "No Subfolders".
            let depth = raw == nil ? 0 : (raw as? Int) ?? (raw as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))) }
            let why = subfolders ? "HearYe puts a recording in its meeting's agenda folder when there is one, and MacWhisper would miss it there."
                                 : "HearYe's save folder is inside a folder MacWhisper watches."
            if let depth, depth >= needed {
                // Covered.
            } else if let depth, depth >= 0 {
                notes.append(SetupNote(level: .fix, text: "MacWhisper looks set to \(depth == 0 ? "skip subfolders" : "watch too few layers of subfolders"). \(why) In MacWhisper ▸ Settings ▸ Watched Folders, set Folder Depth to \(needed) \(needed == 1 ? "layer" : "layers") deep."))
            } else {
                notes.append(SetupNote(level: .unconfirmed, text: "HearYe couldn't confirm whether MacWhisper watches subfolders. \(why) In MacWhisper ▸ Settings ▸ Watched Folders, check that Folder Depth is at least \(needed) \(needed == 1 ? "layer" : "layers") deep."))
            }
        }
        if settings["automaticallyTranscribeWatchFolder"] as? Bool == false {
            notes.append(SetupNote(level: .fix, text: "MacWhisper sees new files but waits for you to start them. Turn on its setting to transcribe watched folders automatically."))
        }
        if savesNoHistory(settings) {
            notes.append(SetupNote(level: .fix, text: "MacWhisper isn't saving watched-folder transcripts to its history, so HearYe can't tell you when one is ready."))
        }
        if opensInMacWhisper {
            notes.append(SetupNote(level: .fix, text: "HearYe also opens each recording in MacWhisper, so each could be transcribed twice. Click Don't Open above."))
        }
        let confirmed = "MacWhisper is watching \(place)\(needed > 0 && notes.isEmpty ? " and its subfolders" : "")."
        return [SetupNote(level: .good, text: confirmed)] + notes
    }

    private static func savesNoHistory(_ settings: [String: Any]) -> Bool {
        settings["watchFolderSaveTranscriptionsToHistory"] as? Bool == false
    }

    /// Whether a transcript can be looked for. The Ark's setup is MacWhisper;
    /// elsewhere, only where it has been pointed at the save folder, so a
    /// newsroom that uses it by hand isn't told it "missed" anything.
    static func follows(_ file: URL) -> Bool {
        guard isInstalled, !(settings().map(savesNoHistory) ?? false) else { return false }
        return !AppIdentity.isPublic || watches(file.deletingLastPathComponent())
    }
}
