import Foundation
import Combine

struct LocalDraft: Codable, Identifiable {
    let id: String
    let columnID: String
    let context: EditDraft
    var text: String

    var key: [String] { [columnID, context.target ?? "", context.listID ?? "", context.row.id] }
}

@MainActor final class DraftStore: ObservableObject {
    @Published private(set) var available: [LocalDraft] = []
    @Published private(set) var writeFailed = false
    private var stored: [LocalDraft] = []
    private var active: [String: [String]] = [:]
    private var canWrite = true
    private var submitting: Set<String> = []
    private let writer: SnapshotWriter<[LocalDraft]>
    let url: URL
    var hasOpenEditor: Bool { !active.isEmpty }
    var hasUnfinishedEditing: Bool { !active.isEmpty || !stored.isEmpty || !canWrite }

    var hasUnwrittenDrafts: Bool { writer.hasWork }

    init(url: URL, submitted: Set<String>, background: Bool = true) {
        self.url = url
        writer = SnapshotWriter(label: "batsad.drafts", background: background) { entries in
            try editEncoder().encode(entries).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            stored = try editDecoder().decode([LocalDraft].self, from: Data(contentsOf: url))
            stored.removeAll { submitted.contains($0.id) }
            refresh()
        } catch {
            canWrite = false
            writeFailed = true
        }
    }

    func begin(_ context: EditDraft, columnID: String) -> LocalDraft? {
        let new = LocalDraft(id: UUID().uuidString, columnID: columnID, context: context, text: context.row.text)
        guard !active.values.contains(new.key) else { return nil }
        let session = stored.last(where: { $0.key == new.key }) ?? new
        return activate(session) ? session : nil
    }

    func activate(_ session: LocalDraft) -> Bool {
        guard !active.values.contains(session.key) || active[session.id] != nil else { return false }
        active[session.id] = session.key
        refresh()
        return true
    }

    func hasTaskDraft(in listID: String, affecting ids: Set<String>) -> Bool {
        active.values.contains { key in key[1] == "pageTask" && key[2] == listID && ids.contains(key[3]) }
            || stored.contains { draft in
                let context = draft.context
                let references = [context.row.id, context.parentID, context.afterID, context.beforeID].compactMap { $0 }
                return context.target == "pageTask" && context.listID == listID && references.contains(where: ids.contains)
            }
    }

    func hasListDraft(_ listID: String) -> Bool {
        active.values.contains { $0[2] == listID } ||
        stored.contains { $0.context.listID == listID }
    }

    func update(_ session: LocalDraft, text: String) {
        var next = stored.filter { $0.id != session.id }
        if text != session.context.row.text && !(session.context.isNew && text.isEmpty) {
            var draft = session
            draft.text = text
            next.append(draft)
        } else if next.count == stored.count {
            return
        }
        persist(next)
    }

    func finishSubmitted(_ session: LocalDraft, journal: LocalEditStore) {
        submitting.insert(session.id)
        refresh()
        journal.whenPersisted(session.id) { [weak self] in
            guard let self else { return }
            self.submitting.remove(session.id)
            self.release(session, discard: true)
        }
    }

    func retry() { writer.retry() }

    func release(_ session: LocalDraft, discard: Bool) {
        active[session.id] = nil
        if discard && !submitting.contains(session.id) && stored.contains(where: { $0.id == session.id }) {
            persist(stored.filter { $0.id != session.id })
        } else {
            refresh()
        }
    }

    private func persist(_ next: [LocalDraft]) {
        stored = next
        if canWrite {
            writer.submit(next) { [weak self] saved in
                if self?.writeFailed == saved { self?.writeFailed = !saved }
            }
        }
        refresh()
    }

    private func refresh() {
        let visible = stored.filter { active[$0.id] == nil && !submitting.contains($0.id) }.reversed()
        if available.map(\.id) != visible.map(\.id) || available.map(\.text) != visible.map(\.text) {
            available = Array(visible)
        }
    }
}
