import SwiftUI
import Darwin

struct NotionAssetEdit: Codable, Identifiable {
    enum Operation: String, Codable {
        case title, transaction, owner, status, price, nextStep, notes, archive
        case publicationCount, date, approvedCopy, approvedPhotos, publicationLog, publicationPlan, photos

        static let editable: [Self] = [.title, .transaction, .price, .owner, .status, .nextStep, .notes,
                                       .date, .publicationCount, .approvedCopy, .approvedPhotos,
                                       .publicationLog, .publicationPlan, .photos]
        var isReferenceList: Bool { [.publicationLog, .publicationPlan, .photos].contains(self) }
        var field: Self { self == .archive ? .status : self }
        var label: String {
            switch self {
            case .title: "שם הנכס"
            case .transaction: "סוג עסקה"
            case .owner: "בעלים"
            case .status: "סטטוס"
            case .price: "מחיר"
            case .nextStep: "הפעולה הבאה"
            case .notes: "הערות"
            case .archive: "ארכיון"
            case .publicationCount: "פרסומים"
            case .date: "תאריך"
            case .approvedCopy: "עדכון מלל מאושר"
            case .approvedPhotos: "עדכון תמונות מאושר"
            case .publicationLog: "יומן פרסומים"
            case .publicationPlan: "תוכנית פרסום"
            case .photos: "תמונות נכס"
            }
        }
    }

    let id: UUID
    let assetID: UUID
    let operation: Operation
    let base: String
    let value: String
    var issue: String? = nil
}

struct NotionAssetCreation: Codable, Identifiable {
    let id: UUID
    let fields: [String: String]
    var startedAt: String? = nil
    var destinationID: UUID? = nil
    var issue: String? = nil
}

struct NotionAssetDuplicate: Codable, Identifiable {
    let id: UUID
    let assetID: UUID
    var startedAt: String? = nil
    var destinationID: UUID? = nil
    var issue: String? = nil
}

struct NotionAssetDraft: Codable {
    let assetID: UUID
    let base: String
    let initial: String
    var text: String
    var field: NotionAssetEdit.Operation? = nil
    var target: NotionAssetEdit.Operation { field?.field ?? .notes }
    var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var changed: Bool { value != initial.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(_ id: UUID, _ field: NotionAssetEdit.Operation) -> Bool {
        assetID == id && target == field
    }
}

@MainActor final class NotionAssetEditStore: ObservableObject {
    private struct State: Codable {
        var schemaVersion = 1
        var edits: [NotionAssetEdit] = []
        var drafts: [NotionAssetDraft]? = nil
        var duplicates: [NotionAssetDuplicate]? = nil
        var creations: [NotionAssetCreation]? = nil
        var creationDraft: NotionAssetCreation? = nil
    }

    private typealias Change = (id: UUID, apply: (inout State) -> Void)
    @Published private var state = State()
    @Published private(set) var error: String?
    @Published private(set) var writeFailed = false
    private var disk = State()
    private var queued: [Change] = []
    private var writing = false
    private var reading = false
    private var lastData: Data?
    private let url: URL
    private let lockURL: URL
    private let background: Bool
    private let io = DispatchQueue(label: "batsad.asset-edits", qos: .userInitiated)
    var hasUnwrittenChanges: Bool { !queued.isEmpty }
    private var openEditors: Set<UUID> = []
    var hasOpenEditor: Bool { !openEditors.isEmpty }

    func setEditor(_ id: UUID, isOpen: Bool) {
        if isOpen { openEditors.insert(id) }
        else { openEditors.remove(id) }
    }

    init(directory: URL, preview: Bool, background: Bool = true) {
        url = directory.appendingPathComponent(preview ? "qa-notion-asset-edits.json" : "notion-asset-edits.json")
        lockURL = directory.appendingPathComponent(preview ? ".qa-notion-asset-edits.lock" : ".notion-asset-edits.lock")
        self.background = background
        reload(immediate: true)
    }

    func reload(immediate: Bool = false) {
        guard !reading else { return }
        let url = url
        let previous = lastData
        let read = {
            guard let bytes = try? Data(contentsOf: url), bytes != previous,
                  let value = try? NotionAssetEditStore.decode(bytes) else { return nil as (Data, State)? }
            return (bytes, value)
        }
        if immediate || !background { receive(read()); return }
        reading = true
        io.async { [weak self] in
            let value = read()
            DispatchQueue.main.async { self?.receive(value) }
        }
        flush()
    }

    private func receive(_ result: (Data, State)?) {
        reading = false
        guard let (data, value) = result, data != lastData else { return }
        disk = value
        lastData = data
        refreshState()
    }

    private func refreshState() {
        var next = disk
        for change in queued { change.apply(&next) }
        state = next
    }

    private nonisolated static func decode(_ data: Data) throws -> State {
        let value = try editDecoder().decode(State.self, from: data)
        guard value.schemaVersion == 1,
              Set(value.edits.map(\.id)).count == value.edits.count,
              Set((value.duplicates ?? []).map(\.id)).count == (value.duplicates ?? []).count,
              Set((value.creations ?? []).map(\.id)).count == (value.creations ?? []).count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    @discardableResult private func save(_ update: @escaping (inout State) -> Void) -> Bool {
        queued.append((UUID(), update))
        error = nil
        var next = state
        update(&next)
        state = next
        flush()
        return background || !writeFailed
    }

    private nonisolated static func persist(_ changes: [Change], url: URL, lockURL: URL) throws -> (Data, State) {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var latest = State()
        if FileManager.default.fileExists(atPath: url.path) { latest = try decode(Data(contentsOf: url)) }
        for change in changes { change.apply(&latest) }
        let data = try editEncoder().encode(latest)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return (data, latest)
    }

    func flush() {
        guard !writing, !queued.isEmpty else { return }
        writing = true
        let changes = queued
        let url = url, lockURL = lockURL
        if !background {
            finish(Result { try Self.persist(changes, url: url, lockURL: lockURL) }, changes: changes)
        } else {
            io.async { [weak self] in
                let result = Result { try NotionAssetEditStore.persist(changes, url: url, lockURL: lockURL) }
                DispatchQueue.main.async { self?.finish(result, changes: changes) }
            }
        }
    }

    private func finish(_ result: Result<(Data, State), Error>, changes: [Change]) {
        writing = false
        switch result {
        case .success(let (data, value)):
            let ids = Set(changes.map(\.id))
            queued.removeAll { ids.contains($0.id) }
            receive((data, value))
            writeFailed = false
            flush()
        case .failure:
            writeFailed = true
        }
    }

    private func last(_ id: UUID, field: NotionAssetEdit.Operation) -> NotionAssetEdit? {
        state.edits.last { $0.assetID == id && $0.operation.field == field }
    }

    func value(for asset: NotionAssets.Asset, field: NotionAssetEdit.Operation) -> String {
        last(asset.id, field: field)?.value ?? asset.text(for: field)
    }

    func needsResolution(_ asset: NotionAssets.Asset, field: NotionAssetEdit.Operation) -> Bool {
        last(asset.id, field: field)?.issue != nil
    }

    func hasConflict(_ asset: NotionAssets.Asset) -> Bool {
        state.edits.contains { $0.assetID == asset.id && $0.issue != nil }
    }

    func pendingArchive(_ asset: NotionAssets.Asset) -> Bool {
        last(asset.id, field: .status)?.value == "ארכיון" && !hasConflict(asset)
    }

    func hasPending(_ asset: NotionAssets.Asset) -> Bool {
        state.edits.contains { $0.assetID == asset.id }
    }

    var pendingCount: Int { Set(state.edits.map(\.assetID) + (state.duplicates ?? []).map(\.assetID)).count + creations.count }
    var conflictCount: Int {
        Set(state.edits.filter { $0.issue != nil }.map(\.assetID)
            + (state.duplicates ?? []).filter { $0.issue != nil }.map(\.assetID)).count
            + creations.filter { $0.issue != nil }.count
    }
    var creations: [NotionAssetCreation] { state.creations ?? [] }
    var creationDraftID: UUID? { state.creationDraft?.id }

    func newDrafts(id: UUID) -> [NotionAssetDraft] {
        let fields = state.creationDraft?.id == id ? state.creationDraft?.fields : nil
        return NotionAssetEdit.Operation.editable.map { field in
            NotionAssetDraft(assetID: id, base: "", initial: "", text: fields?[field.rawValue] ?? "", field: field)
        }
    }

    func saveCreationDraft(id: UUID, drafts: [NotionAssetDraft]) {
        let fields = Dictionary(uniqueKeysWithValues: drafts.map { ($0.target.rawValue, $0.text) })
        save { $0.creationDraft = NotionAssetCreation(id: id, fields: fields) }
    }

    func discardCreationDraft(id: UUID) -> Bool {
        guard state.creationDraft?.id == id else { return true }
        return save { if $0.creationDraft?.id == id { $0.creationDraft = nil } }
    }

    func create(id: UUID, drafts: [NotionAssetDraft]) -> Bool {
        guard let title = drafts.first(where: { $0.target == .title }), !title.value.isEmpty else {
            error = "יש להזין את שם הנכס"
            return false
        }
        guard let fields = validatedFields(drafts.filter { !$0.value.isEmpty }) else { return false }
        guard fields[.status] != "ארכיון" else {
            error = "אפשר לבחור סטטוס פעיל לנכס חדש"
            return false
        }
        return save { latest in
            if latest.creations?.contains(where: { $0.id == id }) != true {
                let values = Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) })
                var creations = latest.creations ?? []
                creations.append(NotionAssetCreation(id: id, fields: values))
                latest.creations = creations
            }
            if latest.creationDraft?.id == id { latest.creationDraft = nil }
        }
    }

    private func validatedFields(_ drafts: [NotionAssetDraft]) -> [NotionAssetEdit.Operation: String]? {
        var fields: [NotionAssetEdit.Operation: String] = [:]
        for draft in drafts {
            let field = draft.target
            let value = field == .title ? NotionAssets.titleWithHaifa(draft.value) : draft.value
            guard !value.isEmpty || field != .title else { error = "יש להזין את שם הנכס"; return nil }
            guard field.isReferenceList || value.utf16.count <= 2000 else {
                error = "אפשר לשמור עד 2,000 תווים בשדה"
                return nil
            }
            guard field != .transaction || value.isEmpty || NotionAssets.transactionTypes.contains(value) else {
                error = "יש לבחור סוג עסקה מתוך הרשימה"
                return nil
            }
            if !value.isEmpty && field == .publicationCount {
                guard let count = Double(value), count.isFinite, count >= 0, count < 9_007_199_254_740_992 else {
                    error = "יש להזין מספר תקין בשדה פרסומים"; return nil
                }
            }
            if !value.isEmpty && field == .date && !NotionAssets.validDateRange(value) {
                error = "יש להזין תאריך בתבנית YYYY-MM-DD או תאריך ושעה ב־ISO. תאריך סיום בשורה השנייה."
                return nil
            }
            if !value.isEmpty && ([.approvedCopy, .approvedPhotos].contains(field) || field.isReferenceList) {
                let links = field.isReferenceList
                    ? value.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    : [value]
                let baseLinks = Set(draft.base.split(separator: "\n").map(String.init))
                guard links.count <= 1000, Set(links).count == links.count,
                      links.allSatisfy({ NotionAssets.validReference($0, field: field, base: baseLinks) }) else {
                    error = "יש להזין קישור מתאים בשדה \(field.label)"
                    return nil
                }
                fields[field] = links.joined(separator: "\n")
            } else {
                fields[field] = value
            }
        }
        return fields
    }

    func duplicateRequest(for asset: NotionAssets.Asset) -> NotionAssetDuplicate? {
        state.duplicates?.first { $0.assetID == asset.id }
    }

    @discardableResult func duplicate(_ asset: NotionAssets.Asset) -> Bool {
        guard !asset.archived, !pendingArchive(asset) else { return false }
        let request = NotionAssetDuplicate(id: UUID(), assetID: asset.id)
        return save { latest in
            guard latest.duplicates?.contains(where: { $0.assetID == asset.id }) != true else { return }
            var duplicates = latest.duplicates ?? []
            duplicates.append(request)
            latest.duplicates = duplicates
        }
    }

    func draft(for asset: NotionAssets.Asset, field: NotionAssetEdit.Operation) -> NotionAssetDraft? {
        guard let base = asset.source(for: field) else { return nil }
        if let draft = state.drafts?.first(where: { $0.matches(asset.id, field) }) { return draft }
        let initial = value(for: asset, field: field)
        return NotionAssetDraft(assetID: asset.id, base: base, initial: initial, text: initial, field: field)
    }

    func drafts(for asset: NotionAssets.Asset) -> [NotionAssetDraft] {
        NotionAssetEdit.Operation.editable.compactMap { draft(for: asset, field: $0) }
    }

    func saveDraft(_ draft: NotionAssetDraft) {
        if draft.text == draft.initial, state.drafts?.contains(where: { $0.matches(draft.assetID, draft.target) }) != true { return }
        save { latest in
            var drafts = (latest.drafts ?? []).filter { !$0.matches(draft.assetID, draft.target) }
            if draft.text != draft.initial { drafts.append(draft) }
            latest.drafts = drafts.isEmpty ? nil : drafts
        }
    }

    func discardDrafts(for asset: NotionAssets.Asset) -> Bool {
        guard state.drafts?.contains(where: { $0.assetID == asset.id }) == true else { return true }
        return save { $0.drafts?.removeAll { $0.assetID == asset.id } }
    }

    func saveEdits(_ drafts: [NotionAssetDraft], resolvedBases: [NotionAssetEdit.Operation: String] = [:]) -> Bool {
        let changed = drafts.filter { $0.changed || resolvedBases[$0.target] != nil }
        guard let fields = validatedFields(changed) else { return false }
        let mutations = changed.compactMap { draft -> NotionAssetEdit? in
            let field = draft.target
            guard let value = fields[field] else { return nil }
            let operation: NotionAssetEdit.Operation = field == .status && value == "ארכיון" ? .archive : field
            return NotionAssetEdit(id: UUID(), assetID: draft.assetID, operation: operation,
                                   base: resolvedBases[field] ?? draft.base, value: value)
        }
        return save { latest in
            for edit in mutations {
                if resolvedBases[edit.operation.field] != nil {
                    latest.edits.removeAll { $0.assetID == edit.assetID && $0.operation.field == edit.operation.field }
                }
                if !latest.edits.contains(where: { $0.id == edit.id }) { latest.edits.append(edit) }
            }
            latest.drafts?.removeAll { old in drafts.contains { $0.matches(old.assetID, old.target) } }
        }
    }

    func move(_ asset: NotionAssets.Asset, to transaction: String) -> Bool {
        guard let base = asset.source(for: .transaction), !asset.archived, !pendingArchive(asset),
              !needsResolution(asset, field: .transaction), NotionAssets.transactionTypes.contains(transaction) else { return false }
        guard state.drafts?.contains(where: { $0.matches(asset.id, .transaction) }) != true else {
            error = "יש לסיים את הטיוטה של סוג העסקה לפני הגרירה"
            return false
        }
        let initial = value(for: asset, field: .transaction)
        guard initial != transaction else { return false }
        return saveEdits([NotionAssetDraft(assetID: asset.id, base: base, initial: initial, text: transaction, field: .transaction)])
    }

    func useNotionValue(_ draft: NotionAssetDraft) -> Bool {
        save {
            $0.edits.removeAll { $0.assetID == draft.assetID && $0.operation.field == draft.target }
            $0.drafts?.removeAll { $0.matches(draft.assetID, draft.target) }
        }
    }

    func archive(_ asset: NotionAssets.Asset) {
        guard let base = asset.source(for: .status) else { error = "נתוני הנכס עדיין בטעינה"; return }
        let action = NotionAssetEdit(id: UUID(), assetID: asset.id, operation: .archive, base: base, value: "ארכיון")
        save { latest in
            latest.edits.removeAll { $0.assetID == asset.id && $0.operation.field == .status && $0.issue != nil }
            if !latest.edits.contains(where: { $0.id == action.id }) { latest.edits.append(action) }
        }
    }
}
