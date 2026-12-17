import Foundation
import SwiftData

@MainActor
enum ObsidianTodoSyncService {
    static func refreshAllTodos(
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        guard AppPreferences.prepTodoStorage(in: userDefaults) == .obsidian else { return }
        let start = ContinuousClock.now
        try bootstrapLegacyGenericTodos(in: modelContext, userDefaults: userDefaults, fileManager: fileManager)
        // One fetch for the whole refresh: upserts look rows up by id here
        // instead of fetching every TodoItem per task.
        let index = try TodoIndex(modelContext)
        var meetingsVisited = 0
        // One line per run, also when a meeting failed, so a slow refresh can
        // be measured. The counts only observe what the sync already does.
        defer {
            let counts = index.counts
            Log.persistence.notice(
                """
                Todo sync took \(elapsedMilliseconds(since: start), privacy: .public) ms: \
                \(meetingsVisited, privacy: .public) meeting(s), \
                \(counts.noteFilesRead, privacy: .public) note file(s) read, \
                \(counts.inserted, privacy: .public) inserted, \
                \(counts.updated, privacy: .public) updated, \
                \(counts.deleted, privacy: .public) deleted
                """
            )
        }
        try syncGenericTodos(in: modelContext, index: index, userDefaults: userDefaults, fileManager: fileManager)

        // One unreadable or unwritable meeting file must not stop the others
        // from syncing: log it, carry on, and report the first failure at the end.
        var firstError: Error?
        do {
            for meeting in try modelContext.fetch(meetingsToSync()) {
                meetingsVisited += 1
                do {
                    try refreshTodos(for: meeting, in: modelContext, index: index, userDefaults: userDefaults, fileManager: fileManager)
                } catch {
                    Log.persistence.error(
                        "Todo sync failed for meeting \(meeting.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                    firstError = firstError ?? error
                }
            }
        } catch {
            firstError = firstError ?? error
        }
        // One save for the whole refresh, also when a meeting failed, so the
        // others persist. An unchanged vault leaves nothing to save.
        try saveIfChanged(modelContext)
        if let firstError { throw firstError }
    }

    /// Every meeting. `propertiesToFetch` names the stored properties the sync
    /// reads: `id` (row matching, logging), `title` and `date` (the note file
    /// names, `ObsidianMeetingFiles.meetingFiles`). This is a request the
    /// framework currently ignores: on macOS 27.2 SwiftData was observed to
    /// select every column regardless, transcript, summary and speaker data
    /// included. It is kept because it is harmless and the results are
    /// identical.
    private static func meetingsToSync() -> FetchDescriptor<Meeting> {
        var descriptor = FetchDescriptor<Meeting>()
        descriptor.propertiesToFetch = [\.id, \.title, \.date]
        return descriptor
    }

    private static func saveIfChanged(_ modelContext: ModelContext) throws {
        guard modelContext.hasChanges else { return }
        try modelContext.save()
    }

    static func refreshTodos(
        for meeting: Meeting,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        guard AppPreferences.prepTodoStorage(in: userDefaults) == .obsidian else { return }
        try refreshTodos(
            for: meeting,
            in: modelContext,
            index: TodoIndex(modelContext),
            userDefaults: userDefaults,
            fileManager: fileManager
        )
        try saveIfChanged(modelContext)
    }

    /// Syncs one meeting's note files into `modelContext` without saving;
    /// the caller saves.
    private static func refreshTodos(
        for meeting: Meeting,
        in modelContext: ModelContext,
        index: TodoIndex,
        userDefaults: UserDefaults,
        fileManager: FileManager
    ) throws {
        guard let files = ObsidianMeetingFiles.meetingFiles(for: meeting, userDefaults: userDefaults, fileManager: fileManager) else {
            return
        }

        // No directory is created here: reading needs none, and every write
        // below creates the directory it writes into.
        try bootstrapLegacyMeetingTodos(
            for: meeting,
            files: files,
            in: modelContext,
            fileManager: fileManager
        )

        let (syncedTasks, scannedPaths) = try syncMeetingFiles(
            files,
            meeting: meeting,
            in: modelContext,
            index: index,
            fileManager: fileManager
        )
        // Every existing, non-empty note file was scanned, also one with no
        // task lines left, so its rows go; a file that is missing, vanished
        // mid-read or 0 bytes keeps its rows.
        removeMissingMeetingRows(
            for: meeting,
            sourcePaths: scannedPaths,
            importedIDs: Set(syncedTasks.map(\.id)),
            in: modelContext,
            index: index
        )
    }

    static func createGenericTodo(
        text: String,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if AppPreferences.prepTodoStorage(in: userDefaults) == .local {
            let todo = TodoItem(text: trimmed, isCompleted: false, sourceFilePath: nil, meeting: nil)
            modelContext.insert(todo)
            try modelContext.save()
            return
        }

        let genericURL = try genericTodosURL(userDefaults: userDefaults)
        try ensureParentDirectory(for: genericURL, fileManager: fileManager)

        var document = try loadGenericDocument(from: genericURL)
        let task = ObsidianTodoMarkdown.TaskLine(id: UUID(), text: trimmed, isCompleted: false)
        document.openTasks.append(task)
        try write(document: document, to: genericURL)

        insertTodo(task, meeting: nil, sourceFilePath: genericURL.path, in: modelContext)
        try modelContext.save()
    }

    static func createMeetingTodo(
        text: String,
        meeting: Meeting,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if AppPreferences.prepTodoStorage(in: userDefaults) == .local {
            let todo = TodoItem(text: trimmed, isCompleted: false, sourceFilePath: nil, meeting: meeting)
            modelContext.insert(todo)
            try modelContext.save()
            return
        }

        guard let files = ObsidianMeetingFiles.meetingFiles(for: meeting, userDefaults: userDefaults, fileManager: fileManager) else {
            return
        }

        try ensureParentDirectory(for: files.canonicalTodoWriteURL, fileManager: fileManager)
        let markdown = try readMarkdownIfPresent(at: files.canonicalTodoWriteURL, fileManager: fileManager)
        let task = ObsidianTodoMarkdown.TaskLine(id: UUID(), text: trimmed, isCompleted: false)

        let updatedMarkdown = ObsidianTodoMarkdown.appendingTask(markdown, task)
        try updatedMarkdown.write(to: files.canonicalTodoWriteURL, atomically: true, encoding: .utf8)

        insertTodo(task, meeting: meeting, sourceFilePath: files.canonicalTodoWriteURL.path, in: modelContext)
        try modelContext.save()
    }

    /// Writes an accepted meeting to-do to the vault: with Obsidian storage
    /// and resolvable meeting files, its line (text plus the ` — owner 📅 due
    /// [time]` suffix) is appended to `canonicalTodoWriteURL` — once; a line
    /// already carrying its id is not repeated — and `sourceFilePath` is set.
    /// Local storage, no vault or no meeting: nothing happens. Does not change
    /// the status and does not save; `TodoReviewService.accept` does both.
    static func writeAcceptedMeetingTodo(
        _ todo: TodoItem,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        guard AppPreferences.prepTodoStorage(in: userDefaults) == .obsidian,
              let meeting = todo.meeting,
              let files = ObsidianMeetingFiles.meetingFiles(for: meeting, userDefaults: userDefaults, fileManager: fileManager)
        else { return }

        let url = files.canonicalTodoWriteURL
        try ensureParentDirectory(for: url, fileManager: fileManager)
        let markdown = try readMarkdownIfPresent(at: url, fileManager: fileManager)
        let alreadyWritten = ObsidianTodoMarkdown.parseMeetingActionItems(markdown).contains { $0.id == todo.id }
        if !alreadyWritten {
            let updated = ObsidianTodoMarkdown.appendingTask(markdown, ObsidianTodoMarkdown.taskLine(for: todo))
            try updated.write(to: url, atomically: true, encoding: .utf8)
        }
        todo.sourceFilePath = url.path
    }

    static func setCompleted(
        _ isCompleted: Bool,
        for todo: TodoItem,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        // Proposed and rejected to-dos are not to-dos yet: never completed.
        guard todo.status == .accepted else { return }
        if AppPreferences.prepTodoStorage(in: userDefaults) == .local {
            todo.isCompleted = isCompleted
            try modelContext.save()
            return
        }
        guard let sourceFilePath = todo.sourceFilePath else { return }
        let sourceURL = URL(fileURLWithPath: sourceFilePath)

        if todo.meeting == nil {
            var document = try loadGenericDocument(from: sourceURL)
            document.openTasks = document.openTasks.filter { $0.id != todo.id }
            document.doneTasks = document.doneTasks.filter { $0.id != todo.id }
            let current = ObsidianTodoMarkdown.taskLine(for: todo)
            let updatedTask = ObsidianTodoMarkdown.TaskLine(
                id: todo.id, text: todo.text, isCompleted: isCompleted,
                owner: current.owner, due: current.due, timestamp: current.timestamp, link: current.link
            )
            if isCompleted {
                document.doneTasks.append(updatedTask)
            } else {
                document.openTasks.append(updatedTask)
            }
            try write(document: document, to: sourceURL)
        } else {
            let markdown = try readMarkdownIfPresent(at: sourceURL, fileManager: fileManager)
            if let updatedMarkdown = ObsidianTodoMarkdown.settingTaskCompletion(markdown, id: todo.id, isCompleted: isCompleted) {
                try updatedMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)
            }
        }

        todo.isCompleted = isCompleted
        try modelContext.save()
    }

    static func deleteTodo(
        _ todo: TodoItem,
        in modelContext: ModelContext,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) throws {
        if AppPreferences.prepTodoStorage(in: userDefaults) == .local {
            modelContext.delete(todo)
            try modelContext.save()
            return
        }
        guard let sourceFilePath = todo.sourceFilePath else {
            modelContext.delete(todo)
            try modelContext.save()
            return
        }

        let sourceURL = URL(fileURLWithPath: sourceFilePath)
        if todo.meeting == nil {
            var document = try loadGenericDocument(from: sourceURL)
            document.openTasks.removeAll { $0.id == todo.id }
            document.doneTasks.removeAll { $0.id == todo.id }
            try write(document: document, to: sourceURL)
        } else {
            let markdown = try readMarkdownIfPresent(at: sourceURL, fileManager: fileManager)
            if let updatedMarkdown = ObsidianTodoMarkdown.removingTask(markdown, id: todo.id) {
                try updatedMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)
            }
        }

        modelContext.delete(todo)
        try modelContext.save()
    }

    private struct SyncedTask {
        let id: UUID
        let sourceFilePath: String
    }

    // Only `.accepted` rows take part in the vault sync below: proposed and
    // rejected to-dos live in SwiftData only, so they are never written to a
    // file and never deleted because a file lacks them.

    private static func bootstrapLegacyGenericTodos(
        in modelContext: ModelContext,
        userDefaults: UserDefaults,
        fileManager: FileManager
    ) throws {
        let legacyTodos = try modelContext.fetch(FetchDescriptor<TodoItem>())
            .filter { $0.meeting == nil && $0.sourceFilePath == nil && $0.status == .accepted }
        guard !legacyTodos.isEmpty else { return }

        let genericURL = try genericTodosURL(userDefaults: userDefaults)
        try ensureParentDirectory(for: genericURL, fileManager: fileManager)
        var document = try loadGenericDocument(from: genericURL)

        for todo in legacyTodos {
            let task = ObsidianTodoMarkdown.taskLine(for: todo)
            if todo.isCompleted {
                if !document.doneTasks.contains(where: { $0.id == todo.id }) {
                    document.doneTasks.append(task)
                }
            } else if !document.openTasks.contains(where: { $0.id == todo.id }) {
                document.openTasks.append(task)
            }
            todo.sourceFilePath = genericURL.path
        }

        try write(document: document, to: genericURL)
        try modelContext.save()
    }

    private static func bootstrapLegacyMeetingTodos(
        for meeting: Meeting,
        files: ObsidianMeetingFiles.MeetingFiles,
        in modelContext: ModelContext,
        fileManager: FileManager
    ) throws {
        let legacyTodos = meeting.todos.filter { $0.sourceFilePath == nil && $0.status == .accepted }
        guard !legacyTodos.isEmpty else { return }

        try ensureParentDirectory(for: files.canonicalTodoWriteURL, fileManager: fileManager)
        let original = try readMarkdownIfPresent(at: files.canonicalTodoWriteURL, fileManager: fileManager)
        var markdown = original
        let existingIDs = Set(ObsidianTodoMarkdown.parseMeetingActionItems(markdown).compactMap(\.id))

        for todo in legacyTodos where !existingIDs.contains(todo.id) {
            markdown = ObsidianTodoMarkdown.appendingTask(markdown, ObsidianTodoMarkdown.taskLine(for: todo))
        }
        // A legacy row whose id is already in the file is the same todo: it now
        // lives there too, so it is tracked against that file either way.
        for todo in legacyTodos {
            todo.sourceFilePath = files.canonicalTodoWriteURL.path
        }

        // Not saved here: the caller's save covers it. A crash before that
        // save is safe: the next run finds these ids in the file and tracks
        // the rows against it again.
        if markdown != original {
            try markdown.write(to: files.canonicalTodoWriteURL, atomically: true, encoding: .utf8)
        }
    }

    private static func syncGenericTodos(
        in modelContext: ModelContext,
        index: TodoIndex,
        userDefaults: UserDefaults,
        fileManager: FileManager
    ) throws {
        let genericURL = try genericTodosURL(userDefaults: userDefaults)
        try ensureParentDirectory(for: genericURL, fileManager: fileManager)

        var document = try loadGenericDocument(from: genericURL)
        let assignedOpen = ObsidianTodoMarkdown.tasksAssigningIDsIfNeeded(document.openTasks)
        let assignedDone = ObsidianTodoMarkdown.tasksAssigningIDsIfNeeded(document.doneTasks)

        if assignedOpen != document.openTasks || assignedDone != document.doneTasks {
            document = .init(openTasks: assignedOpen, doneTasks: assignedDone)
            try write(document: document, to: genericURL)
        }

        let tasks = assignedOpen + assignedDone
        for task in tasks {
            upsertTask(task, meeting: nil, sourceFilePath: genericURL.path, in: modelContext, index: index)
        }
        removeMissingGenericRows(
            importedIDs: Set(tasks.compactMap(\.id)),
            sourceFilePath: genericURL.path,
            in: modelContext,
            index: index
        )
    }

    private static func syncMeetingFiles(
        _ files: ObsidianMeetingFiles.MeetingFiles,
        meeting: Meeting,
        in modelContext: ModelContext,
        index: TodoIndex,
        fileManager: FileManager
    ) throws -> (tasks: [SyncedTask], scannedPaths: Set<String>) {
        var syncedTasks: [SyncedTask] = []
        var scannedPaths: Set<String> = []

        let existingURLs = Array(
            Set(files.prepCandidates + files.notesCandidates)
        ).filter { fileManager.fileExists(atPath: $0.path) }

        for url in existingURLs {
            // Read directly so a file that vanished after the exists check
            // throws instead of reading as "". A vanished or 0-byte file (an
            // outside truncate-then-write in progress) is not counted as
            // scanned, so its rows stay until a real read sees the file.
            let markdown: String
            do {
                markdown = try String(contentsOf: url, encoding: .utf8)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
            index.counts.noteFilesRead += 1
            guard !markdown.isEmpty else { continue }
            scannedPaths.insert(url.path)
            let (updatedMarkdown, assignedTasks) = ObsidianTodoMarkdown.assigningMissingTaskIDs(markdown)

            if updatedMarkdown != markdown {
                try updatedMarkdown.write(to: url, atomically: true, encoding: .utf8)
            }

            for task in assignedTasks {
                upsertTask(task, meeting: meeting, sourceFilePath: url.path, in: modelContext, index: index)
                if let id = task.id {
                    syncedTasks.append(SyncedTask(id: id, sourceFilePath: url.path))
                }
            }
        }

        return (syncedTasks, scannedPaths)
    }

    /// Every TodoItem keyed by id, fetched once per refresh and kept in step
    /// with the inserts and deletes the refresh makes.
    private final class TodoIndex {
        private(set) var byID: [UUID: TodoItem]
        /// What the refresh did, for `refreshAllTodos`' timing line only.
        var counts = SyncCounts()

        init(_ modelContext: ModelContext) throws {
            let todos = try modelContext.fetch(FetchDescriptor<TodoItem>())
            byID = Dictionary(todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        func insert(_ todo: TodoItem) {
            byID[todo.id] = todo
            counts.inserted += 1
        }

        func remove(_ todo: TodoItem) {
            byID[todo.id] = nil
            counts.deleted += 1
        }
    }

    private struct SyncCounts {
        /// Meeting note files read (prep and notes candidates), empty ones included.
        var noteFilesRead = 0
        var inserted = 0
        /// Existing rows the vault changed: a moved, ticked or re-accepted row,
        /// or a line edited outside Casablanca.
        var updated = 0
        var deleted = 0
    }

    private static func upsertTask(
        _ task: ObsidianTodoMarkdown.TaskLine,
        meeting: Meeting?,
        sourceFilePath: String,
        in modelContext: ModelContext,
        index: TodoIndex
    ) {
        guard let id = task.id else { return }

        if let existing = index.byID[id] {
            // Each field is assigned only when it differs: assigning an equal
            // value still dirties the context, and an unchanged vault must
            // leave nothing to save. The same comparison counts the update.
            var fieldsChange = false
            if existing.isCompleted != task.isCompleted {
                existing.isCompleted = task.isCompleted
                fieldsChange = true
            }
            if existing.sourceFilePath != sourceFilePath {
                existing.sourceFilePath = sourceFilePath
                fieldsChange = true
            }
            if existing.meeting?.id != meeting?.id {
                existing.meeting = meeting
                fieldsChange = true
            }
            // A file never holds proposed rows: a row found in one is accepted.
            // Compared raw, so an unknown raw value (read as accepted) is still
            // rewritten as before.
            if existing.statusRaw != TodoStatus.accepted.rawValue {
                existing.status = .accepted
                fieldsChange = true
            }
            // A row that already renders to this line is left alone, whatever
            // the parse made of it: a summary-tab to-do storing the whole
            // bullet (`Joris — Plan de demo [00:20]`), an unassigned
            // `A — B [12:34]`, an owner too long to be written, a `**Urgent:**`
            // text. Only a line edited outside Casablanca updates the row.
            let lineText = task.text + ObsidianTodoMarkdown.suffix(
                owner: task.owner, due: task.due, timestamp: task.timestamp, link: task.link
            )
            if existing.text + ObsidianTodoMarkdown.suffix(for: existing) == lineText {
                if fieldsChange { index.counts.updated += 1 }
                return
            }
            index.counts.updated += 1
            // The line was edited outside Casablanca. Two ambiguous cases keep
            // the row's reading: an owner-less row whose text contains ` — `
            // (the parse took its tail for an owner), and an owner the line
            // could not carry (too long, or containing `—`).
            var text = task.text
            var owner = task.owner
            if existing.owner == nil, let parsedOwner = task.owner, task.text + " — " + parsedOwner == existing.text {
                text = existing.text
                owner = nil
            }
            if task.owner == nil, let kept = existing.owner,
               !ObsidianTodoMarkdown.isValidOwner(kept.trimmingCharacters(in: .whitespacesAndNewlines)) {
                owner = kept
            }
            existing.text = text
            // The line is the source of truth for the link: one added,
            // changed or removed in Obsidian always reaches the row.
            existing.sourceRef = task.link
            // The suffix is the line's own record of these fields; a line
            // without one keeps the row's values.
            if task.hasSuffix {
                applySuffixFields(of: task, to: existing)
                existing.owner = owner
            }
            return
        }

        index.insert(insertTodo(task, meeting: meeting, sourceFilePath: sourceFilePath, in: modelContext))
    }

    /// Inserts a row for a task whose id is known to be new (just generated).
    @discardableResult
    private static func insertTodo(
        _ task: ObsidianTodoMarkdown.TaskLine,
        meeting: Meeting?,
        sourceFilePath: String,
        in modelContext: ModelContext
    ) -> TodoItem {
        let todo = TodoItem(
            id: task.id ?? UUID(),
            text: task.text,
            isCompleted: task.isCompleted,
            sourceFilePath: sourceFilePath,
            meeting: meeting
        )
        applySuffixFields(of: task, to: todo)
        modelContext.insert(todo)
        return todo
    }

    private static func applySuffixFields(of task: ObsidianTodoMarkdown.TaskLine, to todo: TodoItem) {
        todo.owner = task.owner
        todo.dueDate = task.due.flatMap(TodoReviewService.dueDate(fromISO:))
        todo.sourceTimestamp = task.timestamp
        todo.sourceRef = task.link
    }

    private static func removeMissingGenericRows(
        importedIDs: Set<UUID>,
        sourceFilePath: String,
        in modelContext: ModelContext,
        index: TodoIndex
    ) {
        for todo in Array(index.byID.values)
        where todo.meeting == nil && todo.status == .accepted
            && todo.sourceFilePath == sourceFilePath && !importedIDs.contains(todo.id) {
            index.remove(todo)
            modelContext.delete(todo)
        }
    }

    private static func removeMissingMeetingRows(
        for meeting: Meeting,
        sourcePaths: Set<String>,
        importedIDs: Set<UUID>,
        in modelContext: ModelContext,
        index: TodoIndex
    ) {
        // No file was scanned, so no row can be missing from one.
        guard !sourcePaths.isEmpty else { return }
        // The meeting's own rows, not every to-do in the app. Each must still
        // belong to this meeting (a row moved to another meeting earlier in
        // this refresh may linger in the inverse) and be the row the index
        // holds for its id, so the candidates are exactly the index's rows
        // for this meeting.
        for todo in Array(meeting.todos)
        where todo.meeting?.id == meeting.id
            && index.byID[todo.id] === todo
            && todo.status == .accepted
            && (todo.sourceFilePath.map(sourcePaths.contains) ?? false)
            && !importedIDs.contains(todo.id) {
            index.remove(todo)
            modelContext.delete(todo)
        }
    }

    private static func loadGenericDocument(from url: URL) throws -> ObsidianTodoMarkdown.GenericDocument {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let document = ObsidianTodoMarkdown.GenericDocument(openTasks: [], doneTasks: [])
            try write(document: document, to: url)
            return document
        }

        let markdown = try String(contentsOf: url, encoding: .utf8)
        return ObsidianTodoMarkdown.parseGenericDocument(markdown)
    }

    private static func write(document: ObsidianTodoMarkdown.GenericDocument, to url: URL) throws {
        let markdown = ObsidianTodoMarkdown.renderGenericDocument(
            openTasks: document.openTasks,
            doneTasks: document.doneTasks
        )
        try markdown.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Only a missing file reads as empty. Any other read failure (permissions,
    /// a non-UTF-8 file, an iCloud placeholder) throws so the caller does not
    /// go on to overwrite a file it could not read — mirrors
    /// `ObsidianMeetingExporter.preservingActionItems`.
    private static func readMarkdownIfPresent(at url: URL, fileManager: FileManager) throws -> String {
        guard fileManager.fileExists(atPath: url.path) else { return "" }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func ensureParentDirectory(for url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    private static func genericTodosURL(userDefaults: UserDefaults) throws -> URL {
        guard let url = ObsidianMeetingFiles.genericTodosURL(userDefaults: userDefaults) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }
}
