import Foundation
import SwiftUI

struct ColumnGroup: Codable, Equatable, Identifiable {
    var id: String
    var kind: String
    var columnIDs: [String]
    var activeColumnID: String?
    init(_ ids: [String], kind: String = "single", id: String = UUID().uuidString) {
        self.id = id; self.kind = kind; self.columnIDs = ids; self.activeColumnID = ids.first
    }
}
struct BoardLayout: Codable, Equatable {
    var schemaVersion = 1
    var groups: [ColumnGroup] = []
    var pinned = true
    var selectedTaskListID: String? = nil
    var openTaskListIDs: [String]? = nil
    var collapsedPaneIDs: Set<String>? = nil
    var normalWindowConfigured: Bool? = nil
    func visibleTaskLists(_ available: [String]) -> [String] {
        var seen = Set<String>()
        return available.filter { seen.insert($0).inserted }
    }
    func isPaneCollapsed(_ id: String) -> Bool { collapsedPaneIDs?.contains(id) ?? false }
    mutating func togglePane(_ id: String) {
        var ids = collapsedPaneIDs ?? []
        if !ids.insert(id).inserted { ids.remove(id) }
        collapsedPaneIDs = ids.isEmpty ? nil : ids
    }
    // Optional for decoding layouts saved before disclosure controls existed.
    // Local display preference only: never sent to the Page or the edit outbox.
    var collapsedTaskIDs: [String:[String]]? = nil
    func isTaskCollapsed(_ id:String,listID:String)->Bool {
        collapsedTaskIDs?[listID]?.contains(id) ?? false
    }
    mutating func toggleTask(_ id:String,listID:String) {
        var all=collapsedTaskIDs ?? [:]
        var ids=all[listID] ?? []
        if ids.contains(id) { ids.removeAll { $0==id } } else { ids.append(id) }
        if ids.isEmpty { all.removeValue(forKey:listID) } else { all[listID]=ids }
        collapsedTaskIDs=all.isEmpty ? nil:all
    }
    mutating func reconcile(_ available: [String]) {
        let allowed = Set(available); var seen = Set<String>()
        groups = groups.compactMap { original in
            var group = original
            group.columnIDs = group.columnIDs.filter { allowed.contains($0) && seen.insert($0).inserted }
            guard !group.columnIDs.isEmpty else { return nil }
            if group.columnIDs.count == 1 { group.kind = "single" }
            if !["single","stack","vertical"].contains(group.kind) { group.kind = group.columnIDs.count > 1 ? "stack" : "single" }
            if !group.columnIDs.contains(group.activeColumnID ?? "") { group.activeColumnID = group.columnIDs.first }
            return group
        }
        for id in available where !seen.contains(id) { groups.append(ColumnGroup([id])); seen.insert(id) }
    }
    mutating func remove(_ id: String) {
        groups = groups.compactMap { original in
            var group = original; group.columnIDs.removeAll { $0 == id }
            guard !group.columnIDs.isEmpty else { return nil }
            if group.columnIDs.count == 1 { group.kind = "single" }
            if !group.columnIDs.contains(group.activeColumnID ?? "") { group.activeColumnID = group.columnIDs.first }
            return group
        }
    }
    mutating func move(_ id: String, before targetGroupID: String?) {
        guard groups.contains(where: { $0.columnIDs.contains(id) }) else { return }
        if let targetGroupID, let current = groups.first(where: { $0.id == targetGroupID }), current.columnIDs == [id] { return }
        remove(id)
        let index = targetGroupID.flatMap { t in groups.firstIndex { $0.id == t } } ?? groups.count
        groups.insert(ColumnGroup([id]),at:index)
    }
    mutating func combine(_ id: String, with targetID: String, kind: String) {
        guard id != targetID, ["stack","vertical"].contains(kind), groups.contains(where: { $0.columnIDs.contains(id) }), groups.contains(where: { $0.columnIDs.contains(targetID) }) else { return }
        remove(id)
        guard let index = groups.firstIndex(where: { $0.columnIDs.contains(targetID) }) else { return }
        groups[index].columnIDs.append(id); groups[index].kind = kind
        if kind == "stack" { groups[index].activeColumnID = targetID }
    }
    mutating func moveGroup(_ source: String, before target: String?) {
        guard source != target, let index = groups.firstIndex(where: { $0.id == source }) else { return }
        let group = groups.remove(at:index)
        let destination = target.flatMap { t in groups.firstIndex { $0.id == t } } ?? groups.count
        groups.insert(group,at:destination)
    }
}
@MainActor final class LayoutStore: ObservableObject {
    @Published var model: BoardLayout
    let url: URL
    init(url: URL = root.appendingPathComponent("layout.json")) {
        self.url = url
        if let data = try? Data(contentsOf:url), let value = try? JSONDecoder().decode(BoardLayout.self,from:data), value.schemaVersion == 1 { model = value }
        else { model = BoardLayout() }
    }
    func update(_ change: (inout BoardLayout) -> Void) {
        var next = model; change(&next)
        guard next != model else { return }
        model = next; save()
    }
    func save() {
        if let data = try? JSONEncoder().encode(model) { try? data.write(to:url,options:.atomic) }
    }
    func reconcile(_ ids: [String]) { update { $0.reconcile(ids) } }
    func reset(_ ids:[String]) { update { $0.groups = ids.map { ColumnGroup([$0]) } } }
}
func runLayoutTests() throws {
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw NSError(domain:"LayoutTest",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }
    }
    var model = BoardLayout(); model.reconcile(["crm","nyc","tasks","wa"])
    try check(model.groups.count == 4,"initial groups")
    let first = model.groups[0].id; model.move("wa",before:first)
    try check(model.groups.flatMap(\.columnIDs) == ["wa","crm","nyc","tasks"],"reorder")
    model.combine("nyc",with:"crm",kind:"stack")
    try check(model.groups[1].kind == "stack" && model.groups[1].columnIDs == ["crm","nyc"],"stack")
    let bytes = try JSONEncoder().encode(model); var restored = try JSONDecoder().decode(BoardLayout.self,from:bytes)
    restored.reconcile(["crm","nyc","tasks","wa","new"])
    try check(restored.groups[1].columnIDs == ["crm","nyc"] && restored.groups.last?.columnIDs == ["new"],"sync preserves user layout and appends new tasks")
    restored.combine("tasks",with:"wa",kind:"vertical")
    try check(restored.groups[0].kind == "vertical" && restored.groups[0].columnIDs == ["wa","tasks"],"vertical pair")
    restored.move("tasks",before:nil)
    try check(restored.groups[0].kind == "single" && restored.groups.last?.columnIDs == ["tasks"],"detach")
    restored.reconcile(["crm","tasks","wa","new"])
    try check(!restored.groups.flatMap(\.columnIDs).contains("nyc") && restored.groups.first(where: { $0.columnIDs == ["crm"] })?.kind == "single","removed data normalized")
    let ids = restored.groups.flatMap(\.columnIDs); restored.combine("crm",with:"crm",kind:"stack")
    try check(restored.groups.flatMap(\.columnIDs) == ids,"self drop ignored")
    restored.groups.append(ColumnGroup(["crm"])); restored.reconcile(["crm","tasks","wa","new"])
    try check(restored.groups.flatMap(\.columnIDs).filter { $0 == "crm" }.count == 1,"duplicate references removed")
    let lastID = restored.groups.last!.id, firstID = restored.groups.first!.id; restored.moveGroup(lastID,before:firstID)
    try check(restored.groups.first!.id == lastID,"group reorder")
    let old=try JSONDecoder().decode(BoardLayout.self,from:Data("{\"schemaVersion\":1,\"groups\":[],\"pinned\":false,\"selectedTaskListID\":\"personal\"}".utf8))
    try check(old.collapsedTaskIDs == nil && old.pinned == false && old.selectedTaskListID == "personal","legacy layout decodes without resetting preferences")
    restored.toggleTask("parent",listID:"personal")
    try check(restored.isTaskCollapsed("parent",listID:"personal") && !restored.isTaskCollapsed("parent",listID:"office"),"collapse scoped to list")
    restored=try JSONDecoder().decode(BoardLayout.self,from:JSONEncoder().encode(restored))
    restored.reconcile(["crm","tasks","wa","new"])
    try check(restored.isTaskCollapsed("parent",listID:"personal"),"collapse survives persistence and snapshot reconciliation")
    restored.toggleTask("parent",listID:"personal")
    try check(!restored.isTaskCollapsed("parent",listID:"personal"),"expand reverses display preference")
    let available = ["office","personal","errands","automation"]
    var taskLayout = BoardLayout(pinned:false,selectedTaskListID:"personal",openTaskListIDs:["personal"])
    try check(taskLayout.visibleTaskLists(available) == available,"all lists shown regardless of legacy selection")
    try check(taskLayout.visibleTaskLists(available+["office","new"]) == available+["new"],"new lists included exactly once")
    taskLayout.togglePane("list:personal")
    try check(taskLayout.isPaneCollapsed("list:personal") && !taskLayout.isPaneCollapsed("list:office"),"only the chosen pane folds")
    taskLayout = try JSONDecoder().decode(BoardLayout.self,from:JSONEncoder().encode(taskLayout))
    try check(taskLayout.isPaneCollapsed("list:personal") && !taskLayout.pinned && taskLayout.visibleTaskLists(available)==available,"fold persists without hiding heading or affecting pin")
    taskLayout.togglePane("list:personal")
    try check(!taskLayout.isPaneCollapsed("list:personal"),"unfold reverses the display preference")
    try runPageTaskTreeTests()
    print("PASS 14 layout tests: reorder, stack, vertical grouping, persistence, sync, detach, removals, self drop, duplicate guard, group reorder")
}
