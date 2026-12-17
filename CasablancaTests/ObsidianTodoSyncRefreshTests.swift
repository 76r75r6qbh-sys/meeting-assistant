import Foundation
import SwiftData
import XCTest
@testable import Casablanca

/// The full refresh (`refreshAllTodos`): what it saves, when, and which rows it
/// may delete. Most tests refresh through a fresh `ModelContext`, as the app's
/// launch does, so the meetings come from the refresh's own fetch and not from
/// objects the test still holds.
@MainActor
final class ObsidianTodoSyncRefreshTests: XCTestCase {
    private let firstID = "550E8400-E29B-41D4-A716-446655440001"
    private let secondID = "550E8400-E29B-41D4-A716-446655440002"
    private let genericID = "660E8400-E29B-41D4-A716-446655440000"

    // MARK: - Nothing changed, nothing to save

    func testSecondRefreshOfUnchangedFilesLeavesNothingToSave() throws {
        let container = try makeContainer()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let meetingID = try insertMeeting("Weekly Sync", in: container)
        try writeGenericFile(vaultURL: vaultURL)
        try writeNote(
            "2025-04-12 Weekly Sync - Prep.md",
            vaultURL: vaultURL,
            """
            # Prep

            ## Action Items

            - [ ] First task — Kim 📅 2025-04-20 <!-- casablanca-todo: \(firstID) -->
            - [x] Second task <!-- casablanca-todo: \(secondID) -->
            """
        )

        let context = ModelContext(container)
        let probe = SaveProbe(context)
        defer { probe.stop() }
        try ObsidianTodoSyncService.refreshAllTodos(in: context, userDefaults: defaults)
        XCTAssertTrue(probe.unsavedChangesAtSave.contains(true), "the first refresh imports rows and saves them")
        let before = try snapshot(in: ModelContext(container))
        XCTAssertEqual(before.count, 3)
        XCTAssertEqual(before.filter { $0.meetingID == meetingID }.count, 2)

        probe.reset()
        try ObsidianTodoSyncService.refreshAllTodos(in: context, userDefaults: defaults)

        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(
            probe.unsavedChangesAtSave.filter { $0 }, [],
            "an unchanged vault must not dirty the context: \(probe.unsavedChangesAtSave)"
        )
        XCTAssertEqual(try snapshot(in: ModelContext(container)), before)
    }

    // MARK: - Saving

    /// Read through a second context, so only what was saved counts.
    func testOneFailingMeetingDoesNotStopTheOthersFromBeingSaved() throws {
        let container = try makeContainer()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        _ = try insertMeeting("Broken", in: container)
        let healthyID = try insertMeeting("Healthy", in: container)
        let notesDirectory = try writeNote(
            "2025-04-12 Healthy - Prep.md",
            vaultURL: vaultURL,
            "## Action Items\n\n- [ ] Healthy todo <!-- casablanca-todo: \(firstID) -->\n"
        )
        try Data([0xFF, 0xFE, 0xC3, 0x28]).write(to: notesDirectory.appendingPathComponent("2025-04-12 Broken - Prep.md"))

        XCTAssertThrowsError(
            try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)
        )

        let saved = try snapshot(in: ModelContext(container))
        XCTAssertEqual(saved.map(\.text), ["Healthy todo"])
        XCTAssertEqual(saved.first?.meetingID, healthyID)
    }

    // MARK: - Deletions (0.23.1)

    func testFullRefreshReleasesRowsWhoseLinesWereRemoved() throws {
        let (container, vaultURL, defaults) = try makeSyncedMeetingWithTwoTasks()
        try writeNote(
            "2025-04-12 Weekly Sync - Notes.md",
            vaultURL: vaultURL,
            "# Notes\n\nSome discussion.\n\n## Action Items\n\n"
        )

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(container)), [])
    }

    func testFullRefreshKeepsRowsWhenTheNoteFileIsMissing() throws {
        let (container, vaultURL, defaults) = try makeSyncedMeetingWithTwoTasks()
        try FileManager.default.removeItem(at: notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL))

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(container)).map(\.text), ["First task", "Second task"])
    }

    func testFullRefreshKeepsRowsWhenTheNoteFileIsZeroBytes() throws {
        let (container, vaultURL, defaults) = try makeSyncedMeetingWithTwoTasks()
        let url = notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.close()

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(container)).map(\.text), ["First task", "Second task"])
    }

    /// The meeting without a note is visited too; it must leave the rows of
    /// the meeting next to it alone.
    func testMeetingWithoutNoteFileDoesNotDeleteAnotherMeetingsRows() throws {
        let (container, _, defaults) = try makeSyncedMeetingWithTwoTasks()
        _ = try insertMeeting("No Note", in: container)

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(container)).map(\.text), ["First task", "Second task"])
    }

    /// A line moved from one meeting's note to another's keeps its row, under
    /// the meeting it moved to, whichever meeting the refresh visits first.
    func testLineMovedToAnotherMeetingsNoteKeepsItsRow() throws {
        let (container, vaultURL, defaults) = try makeSyncedMeetingWithTwoTasks()
        let otherID = try insertMeeting("Other Sync", in: container)
        try writeNote(
            "2025-04-12 Weekly Sync - Notes.md",
            vaultURL: vaultURL,
            "## Action Items\n\n- [ ] First task <!-- casablanca-todo: \(firstID) -->\n"
        )
        try writeNote(
            "2025-04-12 Other Sync - Notes.md",
            vaultURL: vaultURL,
            "## Action Items\n\n- [ ] Second task <!-- casablanca-todo: \(secondID) -->\n"
        )

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        let rows = try snapshot(in: ModelContext(container))
        XCTAssertEqual(rows.map(\.text), ["First task", "Second task"])
        XCTAssertEqual(rows.last?.id.uuidString, secondID)
        XCTAssertEqual(rows.last?.meetingID, otherID)
    }

    // MARK: - On-disk store: the partial meetings fetch really applies

    /// An in-memory store may serve the meetings whole. Here the rows are
    /// written through one container and refreshed through a new one on the
    /// same file, so the refresh's meetings come from the partial fetch.
    func testOnDiskStoreReleasesRowsWhoseLinesWereRemoved() throws {
        let storeURL = makeStoreURL()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        try seedSyncedMeetingWithTwoTasks(in: try openStore(at: storeURL), vaultURL: vaultURL, defaults: defaults)
        try writeNote(
            "2025-04-12 Weekly Sync - Notes.md",
            vaultURL: vaultURL,
            "# Notes\n\nSome discussion.\n\n## Action Items\n\n"
        )

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(try openStore(at: storeURL)), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(try openStore(at: storeURL))), [])
    }

    func testOnDiskStoreLineMovedToAnotherMeetingsNoteKeepsItsRow() throws {
        let storeURL = makeStoreURL()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let otherID: UUID
        do {
            let seed = try openStore(at: storeURL)
            try seedSyncedMeetingWithTwoTasks(in: seed, vaultURL: vaultURL, defaults: defaults)
            otherID = try insertMeeting("Other Sync", in: seed)
        }
        try writeNote(
            "2025-04-12 Weekly Sync - Notes.md",
            vaultURL: vaultURL,
            "## Action Items\n\n- [ ] First task <!-- casablanca-todo: \(firstID) -->\n"
        )
        try writeNote(
            "2025-04-12 Other Sync - Notes.md",
            vaultURL: vaultURL,
            "## Action Items\n\n- [ ] Second task <!-- casablanca-todo: \(secondID) -->\n"
        )

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(try openStore(at: storeURL)), userDefaults: defaults)

        let rows = try snapshot(in: ModelContext(try openStore(at: storeURL)))
        XCTAssertEqual(rows.map(\.text), ["First task", "Second task"])
        XCTAssertEqual(rows.last?.id.uuidString, secondID)
        XCTAssertEqual(rows.last?.meetingID, otherID)
    }

    // MARK: - Two rows sharing one id

    /// The schema has no uniqueness constraint on `TodoItem.id`. The refresh
    /// only ever deletes the row its index holds for an id, as it did before
    /// it walked `meeting.todos`: one of the two rows goes per refresh.
    func testOnlyOneOfTwoRowsSharingAnIdIsReleasedPerRefresh() throws {
        let container = try makeContainer()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let notePath = notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL).path
        let sharedID = try XCTUnwrap(UUID(uuidString: firstID))
        do {
            let seed = ModelContext(container)
            let meeting = try makeMeeting("Weekly Sync")
            seed.insert(meeting)
            for text in ["First copy", "Second copy"] {
                seed.insert(TodoItem(id: sharedID, text: text, sourceFilePath: notePath, meeting: meeting))
            }
            try seed.save()
        }
        try writeNote("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL, "# Notes\n\n## Action Items\n\n")

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        let rows = try snapshot(in: ModelContext(container))
        XCTAssertEqual(rows.count, 1, "exactly one of the two rows is released: \(rows.map(\.text))")
        XCTAssertEqual(rows.first?.id, sharedID)

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        XCTAssertEqual(try snapshot(in: ModelContext(container)), [], "the next refresh releases the other")
    }

    // MARK: - Writes into a notes directory that does not exist yet

    func testRefreshWritesLegacyTodoIntoMissingNotesDirectory() throws {
        let container = try makeContainer()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let seed = ModelContext(container)
        let meeting = try makeMeeting("Weekly Sync")
        seed.insert(meeting)
        seed.insert(TodoItem(text: "Legacy task", meeting: meeting))
        try seed.save()
        let directory = vaultURL.appendingPathComponent("meeting notes", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)

        let url = notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Legacy task"))
        XCTAssertEqual(try snapshot(in: ModelContext(container)).map(\.sourceFilePath), [url.path])
    }

    func testCreateMeetingTodoWritesIntoMissingNotesDirectory() throws {
        let context = ModelContext(try makeContainer())
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let meeting = try makeMeeting("Weekly Sync")
        context.insert(meeting)
        try context.save()

        try ObsidianTodoSyncService.createMeetingTodo(text: "New task", meeting: meeting, in: context, userDefaults: defaults)

        let url = notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("New task"))
    }

    func testWriteAcceptedMeetingTodoWritesIntoMissingNotesDirectory() throws {
        let context = ModelContext(try makeContainer())
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        let meeting = try makeMeeting("Weekly Sync")
        context.insert(meeting)
        let todo = TodoItem(text: "Accepted task", meeting: meeting)
        context.insert(todo)
        try context.save()

        try ObsidianTodoSyncService.writeAcceptedMeetingTodo(todo, in: context, userDefaults: defaults)

        let url = notesURL("2025-04-12 Weekly Sync - Notes.md", vaultURL: vaultURL)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Accepted task"))
        XCTAssertEqual(todo.sourceFilePath, url.path)
    }

    // MARK: - Helpers

    private struct RowSnapshot: Equatable {
        let id: UUID
        let text: String
        let isCompleted: Bool
        let sourceFilePath: String?
        let meetingID: UUID?
        let statusRaw: String
        let owner: String?
        let dueDate: Date?
        let sourceRef: String?
    }

    /// Records the context's `hasChanges` at every save it starts.
    @MainActor
    private final class SaveProbe {
        private(set) var unsavedChangesAtSave: [Bool] = []
        private let context: ModelContext
        private var token: NSObjectProtocol?

        init(_ context: ModelContext) {
            self.context = context
            token = NotificationCenter.default.addObserver(
                forName: ModelContext.willSave,
                object: context,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.record() }
            }
        }

        func reset() { unsavedChangesAtSave = [] }

        func stop() {
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
        }

        private func record() { unsavedChangesAtSave.append(context.hasChanges) }
    }

    /// Every row, sorted by text, read from `context`.
    private func snapshot(in context: ModelContext) throws -> [RowSnapshot] {
        try context.fetch(FetchDescriptor<TodoItem>()).sorted { $0.text < $1.text }.map {
            RowSnapshot(
                id: $0.id, text: $0.text, isCompleted: $0.isCompleted, sourceFilePath: $0.sourceFilePath,
                meetingID: $0.meeting?.id, statusRaw: $0.statusRaw, owner: $0.owner, dueDate: $0.dueDate,
                sourceRef: $0.sourceRef
            )
        }
    }

    /// One meeting whose Notes file holds two marked open tasks, synced and saved.
    private func makeSyncedMeetingWithTwoTasks() throws -> (ModelContainer, URL, UserDefaults) {
        let container = try makeContainer()
        let vaultURL = makeScratchVault("todo-refresh")
        let defaults = makeDefaults(vaultURL: vaultURL)
        try seedSyncedMeetingWithTwoTasks(in: container, vaultURL: vaultURL, defaults: defaults)
        return (container, vaultURL, defaults)
    }

    private func seedSyncedMeetingWithTwoTasks(
        in container: ModelContainer,
        vaultURL: URL,
        defaults: UserDefaults
    ) throws {
        _ = try insertMeeting("Weekly Sync", in: container)
        try writeNote(
            "2025-04-12 Weekly Sync - Notes.md",
            vaultURL: vaultURL,
            """
            # Notes

            Some discussion.

            ## Action Items

            - [ ] First task <!-- casablanca-todo: \(firstID) -->
            - [ ] Second task <!-- casablanca-todo: \(secondID) -->
            """
        )
        try ObsidianTodoSyncService.refreshAllTodos(in: ModelContext(container), userDefaults: defaults)
        XCTAssertEqual(try snapshot(in: ModelContext(container)).map(\.text), ["First task", "Second task"])
    }

    private func writeGenericFile(vaultURL: URL) throws {
        let url = vaultURL.appendingPathComponent("tasks/Casablanca Todos.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ObsidianTodoMarkdown.renderGenericDocument(
            openTasks: [.init(id: UUID(uuidString: genericID), text: "Generic task", isCompleted: false)],
            doneTasks: []
        ).write(to: url, atomically: true, encoding: .utf8)
    }

    /// Writes `markdown` to `fileName` in the vault's notes directory and
    /// returns that directory.
    @discardableResult
    private func writeNote(_ fileName: String, vaultURL: URL, _ markdown: String) throws -> URL {
        let url = notesURL(fileName, vaultURL: vaultURL)
        TestVaultGuard.assertTemporary(url, "meeting note")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        return url.deletingLastPathComponent()
    }

    private func notesURL(_ fileName: String, vaultURL: URL) -> URL {
        vaultURL.appendingPathComponent("meeting notes", isDirectory: true).appendingPathComponent(fileName)
    }

    /// Inserts and saves a meeting on 2025-04-12 through its own context, so
    /// the refresh under test fetches it fresh.
    private func insertMeeting(_ title: String, in container: ModelContainer) throws -> UUID {
        let context = ModelContext(container)
        let meeting = try makeMeeting(title)
        context.insert(meeting)
        try context.save()
        return meeting.id
    }

    private func makeMeeting(_ title: String) throws -> Meeting {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2025
        components.month = 4
        components.day = 12
        components.hour = 12
        return Meeting(title: title, date: try XCTUnwrap(components.date))
    }

    private func makeDefaults(vaultURL: URL) -> UserDefaults {
        let defaults = makeScratchDefaults(vaultRoot: vaultURL, label: "todo-refresh")
        assertScratchVault(defaults)
        return defaults
    }

    /// A store file in its own temporary directory, removed when the test ends.
    private func makeStoreURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("todo-refresh-store-\(UUID().uuidString)", isDirectory: true)
        TestVaultGuard.assertTemporary(directory, "scratch store")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("Todos.store")
    }

    /// A new container on the store file: nothing is served from another
    /// container's row cache.
    private func openStore(at url: URL) throws -> ModelContainer {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, url: url)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
