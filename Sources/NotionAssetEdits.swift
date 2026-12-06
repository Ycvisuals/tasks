import SwiftUI
import Darwin

struct NotionAssetEdit: Codable, Identifiable {
    enum Operation: String, Codable {
        case title, transaction, owner, status, price, nextStep, notes, archive

        static let editable: [Self] = [.title, .transaction, .owner, .status, .price, .nextStep, .notes]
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
    }

    @Published private var state = State()
    @Published private(set) var error: String?
    private var lastData: Data?
    private let url: URL
    private let lockURL: URL

    init(directory: URL, preview: Bool) {
        url = directory.appendingPathComponent(preview ? "qa-notion-asset-edits.json" : "notion-asset-edits.json")
        lockURL = directory.appendingPathComponent(preview ? ".qa-notion-asset-edits.lock" : ".notion-asset-edits.lock")
        reload()
    }

    func reload() {
        guard let bytes = try? Data(contentsOf: url), bytes != lastData,
              let value = try? decode(bytes) else { return }
        state = value
        lastData = bytes
    }

    private func decode(_ data: Data) throws -> State {
        let value = try editDecoder().decode(State.self, from: data)
        guard value.schemaVersion == 1,
              Set(value.edits.map(\.id)).count == value.edits.count,
              Set((value.duplicates ?? []).map(\.id)).count == (value.duplicates ?? []).count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    @discardableResult private func save(_ update: (inout State) -> Void) -> Bool {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { error = "לא ניתן לשמור את שינוי הנכס"; return false }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { error = "לא ניתן לשמור את שינוי הנכס"; return false }
        do {
            var latest = State()
            if FileManager.default.fileExists(atPath: url.path) {
                latest = try decode(Data(contentsOf: url))
            }
            update(&latest)
            let data = try editEncoder().encode(latest)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            state = latest
            lastData = data
            error = nil
            return true
        } catch {
            self.error = "שמירת שינוי הנכס נכשלה. אפשר לנסות שוב."
            return false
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

    var pendingCount: Int { Set(state.edits.map(\.assetID) + (state.duplicates ?? []).map(\.assetID)).count }
    var conflictCount: Int { Set(state.edits.filter { $0.issue != nil }.map(\.assetID) + (state.duplicates ?? []).filter { $0.issue != nil }.map(\.assetID)).count }

    func duplicateRequest(for asset: NotionAssets.Asset) -> NotionAssetDuplicate? {
        state.duplicates?.first { $0.assetID == asset.id }
    }

    @discardableResult func duplicate(_ asset: NotionAssets.Asset) -> Bool {
        guard !asset.archived, !pendingArchive(asset) else { return false }
        return save { latest in
            guard latest.duplicates?.contains(where: { $0.assetID == asset.id }) != true else { return }
            var duplicates = latest.duplicates ?? []
            duplicates.append(NotionAssetDuplicate(id: UUID(), assetID: asset.id))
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
        guard changed.allSatisfy({ $0.value.utf16.count <= 2000 }) else { error = "אפשר לשמור עד 2,000 תווים בשדה"; return false }
        guard changed.allSatisfy({ $0.target != .transaction || $0.value.isEmpty || NotionAssets.transactionTypes.contains($0.value) }) else {
            error = "יש לבחור סוג עסקה מתוך הרשימה"
            return false
        }
        return save { latest in
            for draft in changed {
                let field = draft.target
                let operation: NotionAssetEdit.Operation = field == .status && draft.value == "ארכיון" ? .archive : field
                let replacementBase = resolvedBases[field]
                if replacementBase != nil {
                    latest.edits.removeAll { $0.assetID == draft.assetID && $0.operation.field == field }
                }
                latest.edits.append(NotionAssetEdit(id: UUID(), assetID: draft.assetID, operation: operation,
                                                   base: replacementBase ?? draft.base, value: draft.value))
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
        save { latest in
            latest.edits.removeAll { $0.assetID == asset.id && $0.operation.field == .status && $0.issue != nil }
            latest.edits.append(NotionAssetEdit(id: UUID(), assetID: asset.id, operation: .archive,
                                               base: base, value: "ארכיון"))
        }
    }
}
