import Foundation

/// Persists recordings as one JSON file each under Application Support, plus a
/// lightweight `library.json` index for instant list rendering and a
/// `schedules.json` for saved schedules.
///
/// Layout:
/// ```
/// ~/Library/Application Support/Tattletail/
///   Recordings/<uuid>.json
///   library.json
///   schedules.json
/// ```
final class RecordingStore: @unchecked Sendable {
    private let fileManager: FileManager
    // These are `internal` (not `private`) so the paid-only `RecordingStore+Paid`
    // extension (history/folders persistence, a separate file excluded from the
    // free build) can reuse them. Everything else stays private.
    let rootURL: URL
    let queue = DispatchQueue(label: "com.soahk.Tattletail.store")

    let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    var recordingsURL: URL { rootURL.appendingPathComponent("Recordings", isDirectory: true) }
    private var libraryIndexURL: URL { rootURL.appendingPathComponent("library.json") }
    private var schedulesURL: URL { rootURL.appendingPathComponent("schedules.json") }

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.rootURL = appSupport.appendingPathComponent("Tattletail", isDirectory: true)
        }
        try? fileManager.createDirectory(at: recordingsURL, withIntermediateDirectories: true)
        // Recordings can contain typed text (keystrokes). Keep the store
        // owner-only and out of backups so it isn't casually readable or copied.
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.rootURL.path)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recordingsURL.path)
        excludeFromBackup(self.rootURL)
    }

    /// Restrict a written file to owner read/write only (0600). `internal` so the
    /// paid-only `RecordingStore+Paid` extension can reuse it.
    func lockDown(_ url: URL) {
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Keep the store out of Time Machine / iCloud backups.
    private func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: - Recordings

    /// - Parameter touch: when true (default), stamps `updatedAt = now` and
    ///   recomputes cached metadata. Pass false for changes that shouldn't count
    ///   as an edit (e.g. bumping the run counter) so the library doesn't reorder.
    func save(_ recording: Recording, touch: Bool = true) throws {
        var toSave = recording
        if touch { toSave.touch() }
        try queue.sync { try saveLocked(toSave) }
    }

    /// Save without making the caller wait: encoding and writing a long recording
    /// takes long enough to freeze the UI on a slow Mac. Every read and write goes
    /// through `queue`, so anything after this call sees the saved version. Rapid
    /// edits to one recording collapse into a single write of the latest. Pass a
    /// recording already `touch()`ed if this counts as an edit. Call `flush()`
    /// before quitting.
    func saveInBackground(_ recording: Recording, onError: @escaping @MainActor (Error) -> Void) {
        pendingLock.lock()
        let alreadyQueued = pendingSaves.updateValue(recording, forKey: recording.id) != nil
        pendingLock.unlock()
        guard !alreadyQueued else { return }
        queue.async {
            self.pendingLock.lock()
            let latest = self.pendingSaves.removeValue(forKey: recording.id)
            self.pendingLock.unlock()
            guard let latest else { return }
            do { try self.saveLocked(latest) } catch { Task { @MainActor in onError(error) } }
        }
    }
    private let pendingLock = NSLock()
    private var pendingSaves: [UUID: Recording] = [:]

    /// Wait for background writes to land.
    func flush() { queue.sync {} }

    /// Must be called on `queue`.
    private func saveLocked(_ recording: Recording) throws {
        let data = try encoder.encode(recording)
        let url = fileURL(for: recording.id)
        // Recreate the folder if it was removed while running, rather than fail.
        try fileManager.createDirectory(at: recordingsURL, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        lockDown(url)
        try updateIndexLocked { index in
            index.removeAll { $0.id == recording.id }
            index.append(recording.summary)
        }
        if autosavedID == recording.id { removeAutosaveLocked() }
    }

    func load(id: UUID) throws -> Recording {
        try queue.sync {
            let data = try Data(contentsOf: fileURL(for: id))
            return try decoder.decode(Recording.self, from: data).migrated()
        }
    }

    // MARK: - Crash recovery

    /// The recording in progress, rewritten every few seconds, so a crash or power
    /// loss costs seconds instead of the whole session.
    private var recoveryURL: URL { rootURL.appendingPathComponent("recovery.json") }

    /// The recording in `recovery.json`, if this session wrote it. Once that
    /// recording is saved or deleted the file is removed, so it can't come back at
    /// the next launch. Only touched on `queue`.
    private var autosavedID: UUID?

    /// `completion` gets how long the write took, so the caller can pace itself.
    func autosave(_ recording: Recording, completion: (@MainActor (TimeInterval) -> Void)? = nil) {
        queue.async {
            let start = Date()
            if let data = try? self.encoder.encode(recording),
               (try? data.write(to: self.recoveryURL, options: .atomic)) != nil {
                self.lockDown(self.recoveryURL)
                self.autosavedID = recording.id
            }
            let elapsed = Date().timeIntervalSince(start)
            if let completion { Task { @MainActor in completion(elapsed) } }
        }
    }

    func clearAutosave() { queue.async { self.removeAutosaveLocked() } }

    private func removeAutosaveLocked() {
        try? fileManager.removeItem(at: recoveryURL)
        autosavedID = nil
    }

    /// If the last session ended mid-recording, put what was captured into the
    /// library and return it. The autosave is only deleted once that has worked.
    func recoverAutosave() -> Recording? {
        queue.sync {
            guard let data = try? Data(contentsOf: recoveryURL),
                  var recording = try? decoder.decode(Recording.self, from: data) else { return nil }
            let prefix = "Recovered – "
            let url = fileURL(for: recording.id)
            var needsSaving = !fileManager.fileExists(atPath: url.path)
            // A second copy of the app may have recovered an early part of this
            // recording while the first was still going. Replace that, but never
            // a version the user saved.
            if !needsSaving, let data = try? Data(contentsOf: url),
               let existing = try? decoder.decode(Recording.self, from: data) {
                needsSaving = existing.name.hasPrefix(prefix) && existing.events.count < recording.events.count
            }
            if needsSaving {
                recording.name = prefix + recording.name
                guard (try? saveLocked(recording)) != nil else { return nil }
            }
            removeAutosaveLocked()
            return recording
        }
    }

    func delete(id: UUID) throws {
        try queue.sync {
            let url = fileURL(for: id)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
            if autosavedID == id { removeAutosaveLocked() }
            try updateIndexLocked { index in
                index.removeAll { $0.id == id }
            }
        }
    }

    func duplicate(id: UUID) throws -> Recording {
        let original = try load(id: id)
        var copy = Recording(name: original.name + " copy", events: original.events)
        copy.playbackOptions = original.playbackOptions
        copy.folderID = original.folderID
        copy.touch()
        try save(copy)
        return copy
    }

    /// Fast listing from the index; falls back to rebuilding by scanning the
    /// Recordings folder if the index is missing or unreadable.
    func listSummaries() -> [RecordingSummary] {
        queue.sync {
            if let data = try? Data(contentsOf: libraryIndexURL),
               let index = try? decoder.decode([RecordingSummary].self, from: data) {
                return index.sorted { $0.updatedAt > $1.updatedAt }
            }
            let rebuilt = rebuildIndexLocked()
            return rebuilt.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// Rebuild the index if it has drifted from the Recordings folder — e.g. a
    /// crash between writing a recording file and updating library.json left a
    /// recording invisible (or a stale entry behind). Cheap: it compares ids from
    /// filenames (no decode) and only rebuilds on a mismatch.
    func reconcileIndexIfNeeded() {
        queue.sync {
            let folderIDs = recordingFileIDsLocked()
            var indexIDs: Set<UUID> = []
            if let data = try? Data(contentsOf: libraryIndexURL),
               let index = try? decoder.decode([RecordingSummary].self, from: data) {
                indexIDs = Set(index.map(\.id))
            }
            if folderIDs != indexIDs {
                _ = rebuildIndexLocked()
            }
        }
    }

    /// Ids of the recording files on disk, from their `<uuid>.json` names (no
    /// decode). Must be called on `queue`.
    private func recordingFileIDsLocked() -> Set<UUID> {
        guard let files = try? fileManager.contentsOfDirectory(
            at: recordingsURL, includingPropertiesForKeys: nil
        ) else { return [] }
        var ids: Set<UUID> = []
        for url in files where url.pathExtension == "json" {
            if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) {
                ids.insert(id)
            }
        }
        return ids
    }

    // MARK: - Schedules

    func saveSchedules(_ schedules: [Schedule]) throws {
        let data = try encoder.encode(schedules)
        try queue.sync {
            try data.write(to: schedulesURL, options: .atomic)
            lockDown(schedulesURL)
        }
    }

    func loadSchedules() -> [Schedule] {
        queue.sync {
            guard let data = try? Data(contentsOf: schedulesURL),
                  let schedules = try? decoder.decode([Schedule].self, from: data) else {
                return []
            }
            return schedules
        }
    }

    // Run history and folders persistence live in the paid-only
    // `RecordingStore+Paid` extension (excluded from the free build). Schedules
    // persistence stays above — scheduling is a free feature.

    // MARK: - Private

    private func fileURL(for id: UUID) -> URL {
        recordingsURL.appendingPathComponent("\(id.uuidString).json")
    }

    /// Must be called on `queue`.
    private func updateIndexLocked(_ mutate: (inout [RecordingSummary]) -> Void) throws {
        var index: [RecordingSummary] = []
        if let data = try? Data(contentsOf: libraryIndexURL),
           let existing = try? decoder.decode([RecordingSummary].self, from: data) {
            index = existing
        }
        mutate(&index)
        let data = try encoder.encode(index)
        try data.write(to: libraryIndexURL, options: .atomic)
        lockDown(libraryIndexURL)
    }

    /// Must be called on `queue`.
    private func rebuildIndexLocked() -> [RecordingSummary] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: recordingsURL, includingPropertiesForKeys: nil
        ) else { return [] }

        var summaries: [RecordingSummary] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let recording = try? decoder.decode(Recording.self, from: data) {
                summaries.append(recording.summary)
            }
        }
        if let data = try? encoder.encode(summaries) {
            try? data.write(to: libraryIndexURL, options: .atomic)
            lockDown(libraryIndexURL)
        }
        return summaries
    }
}
