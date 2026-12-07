import Foundation

struct SharedTaskPreferenceConfig: Codable, Equatable {
    let schemaVersion: Int
    let streamID: String
    let dataSource: String
    let view: String
    let pageID: String
    let blockID: String

    var valid: Bool {
        schemaVersion == 1 && preferenceUUID(streamID) == streamID
            && dataSource.hasPrefix("collection://") && preferenceUUID(String(dataSource.dropFirst(13))) != nil
            && view.hasPrefix("view://") && preferenceUUID(String(view.dropFirst(7))) != nil
            && pageID.hasPrefix("page_") && preferenceUUID(blockID) != nil
    }
}

struct SharedTaskPreferenceChange: Codable, Equatable {
    let id: String
    let scope: String
    let base: String?
    let ids: [String]
}

struct SharedTaskPreferenceReceipt: Codable {
    let schemaVersion: Int
    let config: SharedTaskPreferenceConfig
    let proof: [String]
    let heads: [String: SharedTaskPreferenceChange]
    let outcomes: [String: String]

    var valid: Bool {
        schemaVersion == 1 && config.valid && proof.count >= outcomes.count
            && proof.allSatisfy { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }
            && outcomes.allSatisfy { preferenceUUID($0.key) == $0.key && ["applied", "conflict"].contains($0.value) }
            && heads.allSatisfy { key, change in
                key == change.scope && validPreferenceScope(key) && outcomes[change.id] == "applied"
                    && (change.base == nil || change.base.flatMap(preferenceUUID) == change.base)
                    && Set(change.ids).count == change.ids.count
                    && change.ids.allSatisfy { preferenceUUID($0) == $0 }
            }
    }
}

struct SharedTaskPreferenceState: Codable, Equatable {
    let config: SharedTaskPreferenceConfig
    var proof: [String] = []
    var heads: [String: SharedTaskPreferenceChange] = [:]
    var pending: [SharedTaskPreferenceChange] = []
    var conflicts: Set<String> = []

    mutating func queue(_ scope: String, ids: [String]) {
        let base = pending.last(where: { $0.scope == scope })?.id ?? heads[scope]?.id
        pending.append(SharedTaskPreferenceChange(id: UUID().uuidString.lowercased(), scope: scope, base: base, ids: ids))
    }

    mutating func recordChanges(from before: BoardLayout, to after: BoardLayout) {
        let old = before.sharedPreferenceFields
        let new = after.sharedPreferenceFields
        for scope in Set(old.keys).union(new.keys).sorted() where !conflicts.contains(scope) {
            let ids = new[scope] ?? []
            if (old[scope] ?? []) != ids { queue(scope, ids: ids) }
        }
    }
}

private func preferenceUUID(_ value: String) -> String? {
    UUID(uuidString: value)?.uuidString.lowercased()
}

private func validPreferenceScope(_ scope: String) -> Bool {
    if scope == "pins" || scope == "task-lists" { return true }
    let parts = scope.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "task-rows", let list = preferenceUUID(String(parts[1])),
          list == parts[1] else { return false }
    return parts[2] == "root" || preferenceUUID(String(parts[2])) == String(parts[2])
}

extension BoardLayout {
    var sharedPreferenceFields: [String: [String]] {
        var fields: [String: [String]] = [:]
        let allPins = taskPins ?? []
        let pins = allPins.compactMap { preferenceUUID($0.taskID) }
        if !pins.isEmpty, pins.count == allPins.count {
            var seen = Set<String>()
            fields["pins"] = pins.filter { seen.insert($0).inserted }
        }
        for (key, ids) in presentationOrder ?? [:] {
            let scope = key.lowercased()
            let stableIDs = ids.compactMap(preferenceUUID)
            if scope != "pins", validPreferenceScope(scope), stableIDs.count == ids.count,
               Set(stableIDs).count == ids.count {
                fields[scope] = stableIDs
            }
        }
        return fields
    }

    /// The Page provides identities only. Applying preferences never edits its task rows.
    mutating func applyPreference(_ scope: String, ids: [String], lists: [PageTaskList]) -> Bool {
        if scope == "pins" {
            let tasks = lists.flatMap { list in
                list.items.filter { $0.checkable != false && !$0.missingSource }
                    .map { ($0.id.lowercased(), TaskPin(listID: list.id, taskID: $0.id)) }
            }
            guard Set(tasks.map { $0.0 }).count == tasks.count else { return false }
            let byID = Dictionary(uniqueKeysWithValues: tasks)
            let resolved = ids.compactMap { byID[$0] }
            guard resolved.count == ids.count else { return false }
            taskPins = resolved.isEmpty ? nil : resolved
            return true
        }
        guard validPreferenceScope(scope) else { return false }
        let nativeKey: String
        let candidates: [String]
        if scope == "task-lists" {
            nativeKey = scope
            candidates = lists.map(\.id)
        } else {
            let parts = scope.split(separator: ":")
            let matches = lists.filter { $0.id.lowercased() == String(parts[1]) }
            guard matches.count == 1, let list = matches.first else { return false }
            let parents = list.items.filter { $0.id.lowercased() == String(parts[2]) }
            guard parts[2] == "root" || parents.count == 1 else { return false }
            let parent = parents.first?.id
            nativeKey = TaskPresentationDrag.scope(listID: list.id, parentID: parent)
            candidates = list.items.filter { $0.parentID == parent }.map(\.id)
        }
        let entries = candidates.map { ($0.lowercased(), $0) }
        guard Set(entries.map { $0.0 }).count == entries.count else { return false }
        let byID = Dictionary(uniqueKeysWithValues: entries)
        let nativeIDs = ids.compactMap { byID[$0] }
        guard nativeIDs.count == ids.count else { return false }
        var order = presentationOrder ?? [:]
        order[nativeKey] = nativeIDs.isEmpty ? nil : nativeIDs
        presentationOrder = order.isEmpty ? nil : order
        return true
    }

    mutating func receiveSharedPreferences(_ receipt: SharedTaskPreferenceReceipt, lists: [PageTaskList]) -> Bool {
        var shared = sharedTaskPreferences ?? SharedTaskPreferenceState(config: receipt.config)
        guard shared.config == receipt.config, receipt.proof.starts(with: shared.proof) else { return false }

        if sharedTaskPreferences == nil {
            for (scope, local) in sharedPreferenceFields where !local.isEmpty && local != (receipt.heads[scope]?.ids ?? []) {
                shared.conflicts.insert(scope)
            }
        }
        for change in shared.pending where receipt.outcomes[change.id] == "conflict" {
            shared.conflicts.insert(change.scope)
        }
        shared.pending.removeAll { receipt.outcomes[$0.id] != nil }
        for (scope, changes) in Dictionary(grouping: shared.pending, by: \.scope) {
            if let first = changes.first, first.base != receipt.heads[scope]?.id {
                shared.conflicts.insert(scope)
            }
        }
        let conflicts = shared.conflicts
        shared.pending.removeAll { conflicts.contains($0.scope) }
        shared.heads = receipt.heads
        shared.proof = receipt.proof
        let pending = Set(shared.pending.map(\.scope))
        var resolved = true
        for (scope, head) in shared.heads where !conflicts.contains(scope) && !pending.contains(scope) {
            if !applyPreference(scope, ids: head.ids, lists: lists) { resolved = false }
        }
        sharedTaskPreferences = shared
        return resolved
    }

    mutating func resolveSharedPreferences(keepLocal: Bool, lists: [PageTaskList]) {
        guard var shared = sharedTaskPreferences else { return }
        for scope in shared.conflicts.sorted() {
            if keepLocal {
                shared.queue(scope, ids: sharedPreferenceFields[scope] ?? [])
            } else if !applyPreference(scope, ids: shared.heads[scope]?.ids ?? [], lists: lists) {
                continue
            }
            shared.conflicts.remove(scope)
        }
        sharedTaskPreferences = shared
    }
}

@MainActor func runSharedPreferenceTests() throws {
    func id(_ value: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", value) }
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw NSError(domain: "TaskPreferencesTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    func waitForReload(_ board: BoardStore) throws {
        let previous = board.lastRead
        let timeout = Date().addingTimeInterval(2)
        while board.lastRead == previous && Date() < timeout {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.025))
        }
        try check(board.lastRead > previous, "the scheduled board reload ran")
    }
    let config = SharedTaskPreferenceConfig(schemaVersion: 1, streamID: id(1),
        dataSource: "collection://" + id(2), view: "view://" + id(3), pageID: "page_demo", blockID: id(4))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LayoutStore(url: root.appendingPathComponent("layout.json"), background: false)
    _ = store.update { layout in
        layout.density = .spacious
        layout.edgeDockWidth = 420
        layout.collapsedPaneIDs = ["news"]
        layout.presentationOrder = ["column-order": ["sample"]]
    }
    let original = store.model
    let list = id(5)
    let secondList = "B809CFDB-080F-43D1-ADB8-D4F2C719F23C"
    let firstTask = id(6)
    let secondTask = id(7)
    let tasks = [PageTaskList(id: list, title: "Demo", items: [
        PageTask(id: firstTask, text: "Fixture A", completed: false),
        PageTask(id: secondTask, text: "Fixture B", completed: false)
    ]), PageTaskList(id: secondList, title: "Demo list B", items: [])]
    let column = WorkColumn(id: "tasks", title: "Test", symbol: "checklist", status: "active", summary: "Fixture",
                            current: [], next: [], verifiedAt: Date(), sourceLabel: "Fixture", sourceURL: nil,
                            items: nil, stages: nil)
    let snapshot = Snapshot(schemaVersion: 1, revision: 1, updatedAt: Date(), checkedAt: Date(),
        syncMode: "manual", syncNote: "fixture", columns: [column], taskLists: tasks,
        taskPage: PageProvenance(pageID: config.pageID, blockID: config.blockID,
                                 hash: String(repeating: "a", count: 64), checkedAt: Date()))
    let snapshotEncoder = JSONEncoder()
    snapshotEncoder.dateEncodingStrategy = .iso8601
    try snapshotEncoder.encode(snapshot).write(to: root.appendingPathComponent("status.json"))
    let first = SharedTaskPreferenceChange(id: id(10), scope: "pins", base: nil, ids: [firstTask])
    let inbox = root.appendingPathComponent("task-preferences-inbox.json")
    try JSONEncoder().encode(config).write(to: root.appendingPathComponent("task-preferences-config.json"))
    let a = String(repeating: "a", count: 64)
    let b = String(repeating: "b", count: 64)
    let c = String(repeating: "c", count: 64)
    let initial = SharedTaskPreferenceReceipt(schemaVersion: 1, config: config, proof: [a],
        heads: ["pins": first], outcomes: [first.id: "applied"])
    try JSONEncoder().encode(initial).write(to: inbox)
    let drafts = DraftStore(url: root.appendingPathComponent("drafts.json"), submitted: [], background: false)
    let board = BoardStore(directory: root, reloadInterval: 0.05)
    try waitForReload(board)
    try check(board.snapshot?.revision == 1, "the normal board loaded the synthetic snapshot")
    var boardHasFocus = true
    board.watchTaskPreferences(in: store, drafts: drafts) { boardHasFocus }
    try waitForReload(board)
    try check(store.model == original, "scheduled preferences wait while the widget has keyboard focus")
    let draft = EditDraft(row: TaskLine(id: firstTask, section: "current", text: "Fixture A", url: nil),
        isNew: false, revision: 1, target: "pageTask", listID: list)
    let temporaryEdit = drafts.begin(draft, columnID: "tasks")!
    boardHasFocus = false
    try waitForReload(board)
    try check(store.model == original, "an active editor defers receipt")
    drafts.update(temporaryEdit, text: "Recovered fixture")
    drafts.release(temporaryEdit, discard: false)
    try waitForReload(board)
    try check(store.model == original, "an unsaved draft also defers receipt")
    drafts.release(temporaryEdit, discard: true)
    try waitForReload(board)
    try check(store.model.taskPins == [TaskPin(listID: list, taskID: firstTask)], "received pin resolves by ID")
    try check(store.model.density == .spacious && store.model.edgeDockWidth == 420
        && store.model.collapsedPaneIDs == ["news"] && store.model.presentationOrder?["column-order"] == ["sample"],
        "window state and unrelated order are preserved")
    store.update { $0.taskPins = [TaskPin(listID: list, taskID: secondTask)] }
    let queued = store.model.sharedTaskPreferences?.pending.first
    try check(queued?.base == first.id && queued?.ids == [secondTask], "local pin change captures its observed base")
    let concurrent = SharedTaskPreferenceChange(id: id(11), scope: "pins", base: first.id, ids: [])
    let independent = SharedTaskPreferenceChange(id: id(12), scope: "task-lists", base: nil,
                                                  ids: [secondList.lowercased(), list])
    let remote = SharedTaskPreferenceReceipt(schemaVersion: 1, config: config, proof: [a,b,c],
        heads: ["pins": concurrent, "task-lists": independent],
        outcomes: [first.id: "applied", concurrent.id: "applied", independent.id: "applied"])
    try JSONEncoder().encode(remote).write(to: inbox)
    try waitForReload(board)
    try check(store.hasSharedPreferenceConflicts && store.model.taskPins?.first?.taskID == secondTask,
        "concurrent pins preserve the local choice")
    try check(store.model.visibleTaskLists([list, secondList]) == [secondList, list],
        "independent list order merges with its native IDs")
    store.chooseSharedPreferences(keepLocal: true, snapshot: snapshot, editing: false)
    try check(!store.hasSharedPreferenceConflicts && store.model.sharedTaskPreferences?.pending.first?.base == concurrent.id,
        "explicit choice creates a new event with the current base")
    let result = store.model
    try JSONEncoder().encode(initial).write(to: inbox)
    try waitForReload(board)
    try check(store.model == result, "an older read cannot roll back synchronized preferences")
    try check(LayoutStore(url: store.url).model == result, "preferences and pending changes reload from disk")
    print("PASS shared preferences: scheduled board reload, focus deferral, active editor, saved draft, stable order, conflict, stale receipt and persistence")
}
