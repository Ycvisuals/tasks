import SwiftUI
import AppKit

struct PageProvenance: Codable {
    var pageID: String
    var blockID: String
    var hash: String
    var checkedAt: Date
}
struct PageTask: Codable, Identifiable, Equatable {
    var id: String
    var text: String
    var completed: Bool
    var parentID: String? = nil
    var url: String? = nil
    var checkable: Bool? = nil
    var pending = false
    var conflict = false
    var missingSource = false
    enum CodingKeys:String,CodingKey { case id,text,completed,parentID,url,checkable }
}
struct PageTaskList: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var items: [PageTask]
}
// Completion remains the same action at every depth; only its presentation changes.
struct TaskCompletionMark: View {
    let completed: Bool
    let nested: Bool
    @Environment(\.boardScale) private var scale
    var body: some View {
        Image(systemName: nested
              ? (completed ? "checkmark.square.fill" : "square")
              : (completed ? "checkmark.circle.fill" : "circle"))
            .boardFont(12,weight:.medium)
            .foregroundStyle(completed ? mint:Color.secondary)
            .frame(width:24*scale,height:24*scale)
            .contentShape(Rectangle())
    }
}
// Reserve real RTL layout space. The branch is decoration, never a hit target.
private struct TaskTreeInset: ViewModifier {
    let depth: Int
    @Environment(\.boardScale) private var scale
    @Environment(\.layoutDirection) private var direction
    @Environment(\.boardContentWidth) private var width
    func body(content: Content) -> some View {
        let step = min(18, max(9, (width - 205) / CGFloat(max(3, depth)))) * scale
        let inset=CGFloat(depth)*step
        content.frame(maxWidth:.infinity,alignment:.leading)
            .padding(.leading,inset)
            .background {
                if depth>0 {
                    GeometryReader { geometry in
                        let rtl=direction == .rightToLeft
                        let x=rtl ? geometry.size.width-inset+step/2 : inset-step/2
                        Path { path in
                            path.move(to:CGPoint(x:x,y:0))
                            path.addLine(to:CGPoint(x:x,y:12*scale))
                            path.addLine(to:CGPoint(x:x+(rtl ? -step/2:step/2),y:12*scale))
                        }.stroke(Color.secondary.opacity(0.38),style:StrokeStyle(lineWidth:scale,lineCap:.round,lineJoin:.round))
                    }.environment(\.layoutDirection,.leftToRight)
                     .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}
// Presentation-only tree index. Keep every source row and its inline editor alive
// when collapsed; only layout, hit-testing and accessibility visibility change.
struct PageTaskTree {
    let byID:[String:PageTask]
    let parentIDs:Set<String>
    init(_ tasks:[PageTask]) {
        byID=Dictionary(tasks.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        parentIDs=Set(tasks.compactMap(\.parentID))
    }
    func ancestors(of task:PageTask)->[String] {
        var result=[String](),seen:Set<String>=[task.id],id=task.parentID
        while let current=id,seen.insert(current).inserted,let parent=byID[current] {
            result.append(current);id=parent.parentID
        }
        return result
    }
    func visible(_ task:PageTask,collapsed:Set<String>)->Bool {
        // Never conceal a conflict or an orphaned local proposal behind a fold.
        task.conflict || task.missingSource || !ancestors(of:task).contains(where:collapsed.contains)
    }
    func endOfBranch(_ id:String,in preorder:[PageTask])->Int? {
        guard let index=preorder.firstIndex(where:{$0.id==id}) else { return nil }
        return preorder[(index+1)...].firstIndex { !ancestors(of:$0).contains(id) } ?? preorder.endIndex
    }
    func branch(_ id:String,in rows:[PageTask]) -> [PageTask] {
        guard let root=byID[id] else { return [] }
        return [root]+rows.filter { ancestors(of:$0).contains(id) }
    }
    func breadcrumb(for task: PageTask, in listTitle: String) -> [String] {
        [listTitle] + ancestors(of: task).reversed().compactMap { byID[$0]?.text }
    }
}
struct TaskPlacement: Equatable {
    let parentID: String?
    let beforeID: String?
}

struct PageTaskMove: Codable, Equatable {
    let destinationListID: String
    let sourceParentID: String?
    let parentID: String?
    let beforeID: String?
    let branchIDs: [String]

    func apply(rowID:String,sourceIndex:Int,to lists:inout [PageTaskList]) -> Bool {
        guard let targetIndex=lists.firstIndex(where:{$0.id==destinationListID}),
              targetIndex != sourceIndex || parentID != sourceParentID else { return false }
        let source=lists[sourceIndex].items
        var branch=PageTaskTree(source).branch(rowID,in:source)
        let ids=Set(branchIDs)
        let remaining=source.filter { !ids.contains($0.id) }
        var target=targetIndex==sourceIndex ? remaining:lists[targetIndex].items
        guard let root=branch.first,root.parentID==sourceParentID,root.checkable != false,
              Set(branch.map(\.id))==ids,branch.allSatisfy({ !$0.missingSource && !$0.conflict }),
              target.filter({ !$0.missingSource }).count+branch.count<=100,
              !target.contains(where:{ ids.contains($0.id) }) else { return false }
        let tree=PageTaskTree(target)
        if let parentID {
            guard let parent=tree.byID[parentID],!parent.missingSource else { return false }
        }
        let index: Int
        if let beforeID {
            guard let anchor=target.firstIndex(where:{$0.id==beforeID && $0.parentID==parentID && !$0.missingSource}) else { return false }
            index=anchor
        } else if let parentID,let last=target.lastIndex(where:{$0.id==parentID || tree.ancestors(of:$0).contains(parentID)}) {
            index=last+1
        } else {
            index=target.count
        }
        branch[0].parentID=parentID
        for row in branch.indices { branch[row].pending=true }
        target.insert(contentsOf:branch,at:index)
        lists[sourceIndex].items=remaining
        lists[targetIndex].items=target
        return true
    }
}
struct DirectDrop:Equatable {
    let id:String
    let after:Bool
}
struct DirectDragFrames:PreferenceKey {
    static var defaultValue:[String:CGRect] { [:] }
    static func reduce(value:inout [String:CGRect],nextValue:()->[String:CGRect]) { value.merge(nextValue(),uniquingKeysWith:{ _,n in n }) }
}
func directDrop(at point:CGPoint,source:String,frames:[String:CGRect],allowed:Set<String>)->DirectDrop? {
    if let origin=frames[source],origin.contains(point) { return nil }
    let eligible=frames.filter { id,rect in
        id != source && allowed.contains(id) && rect.height>0 && point.x>=rect.minX-12 && point.x<=rect.maxX+12
    }
    let closest=eligible.min { abs($0.value.midY-point.y)<abs($1.value.midY-point.y) }
    guard let closest,point.y>=closest.value.minY-19,point.y<=closest.value.maxY+19 else { return nil }
    return DirectDrop(id:closest.key,after:point.y>=closest.value.midY)
}
func taskDropList(at point:CGPoint,source:String,frames:[String:CGRect]) -> String? {
    let eligible=frames.filter { $0.key != source && $0.value.contains(point) }
    return eligible.count==1 ? eligible.first?.key : nil
}
enum TaskDropRelation: Equatable { case before, after, child, list }

struct TaskDropDestination: Equatable {
    let listID: String
    let rowID: String?
    let relation: TaskDropRelation
}

struct TaskDropFocus: Equatable {
    let pin: TaskPin
    let event = UUID()
}

struct TaskRowFrames: PreferenceKey {
    static let defaultValue: [TaskPin: CGRect] = [:]
    static func reduce(value: inout [TaskPin: CGRect], nextValue: () -> [TaskPin: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

func taskDropDestination(at point: CGPoint, lists: [String: CGRect], rows: [TaskPin: CGRect],
                         sourceList: String, excluding branch: Set<String>) -> TaskDropDestination? {
    guard let listID = lists.first(where: { $0.value.contains(point) })?.key else { return nil }
    if let (row, frame) = rows.filter({ $0.key.listID == listID && $0.value.insetBy(dx: -6, dy: -4).contains(point) })
        .min(by: { abs($0.value.midY - point.y) < abs($1.value.midY - point.y) }) {
        guard !branch.contains(row.taskID), frame.height > 0 else { return nil }
        let position = (point.y - frame.minY) / frame.height
        let relation: TaskDropRelation = position < 0.28 ? .before : position > 0.72 ? .after : .child
        return TaskDropDestination(listID: listID, rowID: row.taskID, relation: relation)
    }
    return listID == sourceList ? nil : TaskDropDestination(listID: listID, rowID: nil, relation: .list)
}

enum TaskPresentationDrag {
    static func scope(listID:String,parentID:String?)->String { "task-rows:"+listID+":"+(parentID ?? "root") }
    static func ordered(_ rows:[PageTask],listID:String,layout:BoardLayout,pins:[TaskPin]?=nil)->[PageTask] {
        let byID=Dictionary(rows.map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        let siblings=Dictionary(grouping:rows) { task in task.parentID.flatMap { byID[$0] != nil ? $0:nil } }
        let tree=PageTaskTree(rows)
        let pinned=(pins ?? layout.taskPins ?? []).filter { $0.listID==listID }
        var priority=[String:Int]()
        for (place,pin) in pinned.enumerated() {
            guard let task=byID[pin.taskID],!task.completed,task.checkable != false,!task.missingSource else { continue }
            for id in [task.id]+tree.ancestors(of:task) { if priority[id]==nil { priority[id]=place } }
        }
        var seen=Set<String>();var result:[PageTask]=[]
        func walk(_ parentID:String?) {
            let regular=layout.ordered((siblings[parentID] ?? []).map(\.id),scope:scope(listID:listID,parentID:parentID))
            let elevated=regular.filter { priority[$0] != nil }.enumerated().sorted {
                let x=priority[$0.element]!,y=priority[$1.element]!
                return x==y ? $0.offset < $1.offset : x<y
            }.map(\.element)
            for id in elevated+regular.filter({priority[$0]==nil}) {
                if seen.insert(id).inserted,let item=byID[id] { result.append(item); walk(id) }
            }
        }
        walk(nil)
        result.append(contentsOf: rows.filter{seen.insert($0.id).inserted})
        return result
    }
}
func runPageTaskTreeTests() throws {
    func check(_ condition:Bool,_ message:String)throws {
        if !condition { throw NSError(domain:"TaskTreeTest",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }
    }
    let rows=[PageTask(id:"p",text:"Parent",completed:false,checkable:false),PageTask(id:"c",text:"Child",completed:false,parentID:"p"),PageTask(id:"g",text:"Grandchild",completed:false,parentID:"c"),PageTask(id:"s",text:"Sibling",completed:false)]
    let tree=PageTaskTree(rows)
    try check(rows.allSatisfy { tree.visible($0,collapsed:[]) },"default expanded")
    try check(tree.parentIDs == ["p","c"],"disclosure only on parents")
    try check(rows.filter { tree.visible($0,collapsed:["p"]) }.map(\.id) == ["p","s"],"parent hides all descendants, not siblings")
    try check(rows.filter { tree.visible($0,collapsed:["c"]) }.map(\.id) == ["p","c","s"],"nested fold retains ancestors")
    try check(tree.ancestors(of:rows[2]) == ["c","p"],"depth follows parent chain")
    try check(tree.breadcrumb(for:rows[2],in:"List") == ["List","Parent","Child"],"search breadcrumb orders the list and ancestors")
    var conflict=rows[1];conflict.conflict=true
    try check(tree.visible(conflict,collapsed:["p"]),"conflicts stay visible")
    var orphan=rows[1];orphan.missingSource=true
    try check(tree.visible(orphan,collapsed:["p"]),"orphan proposals stay visible")
    let cycle=[PageTask(id:"a",text:"A",completed:false,parentID:"b"),PageTask(id:"b",text:"B",completed:false,parentID:"a")]
    try check(PageTaskTree(cycle).ancestors(of:cycle[0]) == ["b"],"malformed cycle is bounded")
    var order=BoardLayout()
    try check(order.reorder("s",before:"p",available:["p","s"],scope:TaskPresentationDrag.scope(listID:"office",parentID:nil)),"reorder siblings")
    try check(TaskPresentationDrag.ordered(rows,listID:"office",layout:order).map(\.id)==["s","p","c","g"],"parent keeps its descendants")
    try check(TaskPresentationDrag.ordered(rows,listID:"personal",layout:order).map(\.id)==["p","c","g","s"],"other lists retain source order")
    let office=PageTaskList(id:"office",title:"משרד",items:rows)
    let pins=[TaskPin(listID:"office",taskID:"c"),TaskPin(listID:"office",taskID:"p"),TaskPin(listID:"missing",taskID:"c"),TaskPin(listID:"office",taskID:"c")]
    try check(resolveTaskPins(pins,in:[office]).map(\.task.id)==["c"],"pinned view resolves only the live task, once, with original identity")
    let measured=["p":CGRect(x:0,y:0,width:200,height:25),"s":CGRect(x:0,y:30,width:200,height:25)]
    try check(directDrop(at:CGPoint(x:20,y:50),source:"p",frames:measured,allowed:["p","s"])==DirectDrop(id:"s",after:true),"drag maps lower half to after")
    try check(directDrop(at:CGPoint(x:20,y:9),source:"p",frames:measured,allowed:["p","s"])==nil,"release on original row preserves order")
    try check(directDrop(at:CGPoint(x:20,y:50),source:"p",frames:measured,allowed:["p"])==nil,"ineligible nesting stays put")
    let destinations=["office":CGRect(x:0,y:0,width:160,height:80),
                      "personal":CGRect(x:0,y:90,width:160,height:40)]
    try check(taskDropList(at:CGPoint(x:20,y:110),source:"office",frames:destinations)=="personal","collapsed list accepts a task drop")
    try check(taskDropList(at:CGPoint(x:20,y:84),source:"office",frames:destinations)==nil,"gap does not accept a task drop")
    let rowPin = TaskPin(listID: "personal", taskID: "z")
    let hitFrames = [rowPin: CGRect(x: 0, y: 100, width: 160, height: 20)]
    let before = taskDropDestination(at: CGPoint(x: 20, y: 103), lists: destinations, rows: hitFrames, sourceList: "office", excluding: ["p"])
    let inside = taskDropDestination(at: CGPoint(x: 20, y: 110), lists: destinations, rows: hitFrames, sourceList: "office", excluding: ["p"])
    let after = taskDropDestination(at: CGPoint(x: 20, y: 117), lists: destinations, rows: hitFrames, sourceList: "office", excluding: ["p"])
    try check(before?.relation == .before && inside?.relation == .child && after?.relation == .after, "precise drop regions")
    try check(taskDropDestination(at: CGPoint(x: 20, y: 110), lists: destinations, rows: hitFrames, sourceList: "personal", excluding: ["z"]) == nil,
              "no drop onto a descendant")
    let other=PageTaskList(id:"personal",title:"Personal",items:[PageTask(id:"z",text:"Existing task",completed:false)])
    var across=[office,other]
    let move=PageTaskMove(destinationListID:"personal",sourceParentID:"p",parentID:nil,beforeID:"z",branchIDs:["c","g"])
    try check(move.apply(rowID:"c",sourceIndex:0,to:&across),"move a nested branch")
    try check(across[0].items.map(\.id)==["p","s"] && across[1].items.map(\.id)==["c","g","z"],"both lists reflect one move")
    try check(across[1].items[0].parentID==nil && across[1].items[1].parentID=="c","only the moved root changes parent")
    try check(resolveTaskPins([TaskPin(listID:"office",taskID:"c")],in:across).first?.list.id=="personal","pin follows the task ID")
    let reverse=PageTaskMove(destinationListID:"office",sourceParentID:nil,parentID:"p",beforeID:nil,branchIDs:["c","g"])
    try check(reverse.apply(rowID:"c",sourceIndex:1,to:&across) && across[0].items.map(\.id)==["p","c","g","s"],"undo restores the ancestor and order")
    let indent=PageTaskMove(destinationListID:"office",sourceParentID:nil,parentID:"c",beforeID:nil,branchIDs:["s"])
    try check(indent.apply(rowID:"s",sourceIndex:0,to:&across) && across[0].items.last?.parentID=="c","indent within a list keeps the existing row")
    let cycleMove=PageTaskMove(destinationListID:"office",sourceParentID:"p",parentID:"g",beforeID:nil,branchIDs:["c","g","s"])
    try check(!cycleMove.apply(rowID:"c",sourceIndex:0,to:&across),"reject moving a branch under its own descendant")
    var elevated=BoardLayout()
    elevated.togglePinned(TaskPin(listID:"office",taskID:"s"))
    try check(TaskPresentationDrag.ordered(rows,listID:"office",layout:elevated).map(\.id)==["s","p","c","g"],"pin climbs only in its source list")
    elevated.togglePinned(TaskPin(listID:"office",taskID:"s"))
    elevated.togglePinned(TaskPin(listID:"office",taskID:"g"))
    try check(TaskPresentationDrag.ordered([rows[3],rows[0],rows[1],rows[2]],listID:"office",layout:elevated).map(\.id)==["p","c","g","s"],"pin promotes ancestors without flattening")
    try check(TaskPresentationDrag.ordered([rows[3],rows[0],rows[1],rows[2]],listID:"personal",layout:elevated).map(\.id)==["s","p","c","g"],"other lists stay in their original order")
    print("PASS 8 task disclosure tests: default, parent detection, descendants, nested folds, depth, conflicts, orphans, cycle guard")
}
struct PinnedTaskRow:Identifiable {
    let pin:TaskPin
    let list:PageTaskList
    let task:PageTask
    var id:String { pin.id }
}
func resolveTaskPins(_ pins:[TaskPin],in lists:[PageTaskList]) -> [PinnedTaskRow] {
    var seen=Set<TaskPin>()
    return pins.compactMap { pin in
        let candidates=lists.compactMap { list in
            list.items.first(where:{$0.id==pin.taskID && $0.checkable != false && !$0.missingSource})
                .map { PinnedTaskRow(pin:pin,list:list,task:$0) }
        }
        guard let row=candidates.first(where:{$0.list.id==pin.listID}) ?? (candidates.count==1 ? candidates.first:nil),
              seen.insert(TaskPin(listID:row.list.id,taskID:row.task.id)).inserted else { return nil }
        return row
    }
}
struct TaskHoverActions:View {
    let visible:Bool
    let pinned:Bool
    let canDelete:Bool
    let pin:()->Void
    let delete:()->Void
    var body:some View {
        if visible { HStack(spacing:3) {
            Button(action:pin) {
                Image(systemName:pinned ? "pin.slash":"pin").boardFont(10)
                    .frame(width:21,height:21).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(pinned ? mint:Color.secondary)
                .help(pinned ? "הסר נעץ":"נעץ משימה").accessibilityLabel(pinned ? "הסר נעץ":"נעץ משימה")
                .boardControlFocus()
            Button(role:.destructive,action:delete) {
                Image(systemName:"trash").boardFont(10)
                    .frame(width:21,height:21).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(!canDelete)
                .help(canDelete ? "מחק משימה":"לא ניתן למחוק משימה עם תתי־משימות או עריכה שטרם סונכרנה")
                .accessibilityLabel("מחק משימה")
                .boardControlFocus(canDelete)
        } } else {
            Color.clear.frame(width:45,height:21).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
struct PinnedTasksCard:View {
    let snapshot:Snapshot
    @ObservedObject var layout:LayoutStore
    @ObservedObject var edits:LocalEditStore
    let addSibling:(String,String)->Void
    @Environment(\.taskKeyboard) private var keyboard
    @Environment(\.boardDensity) private var density
    @State private var undo:[TaskPin:UUID]=[:]
    var folded:Bool { layout.model.isPaneCollapsed("task-pins") }
    var rows:[PinnedTaskRow] {
        resolveTaskPins(layout.model.taskPins ?? [],in:edits.lists(snapshot.taskLists ?? [],revision:snapshot.revision))
            .filter{ !$0.task.completed || undo[$0.pin] != nil || $0.task.conflict }
    }
    func flip(_ row:PinnedTaskRow) {
        guard edits.toggle(row.task,listID:row.list.id,snapshot:snapshot) else { return }
        if row.task.completed { undo[row.pin]=nil;return }
        let id=UUID()
        undo[row.pin]=id
        Task { @MainActor in
            try? await Task.sleep(for:.seconds(6))
            if undo[row.pin]==id { undo[row.pin]=nil }
        }
    }
    func editContext(_ row:PinnedTaskRow)->EditDraft {
        let base=row.task.conflict ? snapshot.taskLists?.first(where:{$0.id==row.list.id})?.items.first(where:{$0.id==row.task.id})?.text:nil
        return EditDraft(row:TaskLine(id:row.task.id,section:"current",text:row.task.text,url:row.task.url),isNew:false,
            revision:snapshot.revision,baseText:base,target:"pageTask",listID:row.list.id,pageHash:snapshot.taskPage?.hash)
    }
    @State private var hoverPin:TaskPin?
    @State private var deleteRow:PinnedTaskRow?
    @State private var deletionAlert=false
    @State private var deletionFailed=false
    var body:some View {
        VStack(alignment:.leading,spacing:density.spacing(7,11)) {
            Button {
                layout.update { $0.togglePane("task-pins") }
            } label: {
                HStack(spacing:6) {
                    Image(systemName:folded ? "pin":"pin.fill").boardFont(12).foregroundStyle(mint)
                    Text("\(rows.filter{!$0.task.completed}.count)").boardFont(9).foregroundStyle(.secondary)
                    Spacer(minLength:0)
                }.frame(minHeight:20).contentShape(Rectangle())
            }.buttonStyle(.plain).help(folded ? "הצגת משימות נעוצות":"קיפול משימות נעוצות")
                .accessibilityLabel("משימות נעוצות")
                .accessibilityValue("\(rows.filter{!$0.task.completed}.count), " + (folded ? "מכווץ":"מורחב"))
                .taskKeyboardTarget(.pins).id(TaskFocusID.pins)
                .onKeyPress(keys:[.leftArrow,.rightArrow]) { press in
                    let expand = press.key == .leftArrow
                    if expand == folded { layout.update { $0.togglePane("task-pins") } }
                    return .handled
                }
            if !folded {
                ForEach(rows) { row in
                    let focusID = TaskFocusID.pinnedRow(row.pin)
                    let actionsVisible = hoverPin == row.pin || keyboard?.lastFocused == focusID
                    let canDelete = !row.task.pending && !row.list.items.contains(where:{$0.parentID==row.task.id})
                    HStack(alignment:.top,spacing:6) {
                        Button { flip(row) } label: {
                            TaskCompletionMark(completed:row.task.completed,nested:row.task.parentID != nil)
                        }.buttonStyle(.plain).accessibilityLabel(row.task.completed ? "סימון כלא הושלם":"סימון כהושלם")
                        VStack(alignment:.leading,spacing:2) {
                            InlineEditableText(text:row.task.text,pending:row.task.pending,conflict:row.task.conflict,
                                               onCreateSibling:{ addSibling(row.list.id,row.task.id) },
                                               focusID:focusID,onSpace:{ flip(row) },
                                               onDelete:canDelete ? { deleteRow=row;deletionAlert=true }:nil,context:editContext(row))
                                .strikethrough(row.task.completed)
                            Text(rtl(row.list.title)).boardFont(8.5).foregroundStyle(.secondary)
                        }
                        if !row.task.completed { TaskHandoffButton(task:row.task,listID:row.list.id,revision:snapshot.revision,visible:actionsVisible) }
                        Spacer(minLength:0)
                        if undo[row.pin] != nil && row.task.completed {
                            ToolButton(symbol:"arrow.uturn.backward",help:"ביטול סימון השלמה",active:true) { flip(row) }
                        }
                        TaskHoverActions(visible:actionsVisible,pinned:true,canDelete:canDelete,
                            pin:{ layout.toggleTaskPin(row.pin) },
                            delete:{ deleteRow=row;deletionAlert=true })
                    }.id(focusID).contentShape(Rectangle()).background {
                        HoverProbe { over in
                            if over { hoverPin=row.pin } else if hoverPin==row.pin { hoverPin=nil }
                        }
                    }.contextMenu {
                        Button("הסר נעץ") { layout.toggleTaskPin(row.pin) }
                        if let url=safeURL(row.task.url) { Link("פתיחת הקישור",destination:url) }
                    }
                }
            }
        }.padding(density.spacing(9,12)).frame(maxWidth:.infinity,alignment:.leading)
         .background(mint.opacity(0.07),in:RoundedRectangle(cornerRadius:11))
         .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(mint.opacity(0.16),lineWidth:0.6))
         .occupiedRegion()
        .alert("למחוק את המשימה?",isPresented:$deletionAlert,presenting:deleteRow) { row in
            Button("מחיקה",role:.destructive) { deletionFailed = !edits.deleteTask(row.task,listID:row.list.id,snapshot:snapshot) }
            Button("ביטול",role:.cancel) {}
        } message: { row in Text(row.task.text) }
        .alert("המשימה לא נמחקה",isPresented:$deletionFailed) { Button("אישור",role:.cancel) {} }

    }
}
struct PageTasksCard: View {
    let column:WorkColumn
    let snapshot:Snapshot
    @ObservedObject var layout:LayoutStore
    @ObservedObject var edits:LocalEditStore
    let listDrag:(DragGesture.Value,Bool)->Void
    let dragTask: (PageTask, PageTaskList, DragGesture.Value, Bool) -> Void
    let cancelDrag: (String) -> Void
    let draggingTask: TaskPin?
    let drop: TaskDropDestination?
    let revealDrop: TaskDropFocus?
    let currentSnapshot:()->Snapshot?
    let detach:()->Void
    let listID:String
    let search:String
    let addRequest:TaskAddRequest?
    let addSibling:(String,String)->Void
    var searching:Bool { !search.isEmpty }
    var folded:Bool { !searching && layout.model.isPaneCollapsed("list:"+listID) }
    @Environment(\.boardScale) var scale
    @Environment(\.taskKeyboard) private var keyboard
    @Environment(\.boardDensity) private var density
    var lists:[PageTaskList] { edits.lists(snapshot.taskLists ?? [],revision:snapshot.revision) }
    var selected:PageTaskList? { lists.first(where: { $0.id==listID }) }
    @State private var newTaskID:String?
    @State private var draftParentID:String?
    @State private var draftAfterID:String?
    @State private var draftPlacement: TaskDraftPosition?
    @State private var editRowID: String?
    @State private var editRequest: UUID?
    @GestureState private var rowGestureActive = false
    @State private var hoveredRow:String?
    @State private var deleteTask:PageTask?
    @State private var deletionAlert=false
    @State private var deletionFailed=false
    @State private var indentFailed=false
    @State private var headerHovered=false
    @State private var showAll=false
    @State private var showCompleted=false
    @State private var undoTokens:[String:UUID]=[:]
    func addTask() { openDraft(parent:nil) }
    func openDraft(parent:PageTask?) {
        guard !searching else { return }
        if folded { layout.update { $0.togglePane("list:"+listID) } }
        if let parent,layout.model.collapsedTaskIDs?[listID]?.contains(parent.id)==true {
            layout.update { $0.toggleTask(parent.id,listID:listID) }
        }
        draftParentID=parent?.id
        draftAfterID=nil
        draftPlacement=nil
        if parent != nil { showAll=true }
        newTaskID=UUID().uuidString
    }
    func openRequestedDraft(_ request:TaskAddRequest) {
        guard request.listID==listID else { return }
        guard let after=request.afterID else { addTask();return }
        guard let list=selected,let anchor=list.items.first(where:{$0.id==after && !$0.missingSource}) else { return }
        let hidden=PageTaskTree(list.items).ancestors(of:anchor).filter { layout.model.isTaskCollapsed($0,listID:listID) }
        if folded || !hidden.isEmpty {
            layout.update { model in
                if model.isPaneCollapsed("list:"+listID) { model.togglePane("list:"+listID) }
                for id in hidden { model.toggleTask(id,listID:listID) }
            }
        }
        showAll=true
        if anchor.completed { showCompleted=true }
        draftParentID=anchor.parentID
        draftAfterID=anchor.id
        draftPlacement=nil
        newTaskID=request.id.uuidString
    }
    func closeDraft() {
        let returnTo = (draftAfterID ?? draftParentID).map { TaskFocusID.row(TaskPin(listID:listID,taskID:$0)) } ?? .list(listID)
        newTaskID=nil;draftParentID=nil;draftAfterID=nil;draftPlacement=nil
        if let keyboard {
            DispatchQueue.main.async {
                if newTaskID == nil && keyboard.focus.wrappedValue == nil { keyboard.focus.wrappedValue = returnTo }
            }
        }
    }
    func canAddChild(_ task:PageTask)->Bool { !searching && !task.missingSource && !task.conflict && !task.completed }
    func foldList() {
        if !searching { layout.update { $0.togglePane("list:"+listID) } }
    }
    func setListExpanded(_ expanded: Bool) {
        if expanded == folded { foldList() }
    }
    func toggle(_ task:PageTask,list:PageTaskList) {
        guard edits.toggle(task,listID:list.id,snapshot:snapshot) else { return }
        if task.completed { undoTokens.removeValue(forKey:task.id);return }
        let token=UUID()
        undoTokens[task.id]=token
        Task { @MainActor in
            try? await Task.sleep(for:.seconds(6))
            if undoTokens[task.id]==token { undoTokens.removeValue(forKey:task.id) }
        }
    }
    func visibleTaskIDs(_ rows:[PageTask],tree:PageTaskTree,collapsed:Set<String>) -> [String] {
        let matches=rows.filter { task in
            if searching { return task.text.localizedStandardContains(search) }
            return tree.visible(task,collapsed:collapsed) &&
                (!task.completed || showCompleted || undoTokens[task.id] != nil || task.conflict)
        }
        if searching || showAll { return matches.map(\.id) }
        let first=Set(matches.prefix(6).map(\.id))
        return matches.filter { first.contains($0.id) || $0.conflict || undoTokens[$0.id] != nil }.map(\.id)
    }
    func indentTask(_ task:PageTask,following parent:PageTask?) -> Bool {
        guard !searching,task.checkable != false,!task.missingSource,!task.conflict,
              let parent,parent.id != task.parentID,!parent.conflict,!parent.missingSource,!parent.completed,
              let current=currentSnapshot(),current.taskPage != nil else { return false }
        guard edits.moveTask(task.id,from:listID,to:listID,under:parent.id,
                             snapshot:current,currentSnapshot:currentSnapshot) else {
            indentFailed=true
            return true
        }
        if layout.model.isTaskCollapsed(parent.id,listID:listID) {
            layout.update { $0.toggleTask(parent.id,listID:listID) }
        }
        showAll=true
        return true
    }
    private func previous(_ id: String, editing: Bool) {
        let focus = TaskFocusID.row(TaskPin(listID: listID, taskID: id))
        if let keyboard { keyboard.focus.wrappedValue = focus }
        if editing {
            editRowID = id
            editRequest = UUID()
        }
    }

    private func outdentTask(_ task: PageTask, rows: [PageTask], tree: PageTaskTree) -> Bool {
        guard !searching, let parentID = task.parentID, let parent = tree.byID[parentID],
              let snapshot = currentSnapshot() else { return false }
        let grandparent = parent.parentID
        let next = rows.drop(while: { $0.id != parentID }).dropFirst()
            .first { $0.parentID == grandparent && !$0.missingSource }?.id
        let placement = TaskPlacement(parentID: grandparent, beforeID: next)
        if !edits.moveTask(task.id, from: listID, to: listID, placement: placement,
                           snapshot: snapshot, currentSnapshot: currentSnapshot) {
            indentFailed = true
        }
        showAll = true
        return true
    }

    func taskContext(_ task: PageTask, isNew: Bool = false) -> EditDraft {
        let base = task.conflict ? snapshot.taskLists?.first(where: { $0.id == listID })?.items.first(where: { $0.id == task.id })?.text : nil
        return EditDraft(row: TaskLine(id: task.id, section: "current", text: task.text, url: task.url),
                         isNew: isNew, revision: snapshot.revision, baseText: base, target: "pageTask", listID: listID,
                         pageHash: snapshot.taskPage?.hash, parentID: isNew ? task.parentID : nil,
                         afterID: isNew ? (draftPlacement.map { $0.afterID } ?? draftAfterID) : nil)
    }

    func draftEditor(_ id: String, tree: PageTaskTree, indentTarget: String? = nil, previousID: String? = nil) -> some View {
        let parentID = draftPlacement.map { $0.parentID } ?? draftParentID
        let parent = parentID.flatMap { tree.byID[$0] }
        let depth = parent.map { tree.ancestors(of: $0).count + 1 } ?? 0
        let task = PageTask(id: id, text: "", completed: false, parentID: parentID)
        let context = taskContext(task, isNew: true)
        return HStack(alignment: .top, spacing: 5 * scale) {
            TaskCompletionMark(completed: false, nested: depth > 0).allowsHitTesting(false).accessibilityHidden(true)
            InlineEditableText(text: "", startEditing: true, onFinish: closeDraft,
                               onCreateSibling: { addSibling(listID, id) }, draftIndentTarget: indentTarget,
                               draftOutdent: parent.map { TaskDraftPosition(parentID: $0.parentID, afterID: $0.id) },
                               onDraftPlaced: { draftPlacement = $0 },
                               onPrevious: previousID.map { id in { previous(id, editing: $0) } },
                               onSave: { placeDraftInLocalOrder(context) }, context: context)
        }.modifier(TaskTreeInset(depth: min(depth, 6))).id(id)
    }

    func placeDraftInLocalOrder(_ draft: EditDraft) {
        if let parent = draft.parentID, layout.model.isTaskCollapsed(parent, listID: listID) {
            layout.update { $0.toggleTask(parent, listID: listID) }
        }
        let scope = TaskPresentationDrag.scope(listID: listID, parentID: draft.parentID)
        guard let after = draft.afterID, layout.model.presentationOrder?[scope] != nil, let list = selected else { return }
        let peers = list.items.filter { $0.parentID == draft.parentID && !$0.missingSource && $0.id != draft.id }.map(\.id)
        layout.update { _ = $0.placeRelative(draft.id, target: after, after: true, available: peers, scope: scope) }
    }
    func convertSaver(_ task:PageTask)->((String,String)->Bool)? {
        guard task.checkable==false,!task.missingSource else { return nil }
        let revision=snapshot.revision, hash=snapshot.taskPage?.hash
        return { text, editID in edits.makeCheckable(task,listID:listID,revision:revision,pageHash:hash,text:text,editID:editID) }
    }
    func listTitleContext(_ list: PageTaskList)->EditDraft {
        let base=listConflict ? snapshot.taskLists?.first(where:{ $0.id==list.id })?.title:nil
        return EditDraft(row:TaskLine(id:"title",section:"current",text:list.title,url:nil),isNew:false,revision:snapshot.revision,baseText:base,target:"pageList",listID:list.id,pageHash:snapshot.taskPage?.hash)
    }
    var listConflict:Bool { edits.pending(target:"pageList",revision:snapshot.revision).last(where:{ $0.listID==selected?.id }).map { edits.isConflict($0.id) } ?? false }
    var body:some View {
        VStack(alignment:.leading,spacing:density.spacing(7,10)) {
            if let list=selected {
                HStack(spacing:5) {
                    Button(action:foldList) {
                        Image(systemName:"checklist").boardFont(11,weight:.medium).foregroundStyle(mint)
                    }.buttonStyle(.plain).disabled(searching).accessibilityLabel(folded ? "פתיחת הרשימה":"קיפול הרשימה")
                    InlineEditableText(text:list.title,size:12,weight:.semibold,lineLimit:1,pending:edits.pending(target:"pageList",revision:snapshot.revision).contains(where:{ $0.listID==list.id }),conflict:listConflict,singleClick:foldList,
                                       focusID:.list(listID),onBranchKey:searching ? nil:setListExpanded,context:listTitleContext(list))
                        .frame(maxWidth:155)
                    Color.clear.frame(minWidth:5,maxWidth:.infinity).frame(height:23)
                        .contentShape(Rectangle()).onTapGesture(perform:foldList).accessibilityHidden(true)
                    if headerHovered || keyboard?.lastFocused == .list(listID) {
                        Button(action:addTask) { Image(systemName:"plus").boardFont(10).frame(width:20,height:21).contentShape(Rectangle()) }
                            .buttonStyle(.plain).help("הוספת משימה").accessibilityLabel("הוספת משימה")
                    }
                    Text("\(list.items.filter { $0.checkable != false && !$0.completed }.count)").boardFont(9).foregroundStyle(.secondary).help("משימות פתוחות")
                    PaneFoldButton(title:list.title,folded:folded,action:foldList).disabled(searching)
                }.id(TaskFocusID.list(listID)).contentShape(Rectangle()).onHover { headerHovered=$0 }
                .simultaneousGesture(DragGesture(minimumDistance:8,coordinateSpace:.named("widget-task-lists"))
                    .onChanged { listDrag($0,false) }.onEnded { listDrag($0,true) })
                if !folded {
                Divider().opacity(0.6)
                let pins=resolveTaskPins(layout.model.taskPins ?? [],in:lists).filter { $0.list.id==list.id }
                let pinIDs=pins.map { TaskPin(listID:list.id,taskID:$0.task.id) }
                let rows=TaskPresentationDrag.ordered(list.items,listID:list.id,layout:layout.model,pins:pinIDs)
                let tree=PageTaskTree(list.items)
                let collapsed=Set(layout.model.collapsedTaskIDs?[list.id] ?? [])
                let shown=Set(visibleTaskIDs(rows,tree:tree,collapsed:collapsed))
                let visibleTasks=rows.filter { shown.contains($0.id) && $0.checkable != false && !$0.missingSource }
                let previousTasks=Dictionary(uniqueKeysWithValues:zip(visibleTasks.dropFirst().map(\.id),visibleTasks))
                let afterBranch=draftAfterID.flatMap { tree.endOfBranch($0,in:rows) }
                    .flatMap { rows[..<$0].last(where:{ shown.contains($0.id) })?.id }
                let moreCount=rows.filter { tree.visible($0,collapsed:collapsed) && (!$0.completed || showCompleted || undoTokens[$0.id] != nil || $0.conflict) && !shown.contains($0.id) }.count
                if let id=newTaskID,draftParentID==nil,afterBranch==nil { draftEditor(id,tree:tree) }
                VStack(alignment:.leading,spacing:0) {
                        ForEach(rows) { task in
                            let visible=shown.contains(task.id)
                            let depth=min(tree.ancestors(of:task).count,6)
                            let pin=TaskPin(listID:list.id,taskID:task.id)
                            let savedPin=pins.first(where:{$0.task.id==task.id})?.pin
                            let focusID=TaskFocusID.row(pin)
                            let hasBranch=tree.parentIDs.contains(task.id)
                            let canToggle=task.checkable != false && !task.missingSource
                            let canDelete=canToggle && !task.pending && !hasBranch
                            let actionsVisible=draggingTask==nil && (hoveredRow==task.id || keyboard?.lastFocused==focusID)
                            HStack(alignment:.top,spacing:5*scale) {
                                if task.checkable != false {
                                    Button { toggle(task,list:list) } label: {
                                        TaskCompletionMark(completed:task.completed,nested:depth>0)
                                    }.buttonStyle(.plain).disabled(task.missingSource).help(task.completed ? "סימון כלא הושלם":"סימון כהושלם").accessibilityLabel((task.completed ? "לא הושלם: ":"הושלם: ")+task.text)
                                }
                                if hasBranch && !searching {
                                    let folded=collapsed.contains(task.id)
                                    Button { layout.update { $0.toggleTask(task.id,listID:list.id) } } label: {
                                        Image(systemName:folded ? "chevron.left":"chevron.down")
                                            .flipsForRightToLeftLayoutDirection(false)
                                            .boardFont(9,weight:.semibold).foregroundStyle(.secondary)
                                            .frame(width:24*scale,height:24*scale).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                        .help(folded ? "הרחבת תתי־המשימות":"כיווץ תתי־המשימות")
                                        .accessibilityLabel((folded ? "הרחב תתי־משימות: ":"כווץ תתי־משימות: ")+task.text)
                                        .accessibilityValue(folded ? "מכווץ":"מורחב")
                                }
                                VStack(alignment:.leading,spacing:3) {
                                    InlineEditableText(text:task.text,size:task.checkable == false ? 9.5:10.5,weight:task.checkable == false ? .semibold:.regular,
                                                       pending:task.pending,conflict:task.conflict,editable:!task.missingSource,isVisible:visible,
                                                       onCreateChild:canAddChild(task) ? { openDraft(parent:task) }:nil,
                                                       onCreateSibling:{ addSibling(listID,task.id) },
                                                       onIndent:!searching && canToggle ? { indentTask(task,following:previousTasks[task.id]) }:nil,
                                                       onOutdent:!searching && canToggle && task.parentID != nil ? { outdentTask(task, rows: rows, tree: tree) }:nil,
                                                       onPrevious:previousTasks[task.id].map { row in { previous(row.id, editing: $0) } },
                                                       editRequest:editRowID == task.id ? editRequest:nil,
                                                       makeCheckable:convertSaver(task),
                                                       focusID:focusID,onSpace:canToggle ? { toggle(task,list:list) }:nil,
                                                       onBranchKey:hasBranch && !searching ? { expanded in
                                                           if expanded == collapsed.contains(task.id) { layout.update { $0.toggleTask(task.id,listID:list.id) } }
                                                       }:nil,
                                                       onDelete:canDelete ? { deleteTask=task;deletionAlert=true }:nil,context:taskContext(task))
                                        .foregroundStyle(task.completed ? Color.secondary:Color.primary).strikethrough(task.completed)
                                    if searching && visible {
                                        let path = tree.breadcrumb(for:task,in:list.title)
                                        Text(rtl(path.joined(separator:"  ←  "))).boardFont(9)
                                            .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                            .help(path.joined(separator:"  ←  "))
                                            .accessibilityLabel("מיקום: " + path.joined(separator:", "))
                                    }
                                }.padding(.top,4*scale)
                                if task.checkable != false && !task.completed && !task.missingSource {
                                    TaskHandoffButton(task:task,listID:list.id,revision:snapshot.revision,visible:actionsVisible)
                                }

                                Spacer(minLength:0)
                                if let _=undoTokens[task.id],task.completed {
                                    ToolButton(symbol:"arrow.uturn.backward",help:"ביטול סימון השלמה",active:true) { toggle(task,list:list) }
                                }
                                if task.checkable != false && !task.missingSource {
                                    TaskHoverActions(visible:actionsVisible,pinned:savedPin != nil,canDelete:canDelete,
                                        pin:{ layout.toggleTaskPin(savedPin ?? pin) },
                                        delete:{ deleteTask=task;deletionAlert=true })
                                }
                            }.modifier(TaskTreeInset(depth:depth))
                            .background {
                                if visible {
                                    HoverProbe { over in
                                        if over { hoveredRow=task.id } else if hoveredRow==task.id { hoveredRow=nil }
                                    }
                                }
                            }
                            .contextMenu {
                                if canAddChild(task) { Button("הוספת תת־משימה") { openDraft(parent:task) } }
                                if task.checkable != false && !task.missingSource {
                                    Button(savedPin != nil ? "הסר נעץ":"נעץ במשימות החשובות") { layout.toggleTaskPin(savedPin ?? pin) }
                                }
                                if let url=safeURL(task.url) { Link("פתיחת הקישור",destination:url) }
                            }
                            .contentShape(Rectangle())
                            .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("widget-task-lists"))
                                .updating($rowGestureActive) { _, active, _ in active = true }
                                .onChanged { if !searching && canToggle { dragTask(task, list, $0, false) } }
                                .onEnded { if !searching && canToggle { dragTask(task, list, $0, true) } })
                            .background {
                                if visible {
                                    GeometryReader { g in
                                        Color.clear.preference(key: TaskRowFrames.self, value: [pin: g.frame(in: .named("widget-task-lists"))])
                                    }
                                }
                            }
                            .background {
                                if drop?.rowID == task.id, drop?.relation == .child {
                                    RoundedRectangle(cornerRadius: 5).fill(mint.opacity(0.16)).allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: drop?.relation == .after ? .bottom : .top) {
                                if drop?.rowID == task.id, drop?.relation != .child {
                                    Rectangle().fill(mint).frame(height: 2).allowsHitTesting(false)
                                }
                            }
                            .opacity(draggingTask == pin ? 0.55 : 1)
                            .padding(.bottom,visible ? density.spacing(8,14)*scale:0)
                            .frame(height:visible ? nil:0,alignment:.top).clipped()
                            .opacity(visible ? 1:0).allowsHitTesting(visible).accessibilityHidden(!visible)
                            .id(focusID)
                            if visible,let id=newTaskID {
                                if task.id==afterBranch {
                                    let indentTarget = canToggle && !task.conflict && !task.completed ? task.id : nil
                                    draftEditor(id, tree: tree, indentTarget: indentTarget, previousID: task.id)
                                } else if draftAfterID == nil, draftParentID == task.id, !collapsed.contains(task.id) {
                                    draftEditor(id, tree: tree, previousID: task.id)
                                }
                            }
                        }
                }.frame(maxWidth:.infinity,alignment:.leading)

                if searching && shown.isEmpty { Text("אין משימות תואמות").boardFont(10).foregroundStyle(.secondary) }
                if !searching {
                    HStack {
                        if moreCount>0 || showAll {
                            Button { showAll.toggle() } label: {
                                HStack(spacing:4) {
                                    Image(systemName:showAll ? "chevron.up":"chevron.down")
                                    if !showAll { Text("\(moreCount)") }
                                }.boardFont(10,weight:.medium).foregroundStyle(mint)
                            }.buttonStyle(.plain).help(showAll ? "הצג פחות":"הצג עוד \(moreCount)")
                             .accessibilityLabel(showAll ? "הצג פחות":"הצג עוד \(moreCount)")
                             .taskKeyboardTarget(.more(listID)).id(TaskFocusID.more(listID))
                        }
                        Spacer()
                        let done=rows.filter { $0.completed && $0.checkable != false && undoTokens[$0.id]==nil }.count
                        if done>0 {
                            Button { showCompleted.toggle() } label: {
                                HStack(spacing:4) {
                                    Image(systemName:showCompleted ? "checkmark.circle.fill":"checkmark.circle")
                                    Text("\(done)")
                                }.boardFont(9).foregroundStyle(.secondary)
                            }.buttonStyle(.plain).help(showCompleted ? "הסתר משימות שהושלמו":"הצג משימות שהושלמו")
                             .accessibilityLabel(showCompleted ? "הסתר משימות שהושלמו":"הצג \(done) משימות שהושלמו")
                             .taskKeyboardTarget(.completed(listID)).id(TaskFocusID.completed(listID))
                        }
                    }
                }
                }
            } else { Text("לא נמצאה רשימת משימות").boardFont(10);Spacer() }
        }.padding(density.spacing(9,12))
            .frame(maxWidth:.infinity)
            .frame(minHeight:39,alignment:.topLeading)
            .background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(Color.white.opacity(0.065),lineWidth:0.5))
            .contextMenu {
                if let list=selected {
                    Button("הוספת משימה לרשימת "+list.title,action:addTask)
                }
                if let url=safeURL(column.sourceURL) { Link("פתיחת דף המשימות",destination:url) }
                Button("הוצאה לעמודה נפרדת",action:detach)
            }
            .multilineTextAlignment(.leading)
            .onChange(of: rowGestureActive) { _, active in if !active { cancelDrag(listID) } }
        .onChange(of: revealDrop) { _, request in if request?.pin.listID == listID { showAll = true } }
        .onChange(of:addRequest) { _,request in if let request { openRequestedDraft(request) } }
            .alert("למחוק את המשימה?",isPresented:$deletionAlert,presenting:deleteTask) { task in
                Button("מחיקה",role:.destructive) { deletionFailed = !edits.deleteTask(task,listID:listID,snapshot:snapshot) }
                Button("ביטול",role:.cancel) {}
            } message: { task in Text(task.text) }
            .alert("המשימה לא נמחקה",isPresented:$deletionFailed) { Button("אישור",role:.cancel) {} }
            .alert("המשימה לא הוזחה",isPresented:$indentFailed) { Button("אישור",role:.cancel) {} }
    }
}
