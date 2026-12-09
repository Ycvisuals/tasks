import Foundation
import SwiftUI

enum BoardDensity: String, Codable {
    case compact, spacious
    func spacing(_ compact: CGFloat, _ spacious: CGFloat) -> CGFloat {
        self == .compact ? compact : spacious
    }
}

private struct BoardDensityKey: EnvironmentKey {
    static let defaultValue = BoardDensity.compact
}

extension EnvironmentValues {
    var boardDensity: BoardDensity {
        get { self[BoardDensityKey.self] }
        set { self[BoardDensityKey.self] = newValue }
    }
}

struct ColumnGroup: Codable, Equatable, Identifiable {
    var id: String
    var kind: String
    var columnIDs: [String]
    var activeColumnID: String?
    init(_ ids: [String], kind: String = "single", id: String = UUID().uuidString) {
        self.id = id; self.kind = kind; self.columnIDs = ids; self.activeColumnID = ids.first
    }
}
struct TaskPin:Codable,Equatable,Hashable,Identifiable {
    let listID:String
    let taskID:String
    var id:String { listID+"/"+taskID }
}
struct BoardLayout: Codable, Equatable {
    var schemaVersion = 1
    var density: BoardDensity? = nil
    var textPointSize: Int? = nil
    var weatherRegionID: String? = nil
    var weatherPlace: WeatherPlace? = nil
    var newsCategories: [NewsCategory]? = nil
    var hiddenTaskListIDs: Set<String>? = nil
    var boardTextSize: BoardTextSize {
        textPointSize.flatMap(BoardTextSize.init(rawValue:)) ?? .regular
    }
    var selectedWeatherPlace: WeatherPlace {
        if let weatherPlace, weatherPlace.isValid { return weatherPlace }
        return WeatherPlace.legacy(weatherRegionID)
    }
    var groups: [ColumnGroup] = []
    var pinned = true
    var selectedTaskListID: String? = nil
    var openTaskListIDs: [String]? = nil
    var collapsedPaneIDs: Set<String>? = nil
    var normalWindowConfigured: Bool? = nil
    var sharedTaskPreferences: SharedTaskPreferenceState? = nil
    var edgeDockEnabled:Bool? = nil
    var automaticTiling:Bool? = nil
    var edgeDockWidth:Double? = nil
    var taskPins:[TaskPin]? = nil
    func isPinned(_ pin:TaskPin)->Bool { taskPins?.contains(pin) ?? false }
    mutating func togglePinned(_ pin:TaskPin) {
        var pins=taskPins ?? []
        if pins.contains(pin) { pins.removeAll { $0==pin } }
        else { pins.append(pin) }
        taskPins=pins.isEmpty ? nil:pins
    }
    var presentationOrder: [String:[String]]? = nil
    func ordered(_ available:[String],scope:String)->[String] {
        let valid=Set(available)
        var seen=Set<String>()
        let preferred=(presentationOrder?[scope] ?? []).filter { valid.contains($0) && seen.insert($0).inserted }
        return preferred+available.filter { seen.insert($0).inserted }
    }
    var newsTabs: [NewsCategory] { newsCategories ?? NewsCategory.defaults }
    func visibleTaskLists(_ available:[String])->[String] {
        ordered(available, scope: "task-lists").filter { hiddenTaskListIDs?.contains($0) != true }
    }
    mutating func setTaskListHidden(_ id: String, hidden: Bool) {
        var ids = hiddenTaskListIDs ?? []
        if hidden { ids.insert(id) } else { ids.remove(id) }
        hiddenTaskListIDs = ids.isEmpty ? nil : ids
    }
    mutating func reorder(_ source:String,before destination:String,available:[String],scope:String)->Bool {
        placeRelative(source,target:destination,after:false,available:available,scope:scope)
    }
    mutating func placeRelative(_ source:String,target:String,after:Bool,available:[String],scope:String)->Bool {
        var order=ordered(available,scope:scope)
        guard source != target,order.contains(source),order.contains(target) else { return false }
        order.removeAll { $0==source }
        guard let index=order.firstIndex(of:target) else { return false }
        order.insert(source,at:index+(after ? 1:0))
        var all=presentationOrder ?? [:]
        all[scope]=order
        presentationOrder=all
        return true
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
@MainActor
func loadInstalledBoardLayout(in directory: URL, background: Bool = true) throws -> (LayoutStore, Bool) {
    let files = FileManager.default
    var directoryExists: ObjCBool = false
    if !files.fileExists(atPath: directory.path, isDirectory: &directoryExists) || !directoryExists.boolValue {
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    let url = directory.appendingPathComponent("layout.json")
    let firstLaunch = !files.fileExists(atPath: url.path)
    let layout = LayoutStore(url: url, background: background)
    if firstLaunch {
        layout.update {
            $0.normalWindowConfigured = true
            $0.pinned = false
            $0.edgeDockEnabled = true
        }
    }
    return (layout, firstLaunch)
}

@MainActor final class LayoutStore: ObservableObject {
    @Published var model: BoardLayout
    @Published private(set) var sharedPreferenceNotice: String?
    private var preferenceConfig: SharedTaskPreferenceConfig?
    let url: URL
    weak var undo: BoardUndo?
    @Published private(set) var writeFailed = false
    private let writer: SnapshotWriter<BoardLayout>
    var hasUnwrittenLayout: Bool { writer.hasWork }

    init(url: URL = root.appendingPathComponent("layout.json"), background: Bool = true) {
        self.url = url
        writer = SnapshotWriter(label: "batsad.layout", background: background) { next in
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
        }
        if let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(BoardLayout.self, from: data), value.schemaVersion == 1 {
            model = value
        } else { model = BoardLayout() }
    }

    @discardableResult func update(undoName: String? = nil, _ change: (inout BoardLayout) -> Void) -> Bool {
        let before = model
        var next = before
        change(&next)
        if var shared = next.sharedTaskPreferences, shared.config == preferenceConfig {
            shared.recordChanges(from: before, to: next)
            next.sharedTaskPreferences = shared
        }
        guard next != before else { return true }
        guard persist(next) else { return false }
        if let undoName {
            let after = next
            undo?.register(undoName, redo: { [weak self] in
                self?.restore(from: before, to: after) ?? false
            }) { [weak self] in self?.restore(from: after, to: before) ?? false }
        }
        return true
    }

    private func restore(from previous: BoardLayout, to replacement: BoardLayout) -> Bool {
        let orderChanged = previous.presentationOrder != replacement.presentationOrder
        let pinsChanged = previous.taskPins != replacement.taskPins
        let groupsChanged = previous.groups != replacement.groups
        guard !orderChanged || model.presentationOrder == previous.presentationOrder,
              !pinsChanged || model.taskPins == previous.taskPins,
              !groupsChanged || model.groups == previous.groups else { return false }
        return update {
            if orderChanged { $0.presentationOrder = replacement.presentationOrder }
            if pinsChanged { $0.taskPins = replacement.taskPins }
            if groupsChanged { $0.groups = replacement.groups }
        }
    }

    private func persist(_ next: BoardLayout) -> Bool {
        guard next != model else { return true }
        guard writer.submit(next, completion: { [weak self] saved in
            if self?.writeFailed == saved { self?.writeFailed = !saved }
        }) else { return false }
        model = next
        return true
    }

    func retry() { writer.retry() }

    var hasSharedPreferenceConflicts: Bool {
        preferenceConfig != nil && model.sharedTaskPreferences?.conflicts.isEmpty == false
    }

    func refreshSharedPreferences(snapshot: Snapshot?, editing: Bool, boardHasFocus: Bool = false) {
        guard !editing, !boardHasFocus else { return }
        let directory = url.deletingLastPathComponent()
        let configURL = directory.appendingPathComponent("task-preferences-config.json")
        let inboxURL = directory.appendingPathComponent("task-preferences-inbox.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            preferenceConfig = nil
            showPreferenceNotice(nil)
            return
        }
        guard let bytes = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(SharedTaskPreferenceConfig.self, from: bytes),
              config.valid, model.sharedTaskPreferences?.config == config || model.sharedTaskPreferences == nil else {
            preferenceConfig = nil
            showPreferenceNotice("הגדרת ההעדפות המשותפות דורשת בדיקה.")
            return
        }
        guard let snapshot, snapshot.taskPage?.pageID == config.pageID,
              snapshot.taskPage?.blockID == config.blockID, let lists = snapshot.taskLists else {
            preferenceConfig = nil
            showPreferenceNotice("ההעדפות המשותפות ממתינות למיפוי המשימות.")
            return
        }
        preferenceConfig = config
        guard FileManager.default.fileExists(atPath: inboxURL.path) else {
            showPreferenceNotice("ממתין לקריאת ההעדפות מ־Notion.")
            return
        }
        guard let payload = try? Data(contentsOf: inboxURL),
              let receipt = try? JSONDecoder().decode(SharedTaskPreferenceReceipt.self, from: payload),
              receipt.valid, receipt.config == config,
              receipt.proof.starts(with: model.sharedTaskPreferences?.proof ?? []),
              model.sharedTaskPreferences.map({ $0.proof != receipt.proof || $0.heads == receipt.heads }) ?? true else {
            showPreferenceNotice("קריאת ההעדפות מ־Notion דורשת בדיקה.")
            return
        }
        var next = model
        let resolved = next.receiveSharedPreferences(receipt, lists: lists)
        guard persist(next) else {
            showPreferenceNotice("שמירת ההעדפות במק נכשלה.")
            return
        }
        if hasSharedPreferenceConflicts {
            showPreferenceNotice("יש שינויים מתנגשים בהעדפות התצוגה.")
        } else if !resolved {
            showPreferenceNotice("חלק מההעדפות ממתינות לזהויות המשימות.")
        } else {
            showPreferenceNotice(nil)
        }
    }

    func chooseSharedPreferences(keepLocal: Bool, snapshot: Snapshot?, editing: Bool) {
        guard !editing, let config = preferenceConfig, hasSharedPreferenceConflicts,
              let snapshot, snapshot.taskPage?.pageID == config.pageID,
              snapshot.taskPage?.blockID == config.blockID, let lists = snapshot.taskLists else { return }
        var next = model
        next.resolveSharedPreferences(keepLocal: keepLocal, lists: lists)
        if persist(next) { refreshSharedPreferences(snapshot: snapshot, editing: false) }
        else { showPreferenceNotice("שמירת ההעדפות במק נכשלה.") }
    }

    private func showPreferenceNotice(_ notice: String?) {
        if sharedPreferenceNotice != notice { sharedPreferenceNotice = notice }
    }
    func toggleTaskPin(_ pin: TaskPin) {
        update(undoName: "נעיצה") { $0.togglePinned(pin) }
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
    try check(old.boardTextSize == .regular && old.boardTextSize.scale == 1, "existing layouts keep the regular text size")
    var largerText = old
    largerText.textPointSize = BoardTextSize.extraLarge.rawValue
    let savedTextSize = try JSONDecoder().decode(BoardLayout.self, from: JSONEncoder().encode(largerText))
    try check(savedTextSize == largerText && savedTextSize.boardTextSize == .extraLarge, "text size persists with existing preferences")
    largerText.textPointSize = 24
    try check(largerText.boardTextSize == .regular && largerText.selectedTaskListID == old.selectedTaskListID, "unknown text sizes fall back without resetting the layout")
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
    try check(taskLayout.reorder("errands",before:"office",available:available,scope:"task-lists"),"list reorder")
    try check(taskLayout.visibleTaskLists(available+["new"])==["errands","office","personal","automation","new"],"stable local order appends new lists")
    try check(!taskLayout.reorder("missing",before:"office",available:available,scope:"task-lists"),"reject foreign source")
    taskLayout=try JSONDecoder().decode(BoardLayout.self,from:JSONEncoder().encode(taskLayout))
    try check(taskLayout.visibleTaskLists(available).first=="errands","presentation order persists")
    let pinA=TaskPin(listID:"office",taskID:"same")
    let pinB=TaskPin(listID:"personal",taskID:"same")
    taskLayout.togglePinned(pinA);taskLayout.togglePinned(pinB)
    taskLayout=try JSONDecoder().decode(BoardLayout.self,from:JSONEncoder().encode(taskLayout))
    try check(taskLayout.taskPins==[pinA,pinB],"pins persist independently across lists")
    taskLayout.togglePinned(pinA)
    try check(!taskLayout.isPinned(pinA) && taskLayout.isPinned(pinB),"only chosen pin is removed")
    try check(taskLayout.placeRelative("errands",target:"automation",after:true,available:available,scope:"task-lists"),"drag downward after the final list")
    try check(taskLayout.visibleTaskLists(available).last=="errands","dropping after a list saves the new order")
    try runPageTaskTreeTests()
    print("PASS 14 layout tests: reorder, stack, vertical grouping, persistence, sync, detach, removals, self drop, duplicate guard, group reorder")
}
