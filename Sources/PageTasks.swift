import SwiftUI
import AppKit

struct PageProvenance: Codable {
    var pageID: String
    var blockID: String
    var hash: String
    var checkedAt: Date
}
struct PageTask: Codable, Identifiable {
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
struct PageTaskList: Codable, Identifiable {
    var id: String
    var title: String
    var items: [PageTask]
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
    var conflict=rows[1];conflict.conflict=true
    try check(tree.visible(conflict,collapsed:["p"]),"conflicts stay visible")
    var orphan=rows[1];orphan.missingSource=true
    try check(tree.visible(orphan,collapsed:["p"]),"orphan proposals stay visible")
    let cycle=[PageTask(id:"a",text:"A",completed:false,parentID:"b"),PageTask(id:"b",text:"B",completed:false,parentID:"a")]
    try check(PageTaskTree(cycle).ancestors(of:cycle[0]) == ["b"],"malformed cycle is bounded")
    print("PASS 8 task disclosure tests: default, parent detection, descendants, nested folds, depth, conflicts, orphans, cycle guard")
}
struct PageTasksCard: View {
    let column:WorkColumn
    let snapshot:Snapshot
    @ObservedObject var layout:LayoutStore
    @ObservedObject var edits:LocalEditStore
    let draggable:()->NSItemProvider
    let detach:()->Void
    let listID:String
    var folded:Bool { layout.model.isPaneCollapsed("list:"+listID) }
    @Environment(\.boardScale) var scale
    var lists:[PageTaskList] { edits.lists(snapshot.taskLists ?? [],revision:snapshot.revision) }
    var selected:PageTaskList? { lists.first(where: { $0.id==listID }) }
    @State private var newTaskID:String?
    func taskSaver(_ task:PageTask,isNew:Bool=false)->((String)->Bool) {
        guard let list=selected else { return { _ in false } }
        let base=task.conflict ? snapshot.taskLists?.first(where:{ $0.id==list.id })?.items.first(where:{ $0.id==task.id })?.text:nil
        let draft=EditDraft(row:TaskLine(id:task.id,section:"current",text:task.text,url:task.url),isNew:isNew,revision:snapshot.revision,baseText:base,target:"pageTask",listID:list.id,pageHash:snapshot.taskPage?.hash)
        return { text in
            let result=edits.saveDraft(draft,columnID:"tasks",text:text)
            if result && isNew { newTaskID=nil };return result
        }
    }
    func listTitleSaver()->((String)->Bool) {
        guard let list=selected else { return { _ in false } }
        let base=listConflict ? snapshot.taskLists?.first(where:{ $0.id==list.id })?.title:nil
        let draft=EditDraft(row:TaskLine(id:"title",section:"current",text:list.title,url:nil),isNew:false,revision:snapshot.revision,baseText:base,target:"pageList",listID:list.id,pageHash:snapshot.taskPage?.hash)
        return { text in edits.saveDraft(draft,columnID:"tasks",text:text) }
    }
    func columnTitleSaver()->((String)->Bool) {
        let draft=EditDraft(row:TaskLine(id:"title",section:"current",text:edits.columnTitle(column,revision:snapshot.revision),url:nil),isNew:false,revision:snapshot.revision,baseText:titleConflict ? column.title:nil,target:"columnTitle")
        return { text in edits.saveDraft(draft,columnID:"tasks",text:text) }
    }
    var titleConflict:Bool { edits.pending(target:"columnTitle",revision:snapshot.revision).last(where:{ $0.columnID=="tasks" }).map { edits.isConflict($0.id) } ?? false }
    var listConflict:Bool { edits.pending(target:"pageList",revision:snapshot.revision).last(where:{ $0.listID==selected?.id }).map { edits.isConflict($0.id) } ?? false }
    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:5) {
                Image(systemName:"checklist").boardFont(11,weight:.medium).foregroundStyle(mint)
                InlineEditableText(text:edits.columnTitle(column,revision:snapshot.revision),size:12,weight:.semibold,lineLimit:1,conflict:titleConflict,save:columnTitleSaver())
                Spacer(minLength:1)
                PaneFoldButton(title:selected?.title ?? "משימות",folded:folded) {
                    layout.update { $0.togglePane("list:"+listID) }
                }
            }.contentShape(Rectangle()).onDrag(draggable)
            if let list=selected {
                if !folded { Divider().opacity(0.6) }
                HStack(spacing:4) {
                    InlineEditableText(text:list.title,size:10,weight:.semibold,lineLimit:1,pending:edits.pending(target:"pageList",revision:snapshot.revision).contains(where:{ $0.listID==list.id }),conflict:listConflict,save:listTitleSaver())
                    Spacer(minLength:0)
                    Text("\(list.items.filter { $0.checkable != false && !$0.completed }.count)").boardFont(9).foregroundStyle(.secondary).help("משימות פתוחות")
                }
                if !folded {
                if let id=newTaskID {
                    InlineEditableText(text:"",startEditing:true,onCancel:{ newTaskID=nil },save:taskSaver(PageTask(id:id,text:"",completed:false),isNew:true)).id(id)
                }
                ScrollView(.vertical) {
                    let tree=PageTaskTree(list.items)
                    let collapsed=Set(layout.model.collapsedTaskIDs?[list.id] ?? [])
                    VStack(alignment:.leading,spacing:0) {
                        ForEach(list.items) { task in
                            let visible=tree.visible(task,collapsed:collapsed)
                            HStack(alignment:.top,spacing:5*scale) {
                                if tree.parentIDs.contains(task.id) {
                                    let folded=collapsed.contains(task.id)
                                    Button { layout.update { $0.toggleTask(task.id,listID:list.id) } } label: {
                                        Image(systemName:folded ? "chevron.left":"chevron.down")
                                            .flipsForRightToLeftLayoutDirection(false)
                                            .boardFont(9,weight:.semibold).foregroundStyle(.secondary)
                                            .frame(width:16*scale,height:18*scale).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                        .help(folded ? "הרחבת תתי־המשימות":"כיווץ תתי־המשימות")
                                        .accessibilityLabel((folded ? "הרחב תתי־משימות: ":"כווץ תתי־משימות: ")+task.text)
                                        .accessibilityValue(folded ? "מכווץ":"מורחב")
                                }
                                if task.checkable != false {
                                    Button { _=edits.toggle(task,listID:list.id,snapshot:snapshot) } label: {
                                        Image(systemName:task.completed ? "checkmark.circle.fill":"circle").boardFont(11).foregroundStyle(task.completed ? mint:Color.secondary).frame(width:13*scale,height:16*scale)
                                    }.buttonStyle(.plain).disabled(task.missingSource).help(task.completed ? "סימון כלא הושלם":"סימון כהושלם").accessibilityLabel((task.completed ? "לא הושלם: ":"הושלם: ")+task.text)
                                }
                                InlineEditableText(text:task.text,size:task.checkable == false ? 9.5:10.5,weight:task.checkable == false ? .semibold:.regular,pending:task.pending,conflict:task.conflict,editable:!task.missingSource,isVisible:visible,doubleClick:safeURL(task.url).map { url in { NSWorkspace.shared.open(url) } },save:taskSaver(task))
                                    .foregroundStyle(task.completed ? Color.secondary:Color.primary).strikethrough(task.completed)

                            }.padding(.leading,CGFloat(min(tree.ancestors(of:task).count,6))*12*scale)
                            .contextMenu { if let url=safeURL(task.url) { Link("פתיחת הקישור",destination:url) } }
                            .padding(.bottom,visible ? 8*scale:0)
                            .frame(height:visible ? nil:0,alignment:.top).clipped()
                            .opacity(visible ? 1:0).allowsHitTesting(visible).accessibilityHidden(!visible)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.bottom,2)
                }.scrollIndicators(.visible).clipped()
                HStack(spacing:5) {
                    Button { newTaskID=UUID().uuidString } label: { Image(systemName:"plus").boardFont(10) }.buttonStyle(.plain).help("הוספת משימה לרשימת "+list.title).accessibilityLabel("הוספת משימה")
                    if let url=safeURL(column.sourceURL) { Link(destination:url) { Image(systemName:"arrow.up.left.square").boardFont(9) }.help("פתיחת דף המשימות") }
                    let pending=edits.pending(target:"pageTask",revision:snapshot.revision).filter { $0.listID==list.id }.count+edits.pending(target:"pageList",revision:snapshot.revision).filter { $0.listID==list.id }.count
                    Text(pending>0 ? "\(pending) ממתינים לסנכרון":"סונכרן \(dateText(snapshot.taskPage?.checkedAt ?? column.verifiedAt))").boardFont(8).foregroundStyle(pending>0 ? mint:Color.secondary).lineLimit(1)
                    Spacer(minLength:0)
                }
                }
            } else { Text("לא נמצאה רשימת משימות").boardFont(10);Spacer() }
        }.padding(9)
            .frame(maxWidth:.infinity)
            .frame(height:folded ? 58:expandedPaneHeight,alignment:.topLeading).clipped()
            .background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(Color.white.opacity(0.065),lineWidth:0.5))
            .contextMenu { Button("הוצאה לעמודה נפרדת",action:detach) }
            .multilineTextAlignment(.leading)
    }
}
