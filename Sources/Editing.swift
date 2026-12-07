import AppKit
import SwiftUI
import Darwin

struct TaskLine: Codable, Identifiable, Equatable {
    var id: String
    var section: String
    var text: String
    var url: String?
}
struct WorkStage: Codable, Identifiable {
    let id: String
    let title: String
    let complete: Bool
}
struct LocalEdit: Codable, Identifiable, Equatable {
    let id: String
    var sequence: Int
    let columnID: String
    let rowID: String
    let operation: String
    let section: String
    let baseText: String?
    let text: String
    let createdAt: Date
    let baseSnapshotRevision: Int
    var target: String? = nil
    var listID: String? = nil
    var baseCompleted: Bool? = nil
    var completed: Bool? = nil
    var basePageHash: String? = nil
    var parentID: String? = nil
    var undoDeleteID: String? = nil
    var restoredTask: PageTask? = nil
    var restoredIndex: Int? = nil
    var afterID: String? = nil
    var move: PageTaskMove? = nil
}
struct EditOutbox: Codable, Equatable {
    var schemaVersion = 1
    var revision = 0
    var edits: [LocalEdit] = []
}
struct EditAcknowledgement: Codable {
    let editID: String
    let status: String
    let snapshotRevision: Int
    let note: String
    let acknowledgedAt: Date
}
struct EditAcknowledgements: Codable {
    var schemaVersion = 1
    var acknowledgements: [EditAcknowledgement] = []
}
struct DismissedNotices: Codable {
    var schemaVersion = 1
    var editIDs: Set<String> = []
}
struct DisplayLine: Identifiable {
    var row: TaskLine
    var pending = false
    var conflict = false
    var id: String { row.id }
}
func editDecoder() -> JSONDecoder { let d=JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
func editEncoder() -> JSONEncoder { let e=JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted,.sortedKeys]; return e }

@MainActor final class BoardUndo: ObservableObject {
    private struct Action {
        let name: String
        let undo: () -> Bool
        let redo: () -> Bool
    }
    @Published private(set) var failure: String?
    private var actions: [Action] = []
    private var undone: [Action] = []
    var actionName: String? { actions.last?.name }
    var redoName: String? { undone.last?.name }

    func register(_ name: String, redo: @escaping () -> Bool, action: @escaping () -> Bool) {
        actions.append(Action(name: name, undo: action, redo: redo))
        if actions.count > 64 { actions.removeFirst() }
        undone.removeAll()
        failure = nil
    }

    func perform(redo: Bool = false) {
        guard let entry = redo ? undone.last : actions.last else { return }
        guard (redo ? entry.redo : entry.undo)() else {
            failure = redo ? "לא ניתן לבצע שוב ״\(entry.name)״ במצב הנוכחי" : "לא ניתן לבטל ״\(entry.name)״ במצב הנוכחי"
            return
        }
        if redo {
            undone.removeLast()
            actions.append(entry)
        } else {
            actions.removeLast()
            undone.append(entry)
        }
        failure = nil
    }
}

@MainActor final class LocalEditStore: ObservableObject {
    @Published private(set) var outbox = EditOutbox() { didSet { projection = nil } }
    @Published var acknowledgements = EditAcknowledgements() { didSet { projection = nil } }
    @Published private var dismissedNotices = DismissedNotices() { didSet { projection = nil } }
    @Published var error: String?
    @Published private(set) var writeFailed = false
    let outboxURL: URL
    let acknowledgementURL: URL
    weak var undo: BoardUndo?
    var currentSnapshot: (() -> Snapshot?)?
    private let background: Bool
    private let io = DispatchQueue(label: "batsad.edits", qos: .userInitiated)
    private var timer: Timer?
    private var diskOutbox = EditOutbox()
    private var queued: [LocalEdit] = []
    private var completions: [String: [() -> Void]] = [:]
    private var writing = false
    private var reading = false
    private var lastOutboxData: Data?
    private var lastAckData: Data?
    private var lastDismissedData: Data?
    private var projection: (revision: Int, source: [PageTaskList], results: [PageTaskList])?
    var hasUnwrittenEdits: Bool { !queued.isEmpty }
    var dismissedURL: URL { acknowledgementURL.deletingLastPathComponent().appendingPathComponent(acknowledgementURL.lastPathComponent.hasPrefix("qa-") ? "qa-dismissed-notices.json" : "dismissed-notices.json") }

    init(outboxURL: URL, acknowledgementURL: URL, background: Bool = true) {
        self.outboxURL = outboxURL
        self.acknowledgementURL = acknowledgementURL
        self.background = background
        reload(immediate: true)
        if background {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reload()
                    self?.flush()
                }
            }
        }
    }

    private struct Readback {
        var outbox: (Data, EditOutbox)?
        var acknowledgements: (Data, EditAcknowledgements)?
        var dismissed: (Data, DismissedNotices)?
    }

    func reload(immediate: Bool = false) {
        guard !reading else { return }
        let files = (outboxURL, acknowledgementURL, dismissedURL)
        let previous = (lastOutboxData, lastAckData, lastDismissedData)
        let read = {
            var result = Readback()
            if let bytes = try? Data(contentsOf: files.0), bytes != previous.0,
               let value = try? editDecoder().decode(EditOutbox.self, from: bytes), [1, 2].contains(value.schemaVersion) {
                result.outbox = (bytes, value)
            }
            if let bytes = try? Data(contentsOf: files.1), bytes != previous.1,
               let value = try? editDecoder().decode(EditAcknowledgements.self, from: bytes), value.schemaVersion == 1 {
                result.acknowledgements = (bytes, value)
            }
            if let bytes = try? Data(contentsOf: files.2), bytes != previous.2,
               let value = try? editDecoder().decode(DismissedNotices.self, from: bytes), value.schemaVersion == 1 {
                result.dismissed = (bytes, value)
            }
            return result
        }
        if immediate || !background {
            receive(read())
        } else {
            reading = true
            io.async { [weak self] in
                let result = read()
                DispatchQueue.main.async { self?.receive(result) }
            }
        }
    }

    private func receive(_ result: Readback) {
        reading = false
        if let (bytes, value) = result.outbox, bytes != lastOutboxData, value.revision >= diskOutbox.revision {
            diskOutbox = value
            lastOutboxData = bytes
            publishOutbox()
        }
        if let (bytes, value) = result.acknowledgements, bytes != lastAckData {
            lastAckData = bytes
            acknowledgements = value
        }
        if let (bytes, value) = result.dismissed, bytes != lastDismissedData {
            lastDismissedData = bytes
            dismissedNotices = value
        }
    }

    private func publishOutbox() {
        var projected = diskOutbox
        let durable = Set(projected.edits.map(\.id))
        for var edit in queued where !durable.contains(edit.id) {
            projected.schemaVersion = 2
            projected.revision += 1
            edit.sequence = projected.revision
            projected.edits.append(edit)
        }
        if projected != outbox { outbox = projected }
    }

    private nonisolated static func write(_ batch: [LocalEdit], to url: URL) throws -> (Data, EditOutbox) {
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var latest = EditOutbox()
        if FileManager.default.fileExists(atPath: url.path) {
            latest = try editDecoder().decode(EditOutbox.self, from: Data(contentsOf: url))
        }
        guard [1, 2].contains(latest.schemaVersion) else { throw CocoaError(.fileReadCorruptFile) }
        var ids = Set(latest.edits.map(\.id))
        for var edit in batch where ids.insert(edit.id).inserted {
            latest.schemaVersion = 2
            latest.revision += 1
            edit.sequence = latest.revision
            latest.edits.append(edit)
        }
        let bytes = try editEncoder().encode(latest)
        try bytes.write(to: url, options: .atomic)
        return (bytes, latest)
    }

    func whenPersisted(_ id: String, then action: @escaping () -> Void) {
        if queued.contains(where: { $0.id == id }) { completions[id, default: []].append(action) }
        else { action() }
    }

    func flush() {
        guard !writing, !queued.isEmpty else { return }
        writing = true
        let batch = queued
        let url = outboxURL
        if !background {
            finishWrite(Result { try Self.write(batch, to: url) }, batch: batch)
            return
        }
        io.async { [weak self] in
            let result = Result { try LocalEditStore.write(batch, to: url) }
            DispatchQueue.main.async { self?.finishWrite(result, batch: batch) }
        }
    }

    private func finishWrite(_ result: Result<(Data, EditOutbox), Error>, batch: [LocalEdit]) {
        writing = false
        switch result {
        case .success(let (bytes, value)):
            let saved = Set(batch.map(\.id))
            queued.removeAll { saved.contains($0.id) }
            diskOutbox = value
            lastOutboxData = bytes
            publishOutbox()
            writeFailed = false
            for edit in batch {
                completions.removeValue(forKey: edit.id)?.forEach { $0() }
            }
            flush()
        case .failure:
            writeFailed = true
        }
    }

    @discardableResult func save(columnID: String, row: TaskLine, text: String, isNew: Bool, baseRevision: Int, editID: String = UUID().uuidString) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 2000, !isNew || columnID == "tasks" else {
            error = "יש להזין טקסט קצר וברור."
            return false
        }
        if !isNew && cleaned == row.text { return true }
        return append(LocalEdit(id: editID, sequence: 0, columnID: columnID, rowID: row.id,
            operation: isNew ? "add" : "replace", section: row.section, baseText: isNew ? nil : row.text,
            text: cleaned, createdAt: Date(), baseSnapshotRevision: baseRevision))
    }

    @discardableResult func append(_ edit: LocalEdit) -> Bool {
        if outbox.edits.contains(where: { $0.id == edit.id }) { return true }
        queued.append(edit)
        error = nil
        publishOutbox()
        flush()
        return background || !writeFailed
    }

    func pending(target:String,revision:Int) -> [LocalEdit] {
        let acks=Dictionary(acknowledgements.acknowledgements.map { ($0.editID,$0) },uniquingKeysWith:{ _,n in n })
        let selected=outbox.edits.filter { $0.target==target }
        func key(_ e:LocalEdit)->String {
            let field=["setCompleted":"completed","move":"placement"][e.operation] ?? "text"
            return (e.listID ?? e.columnID)+"/"+e.rowID+"/"+field
        }
        var through:[String:Int]=[:]
        for e in selected { if let a=acks[e.id],a.status=="applied",revision>=a.snapshotRevision { through[key(e)]=max(through[key(e)] ?? 0,e.sequence) } }
        return selected.filter { edit in
            edit.sequence>(through[key(edit)] ?? 0) && !(acks[edit.id]?.status=="conflict" && dismissedNotices.editIDs.contains(edit.id))
        }.sorted { $0.sequence<$1.sequence }
    }
    func isConflict(_ id:String)->Bool { acknowledgements.acknowledgements.last(where: { $0.editID==id })?.status=="conflict" }
    func columnTitle(_ column:WorkColumn,revision:Int)->String { pending(target:"columnTitle",revision:revision).last(where:{ $0.columnID==column.id })?.text ?? column.title }
    func lists(_ source:[PageTaskList],revision:Int)->[PageTaskList] {
        if let projection, projection.revision == revision, projection.source == source { return projection.results }
        var lists=source
        let listEdits=pending(target:"pageList",revision:revision)
        let taskEdits=pending(target:"pageTask",revision:revision)
        for e in listEdits+taskEdits.filter({ $0.operation != "move" }) {
            if let id=e.listID,!lists.contains(where:{ $0.id==id }) { lists.append(PageTaskList(id:id,title:"עריכות שמורות · מקור שהשתנה",items:[])) }
        }
        for e in listEdits { if let i=lists.firstIndex(where:{ $0.id==e.listID }) { lists[i].title=e.text } }
        let reversedDeletes = Set(taskEdits.filter { $0.operation == "undoDelete" && !isConflict($0.id) }.compactMap(\.undoDeleteID))
        for e in taskEdits {
            guard let i=lists.firstIndex(where:{ $0.id==e.listID }) else { continue }
            if e.operation=="move" {
                if !isConflict(e.id) {
                    _ = e.move?.apply(rowID:e.rowID,sourceIndex:i,to:&lists)
                } else if let row=lists[i].items.firstIndex(where:{$0.id==e.rowID}) {
                    lists[i].items[row].conflict=true
                }
                continue
            }
            if e.operation == "delete" && reversedDeletes.contains(e.id) { continue }
            if e.operation=="delete" && !isConflict(e.id) {
                lists[i].items.removeAll { $0.id==e.rowID }
                continue
            }
            if e.operation == "undoDelete" {
                if !lists[i].items.contains(where: { $0.id == e.rowID }), var restored = e.restoredTask {
                    restored.pending = true
                    restored.conflict = isConflict(e.id)
                    restored.missingSource = restored.conflict
                    let index = max(0, min(e.restoredIndex ?? lists[i].items.count, lists[i].items.count))
                    lists[i].items.insert(restored, at: index)
                }
                continue
            }
            if !lists[i].items.contains(where:{ $0.id==e.rowID }) {
                // The snapshot may show a move before its acknowledgements arrive.
                if lists.contains(where:{ $0.id != e.listID && $0.items.contains(where:{ $0.id==e.rowID && !$0.missingSource }) }) { continue }
                let new=PageTask(id:e.rowID,text:e.operation=="setCompleted" ? e.text:e.baseText ?? e.text,completed:e.baseCompleted ?? false,parentID:e.parentID,pending:true,conflict:e.operation != "add",missingSource:e.operation != "add")
                let rows=lists[i].items
                if let after=e.afterID, let anchor=rows.first(where:{$0.id==after}), anchor.parentID==e.parentID,
                   let index=PageTaskTree(rows).endOfBranch(after,in:rows) {
                    lists[i].items.insert(new,at:index)
                } else {
                    lists[i].items.append(new)
                }
            }
            guard let j=lists[i].items.firstIndex(where:{ $0.id==e.rowID }) else { continue }
            if e.operation=="setCompleted",let value=e.completed { lists[i].items[j].completed=value }
            else {
                lists[i].items[j].text=e.text
                if e.operation=="makeCheckable" { lists[i].items[j].checkable=true;lists[i].items[j].completed=false }
            }
            lists[i].items[j].pending=true
            lists[i].items[j].conflict=lists[i].items[j].conflict || isConflict(e.id)
        }
        projection = (revision, source, lists)
        return lists
    }
    func saveDraft(_ draft:EditDraft,columnID:String,text:String,editID:String = UUID().uuidString)->Bool {
        guard let target=draft.target else {
            var row=draft.row;if let base=draft.baseText { row.text=base }
            return save(columnID:columnID,row:row,text:text,isNew:draft.isNew,baseRevision:draft.revision,editID:editID)
        }
        let isTask=target=="pageTask"
        let cleaned=isTask ? Self.cleanTaskText(text) : text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard isTask ? Self.validTaskText(cleaned) : (!cleaned.isEmpty && cleaned.count<=120 && !cleaned.contains("\n") && !cleaned.contains("\r")) else {
            error="יש להזין טקסט שאינו ריק, עד 120 תווים בכותרת או 2,000 במשימה."
            return false
        }
        if draft.parentID != nil || draft.afterID != nil {
            guard isTask,draft.isNew,draft.parentID != draft.row.id,draft.afterID != draft.row.id else { return false }
        }
        if !draft.isNew && draft.baseText == nil && cleaned==draft.row.text { return true }
        let edit = LocalEdit(id: editID, sequence: 0, columnID: columnID, rowID: draft.row.id,
            operation: draft.isNew ? "add" : isTask ? "replace" : "rename", section: "current",
            baseText: draft.isNew ? nil : draft.baseText ?? draft.row.text, text: cleaned, createdAt: Date(),
            baseSnapshotRevision: draft.revision, target: target, listID: draft.listID, basePageHash: draft.pageHash,
            parentID: draft.parentID, afterID: draft.afterID)
        guard append(edit) else { return false }
        if isTask, let listID = draft.listID {
            if draft.isNew {
                registerCreation(listID: listID, id: draft.row.id, text: cleaned)
            } else {
                let before = draft.row.text
                undo?.register("עריכת משימה", redo: { [weak self] in
                    self?.replaceTask(listID: listID, id: draft.row.id, from: before, to: cleaned) ?? false
                }) { [weak self] in self?.replaceTask(listID: listID, id: draft.row.id, from: cleaned, to: before) ?? false }
            }
        }
        return true
    }

    private func replaceTask(listID: String, id: String, from expected: String, to text: String) -> Bool {
        guard let snapshot = currentSnapshot?(), let hash = snapshot.taskPage?.hash,
              let task = liveTask(id, in: listID, snapshot: snapshot), task.text == expected else { return false }
        return append(LocalEdit(id: UUID().uuidString, sequence: 0, columnID: "tasks", rowID: id, operation: "replace",
            section: "current", baseText: expected, text: text, createdAt: Date(), baseSnapshotRevision: snapshot.revision,
            target: "pageTask", listID: listID, basePageHash: hash))
    }

    private func liveTask(_ id: String, in listID: String, snapshot: Snapshot) -> PageTask? {
        lists(snapshot.taskLists ?? [], revision: snapshot.revision).first(where: { $0.id == listID })?
            .items.first { $0.id == id && !$0.missingSource && !$0.conflict }
    }

    private func registerCreation(listID: String, id: String, text: String) {
        var deletion: Deletion?
        undo?.register("הוספת משימה", redo: { [weak self] in
            guard let self, let deletion else { return false }
            return self.restore(deletion)
        }) { [weak self] in
            guard let self, let snapshot = self.currentSnapshot?(),
                  let task = self.liveTask(id, in: listID, snapshot: snapshot), task.text == text,
                  !task.completed else { return false }
            guard let next = self.enqueueDeletion(task, listID: listID, snapshot: snapshot) else { return false }
            deletion = next
            return true
        }
    }
    private static func cleanTaskText(_ text:String)->String {
        text.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
            .trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private static func validTaskText(_ text:String)->Bool {
        !text.isEmpty && text.unicodeScalars.count<=2000 && text.unicodeScalars.allSatisfy { $0.value==10 || $0.value>=32 }
    }
    func makeCheckable(_ task:PageTask,listID:String,revision:Int,pageHash:String?,text:String,editID:String = UUID().uuidString)->Bool {
        let clean=Self.cleanTaskText(text)
        guard task.checkable==false,!task.missingSource,let pageHash,Self.validTaskText(clean) else { return false }
        return append(LocalEdit(id:editID,sequence:0,columnID:"tasks",rowID:task.id,operation:"makeCheckable",
            section:"current",baseText:task.text,text:clean,createdAt:Date(),baseSnapshotRevision:revision,target:"pageTask",listID:listID,basePageHash:pageHash))
    }
    func moveTask(_ id: String, from sourceID: String, to destinationID: String, under parentID: String? = nil,
                  placement: TaskPlacement? = nil, snapshot: Snapshot, currentSnapshot: @escaping () -> Snapshot?) -> Bool {
        let displayed = lists(snapshot.taskLists ?? [], revision: snapshot.revision)
        guard let source = displayed.first(where: { $0.id == sourceID }),
              let task = source.items.first(where: { $0.id == id }),
              let destination = displayed.first(where: { $0.id == destinationID }) else { return false }
        let siblings = source.items.filter { $0.parentID == task.parentID && !$0.missingSource }
        let original = TaskPlacement(parentID: task.parentID, beforeID: siblings.drop(while: { $0.id != id }).dropFirst().first?.id)
        let firstRoot = destination.items.first { $0.parentID == nil && !$0.missingSource }?.id
        let final = placement ?? TaskPlacement(parentID: parentID, beforeID: parentID == nil ? firstRoot : nil)
        let branch = Set(PageTaskTree(source.items).branch(id, in: source.items).map(\.id))
        guard enqueueMove(task, from: sourceID, to: destinationID, placement: final, branch: branch,
                          snapshot: snapshot, displayed: displayed) else { return false }

        func replay(_ store: LocalEditStore, from origin: String, to goal: String, expectedParent: String?, placement: TaskPlacement) -> Bool {
            guard let current = currentSnapshot(), let currentTask = store.liveTask(id, in: origin, snapshot: current),
                  currentTask.parentID == expectedParent else { return false }
            return store.enqueueMove(currentTask, from: origin, to: goal, placement: placement, branch: branch,
                                     snapshot: current, displayed: store.lists(current.taskLists ?? [], revision: current.revision))
        }
        undo?.register(sourceID == destinationID ? "הזחת משימה" : "העברת משימה", redo: { [weak self] in
            guard let self else { return false }
            return replay(self, from: sourceID, to: destinationID, expectedParent: original.parentID, placement: final)
        }) { [weak self] in
            guard let self else { return false }
            return replay(self, from: destinationID, to: sourceID, expectedParent: final.parentID, placement: original)
        }
        return true
    }

    private func enqueueMove(_ task: PageTask, from sourceID: String, to destinationID: String, placement: TaskPlacement,
                             branch expectedIDs: Set<String>, snapshot: Snapshot, displayed: [PageTaskList]) -> Bool {
        guard let hash = snapshot.taskPage?.hash, snapshot.taskLists?.contains(where: { $0.id == destinationID }) == true,
              let index = displayed.firstIndex(where: { $0.id == sourceID }),
              task.checkable != false, !task.missingSource, !task.conflict else { return false }
        let rows = displayed[index].items
        let branch = PageTaskTree(rows).branch(task.id, in: rows).map(\.id)
        guard Set(branch) == expectedIDs else { return false }
        let move = PageTaskMove(destinationListID: destinationID, sourceParentID: task.parentID,
                                parentID: placement.parentID, beforeID: placement.beforeID, branchIDs: branch)
        var preview = displayed
        guard move.apply(rowID: task.id, sourceIndex: index, to: &preview) else { return false }
        return append(LocalEdit(id: UUID().uuidString, sequence: 0, columnID: "tasks", rowID: task.id,
            operation: "move", section: "current", baseText: task.text, text: task.text, createdAt: Date(),
            baseSnapshotRevision: snapshot.revision, target: "pageTask", listID: sourceID, basePageHash: hash, move: move))
    }

    private struct Deletion {
        let edit: LocalEdit
        let row: PageTask
        let index: Int
    }

    private func enqueueDeletion(_ task: PageTask, listID: String, snapshot: Snapshot) -> Deletion? {
        let displayed = lists(snapshot.taskLists ?? [], revision: snapshot.revision)
        guard task.checkable != false, !task.missingSource, !task.conflict, let hash = snapshot.taskPage?.hash,
              let list = displayed.first(where: { $0.id == listID }),
              let index = list.items.firstIndex(where: {
                  $0.id == task.id && $0.text == task.text && $0.completed == task.completed && $0.parentID == task.parentID
              }),
              !list.items.contains(where: { $0.parentID == task.id }) else { return nil }
        let edit = LocalEdit(id: UUID().uuidString, sequence: 0, columnID: "tasks", rowID: task.id, operation: "delete",
            section: "current", baseText: task.text, text: task.text, createdAt: Date(), baseSnapshotRevision: snapshot.revision,
            target: "pageTask", listID: listID, baseCompleted: task.completed, basePageHash: hash)
        return append(edit) ? Deletion(edit: edit, row: list.items[index], index: index) : nil
    }

    private func restore(_ deletion: Deletion) -> Bool {
        let original = deletion.edit
        guard !isConflict(original.id) else { return false }
        return append(LocalEdit(id: UUID().uuidString, sequence: 0, columnID: "tasks", rowID: original.rowID,
            operation: "undoDelete", section: "current", baseText: original.baseText, text: original.text, createdAt: Date(),
            baseSnapshotRevision: original.baseSnapshotRevision, target: "pageTask", listID: original.listID,
            baseCompleted: original.baseCompleted, basePageHash: original.basePageHash, undoDeleteID: original.id,
            restoredTask: deletion.row, restoredIndex: deletion.index))
    }

    func deleteTask(_ task: PageTask, listID: String, snapshot: Snapshot) -> Bool {
        guard !task.pending, let first = enqueueDeletion(task, listID: listID, snapshot: snapshot) else { return false }
        var deletion = first
        undo?.register("מחיקה", redo: { [weak self] in
            guard let self, let latest = self.currentSnapshot?(),
                  let current = self.liveTask(task.id, in: listID, snapshot: latest), current.text == task.text,
                  current.completed == task.completed, current.parentID == task.parentID,
                  let next = self.enqueueDeletion(current, listID: listID, snapshot: latest) else { return false }
            deletion = next
            return true
        }) { [weak self] in self?.restore(deletion) ?? false }
        return true
    }

    func toggle(_ task: PageTask, listID: String, snapshot: Snapshot) -> Bool {
        guard queueCompletion(task, listID: listID, snapshot: snapshot) else { return false }
        let done = !task.completed
        undo?.register(done ? "סימון משימה כהושלמה" : "החזרת משימה פתוחה", redo: { [weak self] in
            self?.reverseCompletion(id: task.id, listID: listID, when: !done) ?? false
        }) { [weak self] in self?.reverseCompletion(id: task.id, listID: listID, when: done) ?? false }
        return true
    }

    private func reverseCompletion(id: String, listID: String, when expected: Bool) -> Bool {
        guard let snapshot = currentSnapshot?(), let task = liveTask(id, in: listID, snapshot: snapshot),
              task.completed == expected else { return false }
        return queueCompletion(task, listID: listID, snapshot: snapshot)
    }

    private func queueCompletion(_ task: PageTask, listID: String, snapshot: Snapshot) -> Bool {
        guard task.checkable != false, !task.missingSource, !task.conflict, let hash = snapshot.taskPage?.hash else { return false }
        return append(LocalEdit(id: UUID().uuidString, sequence: 0, columnID: "tasks", rowID: task.id,
            operation: "setCompleted", section: "current", baseText: nil, text: task.text, createdAt: Date(),
            baseSnapshotRevision: snapshot.revision, target: "pageTask", listID: listID,
            baseCompleted: task.completed, completed: !task.completed, basePageHash: hash))
    }

    func rows(_ column:WorkColumn,revision:Int) -> [DisplayLine] {
        var lines=(column.items ?? (column.current.enumerated().map { TaskLine(id:"\(column.id)-current-\($0.offset)",section:"current",text:$0.element,url:nil) } + column.next.enumerated().map { TaskLine(id:"\(column.id)-next-\($0.offset)",section:"next",text:$0.element,url:nil) })).map { DisplayLine(row:$0) }
        let acks=Dictionary(acknowledgements.acknowledgements.map { ($0.editID,$0) },uniquingKeysWith:{ _,new in new })
        let columnEdits=outbox.edits.filter { $0.columnID==column.id && $0.target == nil }
        var appliedThrough:[String:Int]=[:]
        for edit in columnEdits {
            if let ack=acks[edit.id],ack.status=="applied",revision>=ack.snapshotRevision { appliedThrough[edit.rowID]=max(appliedThrough[edit.rowID] ?? 0,edit.sequence) }
        }
        for edit in columnEdits.sorted(by:{ $0.sequence<$1.sequence }) {
            if edit.sequence <= (appliedThrough[edit.rowID] ?? 0) { continue }
            if let ack=acks[edit.id],ack.status=="applied",revision>=ack.snapshotRevision { continue }
            let conflict=acks[edit.id]?.status=="conflict"
            if let index=lines.firstIndex(where: { $0.id==edit.rowID }) {
                lines[index].row.text=edit.text; lines[index].pending=true; lines[index].conflict=conflict
            } else { lines.append(DisplayLine(row:TaskLine(id:edit.rowID,section:edit.section,text:edit.text,url:nil),pending:true,conflict:conflict)) }
        }
        return lines
    }
}
private struct BoardContentWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 420 }
extension EnvironmentValues {
    var boardContentWidth: CGFloat {
        get { self[BoardContentWidthKey.self] }
        set { self[BoardContentWidthKey.self] = newValue }
    }
}
struct BoardScaleKey: EnvironmentKey { static let defaultValue:CGFloat = 1 }
extension EnvironmentValues { var boardScale:CGFloat { get { self[BoardScaleKey.self] } set { self[BoardScaleKey.self]=newValue } } }
struct BoardFont: ViewModifier {
    let size:CGFloat; var weight:Font.Weight = .regular
    @Environment(\.boardScale) var scale
    func body(content:Content) -> some View { content.font(.system(size:size*scale,weight:weight)) }
}
extension View { func boardFont(_ size:CGFloat,weight:Font.Weight = .regular) -> some View { modifier(BoardFont(size:size,weight:weight)) } }
// Explicit paragraph embedding prevents an initial Latin product name from changing Hebrew direction.
func rtl(_ text:String) -> String { text.components(separatedBy:"\n").map { "\u{202B}"+$0+"\u{202C}" }.joined(separator:"\n") }
func safeURL(_ value:String?) -> URL? {
    guard let value,let url=URL(string:value),["https","http"].contains(url.scheme?.lowercased() ?? ""),let host=url.host,!host.isEmpty,url.user==nil,url.password==nil else { return nil }; return url
}
struct RTLTextEditor: NSViewRepresentable {
    @Binding var text:String
    var compact=false
    var size:CGFloat=13
    var weight:NSFont.Weight = .regular
    var isVisible=true
    var submit:(()->Void)? = nil
    var cancel:(()->Void)? = nil
    var indent:(()->Bool)? = nil
    var outdent:(()->Bool)? = nil
    var backspaceAtStart:(()->Bool)? = nil
    private var font:NSFont { .systemFont(ofSize:size,weight:weight) }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context:Context) -> NSScrollView {
        let scroll=NSTextView.scrollableTextView(); let view=scroll.documentView as! NSTextView
        let paragraph=NSMutableParagraphStyle(); paragraph.alignment = .right; paragraph.baseWritingDirection = .rightToLeft
        view.delegate=context.coordinator; view.isRichText=false; view.allowsUndo=true
        view.isEditable=isVisible; view.isSelectable=isVisible; view.font=font
        view.defaultParagraphStyle=paragraph; view.alignment = .right; view.baseWritingDirection = .rightToLeft; view.textColor = .labelColor
        view.backgroundColor = .clear; view.drawsBackground=false
        view.textContainerInset=compact ? NSSize(width:3,height:4) : NSSize(width:8,height:8)
        view.isAutomaticQuoteSubstitutionEnabled=false; view.string=text
        scroll.drawsBackground=false; scroll.autohidesScrollers=true; scroll.scrollerStyle = .overlay
        if submit != nil {
            view.setAccessibilityLabel("עריכת טקסט")
            DispatchQueue.main.async { [weak view, weak coordinator=context.coordinator] in
                guard let view, coordinator?.parent.isVisible==true, let window=view.window else { return }
                window.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location:view.string.utf16.count,length:0))
            }
        }
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        context.coordinator.parent=self
        let view=scroll.documentView as! NSTextView
        view.isEditable=isVisible; view.isSelectable=isVisible
        if !isVisible && view.window?.firstResponder===view { view.window?.makeFirstResponder(nil) }
        if !view.hasMarkedText() && view.string != text { view.string=text }
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:NSScrollView,context:Context)->CGSize? {
        guard compact,let width=proposal.width,width.isFinite else { return nil }
        let bounds=(text+"\u{200b}").boundingRect(with:NSSize(width:max(1,width-16),height:CGFloat.greatestFiniteMagnitude),
            options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font])
        return CGSize(width:width,height:min(120,max(23,ceil(bounds.height)+10)))
    }
    class Coordinator:NSObject,NSTextViewDelegate {
        var parent:RTLTextEditor
        init(_ parent:RTLTextEditor) { self.parent=parent }
        func textDidChange(_ notification:Notification) { if parent.isVisible,let view=notification.object as? NSTextView { parent.text=view.string } }
        func textView(_ view:NSTextView,doCommandBy selector:Selector)->Bool {
            guard parent.isVisible else { return true }
            guard !view.hasMarkedText() else { return false }
            if selector == #selector(NSResponder.cancelOperation(_:)),let cancel=parent.cancel { cancel();return true }
            guard let submit=parent.submit else { return false }
            let modifiers=NSApp.currentEvent?.modifierFlags.intersection([.shift,.command,.option,.control]) ?? []
            if parent.compact && selector == #selector(NSResponder.insertTab(_:)) {
                if modifiers.isEmpty && parent.indent?()==true { return true }
                view.window?.selectNextKeyView(view)
                return true
            }
            if selector == #selector(NSResponder.insertBacktab(_:)), parent.compact {
                if parent.outdent?() != true { view.window?.selectPreviousKeyView(view) }
                return true
            }
            if selector == #selector(NSResponder.deleteBackward(_:)), modifiers.isEmpty,
               view.selectedRange() == NSRange(location: 0, length: 0), parent.backspaceAtStart?() == true {
                return true
            }
            guard selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.insertLineBreak(_:)) ||
                selector == NSSelectorFromString("insertNewlineIgnoringFieldEditor:") else { return false }
            if modifiers == .shift {
                view.insertText("\n",replacementRange:view.selectedRange())
                return true
            }
            guard modifiers.isEmpty else { return false }
            parent.text=view.string
            submit()
            return true
        }
    }
}
struct EditDraft:Codable, Identifiable {
    let row:TaskLine
    let isNew:Bool
    let revision:Int
    var baseText:String? = nil
    var target:String? = nil
    var listID:String? = nil
    var pageHash:String? = nil
    var parentID:String? = nil
    var afterID:String? = nil
    var id:String { row.id }
}
struct EditLinePopover:View {
    let draft:EditDraft
    let save:(String)->Bool
    let cancel:()->Void
    let draftChanged:(String)->Void
    let nextTask:(()->Void)?
    let restored:Bool
    @State var text:String
    @State var failed=false
    init(draft:EditDraft,initialText:String?=nil,restored:Bool=false,save:@escaping(String)->Bool,cancel:@escaping()->Void,draftChanged:@escaping(String)->Void={_ in},nextTask:(()->Void)?=nil) {
        self.draft=draft;self.save=save;self.cancel=cancel;self.draftChanged=draftChanged;self.restored=restored;self.nextTask=nextTask
        _text=State(initialValue:initialText ?? draft.row.text)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(restored ? "המשך טיוטה" : draft.isNew ? "הוספת משימה":["pageList","columnTitle"].contains(draft.target ?? "") ? "עריכת כותרת":"עריכת השורה").font(.system(size:15,weight:.semibold))
            if let base=draft.baseText,base != draft.row.text {
                Text(rtl("המקור השתנה במקביל: "+base)).font(.system(size:10)).foregroundStyle(.orange).lineLimit(3)
            }
            RTLTextEditor(text:Binding(get:{text},set:{ value in text=value;draftChanged(value) }),
                          submit:nextTask == nil ? nil : saveAndContinue,cancel:nextTask == nil ? nil : cancel)
                .frame(height:105).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
            Text(failed ? "השמירה לא הצליחה. אפשר לנסות שוב.":"נשמר מיד בלוח. dot תקבל את העדכון בסנכרון הבא כשהמק זמין.")
                .font(.system(size:10)).foregroundStyle(failed ? Color.red:Color.secondary).fixedSize(horizontal:false,vertical:true)
            HStack { Button(restored ? "מחיקת טיוטה":"ביטול",action:cancel); Spacer(); Button("שמירה") { failed = !save(text) }.buttonStyle(.borderedProminent).disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) }
        }.padding(16).frame(width:340).environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
    }
    private func saveAndContinue() {
        if draft.isNew && text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { cancel();return }
        failed = !save(text)
        if !failed { nextTask?() }
    }
}
struct EditableRows:View {
    let title:String
    let lines:[DisplayLine]
    let next:Bool
    let columnID:String
    let context:(TaskLine)->EditDraft
    @Environment(\.boardScale) var scale
    var body:some View {
        VStack(alignment:.leading,spacing:5*scale) {
            Text(rtl(title)).boardFont(9,weight:.medium).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
            ForEach(lines) { line in
                HStack(alignment:.top,spacing:5*scale) {
                    Image(systemName:next ? "arrow.left":"circle.fill").boardFont(next ? 7:3,weight:.medium).foregroundStyle(next ? mint:Color.secondary).frame(width:7*scale,height:13*scale)
                    InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,columnID:columnID,context:context(line.row))
                }.contextMenu { if let url=safeURL(line.row.url) { Link("פתיחת המקור",destination:url) } }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

@MainActor func runEditTests() throws {
    func check(_ condition:Bool,_ message:String) throws { if !condition { throw NSError(domain:"EditTests",code:1,userInfo:[NSLocalizedDescriptionKey:message]) } }
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent("dot-edit-tests-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let store=LocalEditStore(outboxURL:directory.appendingPathComponent("outbox.json"),acknowledgementURL:directory.appendingPathComponent("acks.json"),background:false)
    let snapshot=try decodeSnapshot(Data(contentsOf:statusURL)); let column=snapshot.columns.first { $0.id=="tasks" }!
    let original=store.rows(column,revision:snapshot.revision).first!.row
    try check(store.save(columnID:"tasks",row:original,text:"בדיקת עריכה",isNew:false,baseRevision:snapshot.revision),"save")
    try check(store.rows(column,revision:snapshot.revision).first?.row.text == "בדיקת עריכה","immediate overlay")
    let edit=store.outbox.edits[0]
    try check(edit.baseText==original.text && edit.sequence==1,"base text and sequence")
    let restored=LocalEditStore(outboxURL:store.outboxURL,acknowledgementURL:store.acknowledgementURL,background:false)
    try check(restored.outbox.edits.count==1,"persistence")
    let added=TaskLine(id:"user-test",section:"next",text:"",url:nil)
    try check(store.save(columnID:"tasks",row:added,text:"שורה חדשה",isNew:true,baseRevision:snapshot.revision),"add")
    try check(store.rows(column,revision:snapshot.revision).last?.row.id=="user-test","addition visible")
    var acks=EditAcknowledgements()
    acks.acknowledgements=[EditAcknowledgement(editID:edit.id,status:"applied",snapshotRevision:snapshot.revision+1,note:"applied",acknowledgedAt:Date())]
    try editEncoder().encode(acks).write(to:store.acknowledgementURL,options:.atomic);store.reload()
    try check(store.rows(column,revision:snapshot.revision).first?.pending == true,"future acknowledgement waits for source revision")
    try check(store.rows(column,revision:snapshot.revision+1).first?.pending == false,"applied acknowledgement clears overlay at matching revision")
    acks.acknowledgements=[EditAcknowledgement(editID:edit.id,status:"conflict",snapshotRevision:snapshot.revision+1,note:"changed remotely",acknowledgedAt:Date())]
    try editEncoder().encode(acks).write(to:store.acknowledgementURL,options:.atomic);store.reload()
    let conflict=store.rows(column,revision:snapshot.revision+1).first!
    try check(conflict.conflict && conflict.row.text=="בדיקת עריכה","conflict retains local text visibly")
    try check(store.save(columnID:"tasks",row:original,text:"תיקון לאחר התנגשות",isNew:false,baseRevision:snapshot.revision+1),"correct conflict")
    let correction=store.outbox.edits.last!
    acks.acknowledgements.append(EditAcknowledgement(editID:correction.id,status:"applied",snapshotRevision:snapshot.revision+2,note:"resolved",acknowledgedAt:Date()))
    try editEncoder().encode(acks).write(to:store.acknowledgementURL,options:.atomic);store.reload()
    try check(store.rows(column,revision:snapshot.revision+2).first?.pending == false,"later applied edit supersedes old conflict")
    try check(!store.save(columnID:"tasks",row:added,text:"  ",isNew:true,baseRevision:snapshot.revision),"empty edit rejected")
    try check(!store.save(columnID:"crm",row:added,text:"test",isNew:true,baseRevision:snapshot.revision),"new rows restricted to Tasks")
    try check(safeURL("javascript:alert(1)")==nil && safeURL("https://user:secret@example.com")==nil,"unsafe links blocked")
    let page=PageTaskList(id:"office",title:"משרד",items:[PageTask(id:"task-a",text:"משימה",completed:false)])
    let titleDraft=EditDraft(row:TaskLine(id:"title",section:"current",text:column.title,url:nil),isNew:false,revision:snapshot.revision,target:"columnTitle")
    try check(store.saveDraft(titleDraft,columnID:"tasks",text:"הכותרת שלי"),"column title saved")
    try check(store.outbox.schemaVersion==2 && store.columnTitle(column,revision:snapshot.revision)=="הכותרת שלי","v2 title overlay")
    let renameDraft=EditDraft(row:TaskLine(id:"title",section:"current",text:page.title,url:nil),isNew:false,revision:snapshot.revision,target:"pageList",listID:page.id,pageHash:"hash-a")
    try check(store.saveDraft(renameDraft,columnID:"tasks",text:"משרד חדש"),"list title saved")
    let textDraft=EditDraft(row:TaskLine(id:"task-a",section:"current",text:"משימה",url:nil),isNew:false,revision:snapshot.revision,target:"pageTask",listID:page.id,pageHash:"hash-a")
    try check(store.saveDraft(textDraft,columnID:"tasks",text:"תוכן מעודכן"),"page text saved")
    let textEdit=store.outbox.edits.last!
    let list=store.lists([page],revision:snapshot.revision)[0]
    try check(list.title=="משרד חדש" && list.items[0].text=="תוכן מעודכן" && list.items[0].pending,"page overlays")
    try check(store.toggle(list.items[0],listID:page.id,snapshot:snapshot),"checkbox saved")
    let checkboxEdit=store.outbox.edits.last!
    try check(store.lists([page],revision:snapshot.revision)[0].items[0].completed,"checkbox immediate")
    acks.acknowledgements.append(EditAcknowledgement(editID:checkboxEdit.id,status:"applied",snapshotRevision:snapshot.revision,note:"check saved",acknowledgedAt:Date()))
    try editEncoder().encode(acks).write(to:store.acknowledgementURL,options:.atomic);store.reload()
    try check(store.pending(target:"pageTask",revision:snapshot.revision).contains(where:{ $0.id==textEdit.id }),"checkbox acknowledgement must not suppress pending text")
    let addition=EditDraft(row:TaskLine(id:"new-page-row",section:"current",text:"",url:nil),isNew:true,revision:snapshot.revision,target:"pageTask",listID:page.id,pageHash:"hash-a")
    try check(store.saveDraft(addition,columnID:"tasks",text:"תוספת"),"new Page task")
    try check(store.lists([page],revision:snapshot.revision)[0].items.last?.id=="new-page-row","new Page row visible")
    let fresh=LocalEditStore(outboxURL:store.outboxURL,acknowledgementURL:store.acknowledgementURL,background:false)
    try check(fresh.outbox.schemaVersion==2 && fresh.outbox.edits.count==store.outbox.edits.count,"v2 reload persistence")
    try check(!store.toggle(PageTask(id:"context",text:"הקשר",completed:false,checkable:false),listID:page.id,snapshot:snapshot),"noncheckbox context protected")
    try check(store.rows(column,revision:snapshot.revision).allSatisfy { $0.id != "title" && $0.id != "task-a" },"Page/title ops do not corrupt legacy rows")
    let conflictingDraft=EditDraft(row:TaskLine(id:"task-a",section:"current",text:"התוכן שלי",url:nil),isNew:false,revision:snapshot.revision,baseText:"מקור חדש",target:"pageTask",listID:page.id,pageHash:"hash-new")
    let previousCount=store.outbox.edits.count
    try check(store.saveDraft(conflictingDraft,columnID:"tasks",text:"התוכן שלי"),"keep local text when reconciling")
    try check(store.outbox.edits.count==previousCount+1 && store.outbox.edits.last?.baseText=="מקור חדש","conflict resubmission has new canonical base")
    let orphans=store.lists([],revision:snapshot.revision)
    try check(orphans.contains { $0.items.contains { $0.id=="task-a" && $0.missingSource && $0.conflict && $0.text=="התוכן שלי" } },"missing source retains visible proposal")
    let dismissedID=store.outbox.edits.last!.id
    acks.acknowledgements.append(EditAcknowledgement(editID:dismissedID,status:"conflict",snapshotRevision:snapshot.revision,note:"orphan",acknowledgedAt:Date()))
    try editEncoder().encode(acks).write(to:store.acknowledgementURL,options:.atomic)
    try editEncoder().encode(DismissedNotices(editIDs:[dismissedID,textEdit.id])).write(to:store.dismissedURL,options:.atomic)
    store.reload()
    let pendingIDs=store.pending(target:"pageTask",revision:snapshot.revision).map(\.id)
    try check(!pendingIDs.contains(dismissedID) && pendingIDs.contains(textEdit.id),"dismiss only the explicitly acknowledged conflict; keep pending edits")
    try check(store.saveDraft(textDraft,columnID:"tasks",text:"שורה\nנוספת"),"multiline task saved to the outbox")
    try check(store.lists([page],revision:snapshot.revision)[0].items[0].text=="שורה\nנוספת","multiline task displayed with its line break")
    let context=PageTask(id:"context-test",text:"טקסט לפני",completed:false,checkable:false)
    try check(store.makeCheckable(context,listID:page.id,revision:snapshot.revision,pageHash:"hash-a",text:"טקסט משימה"),"conversion edit recorded")
    let converted=store.lists([PageTaskList(id:page.id,title:page.title,items:[context])],revision:snapshot.revision)[0].items.first(where:{$0.id==context.id})
    try check(converted?.checkable==true && converted?.completed==false && converted?.text=="טקסט משימה","conversion displays new circle and edited text")
    let draftFile = directory.appendingPathComponent("drafts.json")
    let draftStore = DraftStore(url: draftFile, submitted: [], background: false)
    let childContext = EditDraft(row:TaskLine(id:UUID().uuidString,section:"current",text:"",url:nil),
                                 isNew:true,revision:snapshot.revision,target:"pageTask",listID:page.id,
                                 pageHash:String(repeating:"a",count:64),parentID:context.id)
    let session = draftStore.begin(childContext, columnID:"tasks")!
    let editCount = store.outbox.edits.count
    draftStore.update(session,text:"טיוטה שלא נשלחה")
    try check(draftStore.available.isEmpty && store.outbox.edits.count == editCount,"typing stays out of the outbox")
    let reopened = DraftStore(url:draftFile,submitted:[])
    let restoredDraft = reopened.available.first
    try check(restoredDraft?.id == session.id && restoredDraft?.text == "טיוטה שלא נשלחה" && restoredDraft?.context.parentID == childContext.parentID,
              "restart recovers the exact text and nested target")
    try check(store.saveDraft(childContext,columnID:"tasks",text:"טיוטה שלא נשלחה",editID:session.id),"explicit draft save")
    try check(store.saveDraft(childContext,columnID:"tasks",text:"טיוטה שלא נשלחה",editID:session.id) && store.outbox.edits.count == editCount + 1,"draft save is idempotent across a crash")
    try check(DraftStore(url:draftFile,submitted:Set(store.outbox.edits.map(\.id))).available.isEmpty,"a submitted draft is not offered again")
    print("PASS draft recovery: local persistence, frozen parent and source, idempotent save, submitted draft suppression")
    print("PASS 34 edit tests (v1 and Page v2): save, overlay, base version, persistence, add, pending receipt, applied receipt, conflict retention, empty guard, column guard, safe links, isolated files")
}

@MainActor func runInteractionTests() throws {
    func check(_ ok: @autoclosure () -> Bool, _ detail: String) throws {
        if !ok() { throw NSError(domain: "InteractionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: detail]) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = root.appendingPathComponent("edits.json")
    let edits = LocalEditStore(outboxURL: journal, acknowledgementURL: root.appendingPathComponent("acks.json"))
    let undo = BoardUndo()
    edits.undo = undo
    let row = PageTask(id: UUID().uuidString, text: "בדיקה", completed: false)
    let list = PageTaskList(id: UUID().uuidString, title: "בדיקה", items: [row])
    let date = Date()
    let page = PageProvenance(pageID: "demo", blockID: UUID().uuidString, hash: String(repeating: "a", count: 64), checkedAt: date)
    let snapshot = Snapshot(schemaVersion: 1, revision: 1, updatedAt: date, checkedAt: date,
                            syncMode: "manual", syncNote: "fixture", columns: [], taskLists: [list], taskPage: page)
    edits.currentSnapshot = { snapshot }
    let fd = open(journal.appendingPathExtension("lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
    var locked = true
    defer { if locked { flock(fd, LOCK_UN) } }
    let begin = ProcessInfo.processInfo.systemUptime
    try check(edits.toggle(row, listID: list.id, snapshot: snapshot), "accept completion while the disk is locked")
    let elapsed = ProcessInfo.processInfo.systemUptime - begin
    try check(elapsed < 0.1, "the edit did not wait for the file lock")
    try check(edits.lists([list], revision: 1).first?.items.first?.completed == true, "optimistic completion")
    try check(!FileManager.default.fileExists(atPath: journal.path), "journal cannot be written while locked")
    undo.perform()
    try check(edits.lists([list], revision: 1).first?.items.first?.completed == false, "undo optimistic completion")
    undo.perform(redo: true)
    try check(edits.lists([list], revision: 1).first?.items.first?.completed == true, "redo optimistic completion")
    let newID = UUID().uuidString
    let draft = EditDraft(row: TaskLine(id: newID, section: "current", text: "", url: nil), isNew: true,
                          revision: 1, target: "pageTask", listID: list.id, pageHash: page.hash, afterID: row.id)
    try check(edits.saveDraft(draft, columnID: "tasks", text: "בדיקה חדשה"), "add a following sibling")
    undo.perform()
    try check(edits.lists([list], revision: 1).first?.items.count == 1, "undo creation before sync")
    undo.perform(redo: true)
    try check(edits.lists([list], revision: 1).first?.items.last?.id == newID, "redo preserves new row identity")
    flock(fd, LOCK_UN)
    locked = false
    let deadline = Date().addingTimeInterval(3)
    while edits.hasUnwrittenEdits && Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    try check(!edits.hasUnwrittenEdits, "queued changes drain when the lock releases")
    let saved = try editDecoder().decode(EditOutbox.self, from: Data(contentsOf: journal))
    try check(saved.edits.map(\.operation) == ["setCompleted", "setCompleted", "setCompleted", "add", "delete", "undoDelete"],
              "ordered transactions and inverse deletion are durable")
    print("PASS queued interaction, undo/redo and stable creation while writes are locked; enqueue \(Int(elapsed * 1000)) ms")
}
