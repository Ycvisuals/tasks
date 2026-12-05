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
struct LocalEdit: Codable, Identifiable {
    let id: String
    let sequence: Int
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
}
struct EditOutbox: Codable {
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
struct DisplayLine: Identifiable {
    var row: TaskLine
    var pending = false
    var conflict = false
    var id: String { row.id }
}
func editDecoder() -> JSONDecoder { let d=JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
func editEncoder() -> JSONEncoder { let e=JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted,.sortedKeys]; return e }
@MainActor final class LocalEditStore: ObservableObject {
    @Published var outbox = EditOutbox()
    @Published var acknowledgements = EditAcknowledgements()
    @Published var error: String?
    let outboxURL: URL
    let acknowledgementURL: URL
    private var timer: Timer?
    private var lastOutboxData:Data?
    private var lastAckData:Data?
    init(outboxURL:URL,acknowledgementURL:URL) {
        self.outboxURL=outboxURL; self.acknowledgementURL=acknowledgementURL
        reload()
        timer=Timer.scheduledTimer(withTimeInterval:2,repeats:true) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
    }
    func reload() {
        if let d=try? Data(contentsOf:outboxURL),d != lastOutboxData,let v=try? editDecoder().decode(EditOutbox.self,from:d),[1,2].contains(v.schemaVersion) { outbox=v;lastOutboxData=d }
        if let d=try? Data(contentsOf:acknowledgementURL),d != lastAckData,let v=try? editDecoder().decode(EditAcknowledgements.self,from:d),v.schemaVersion==1 { acknowledgements=v;lastAckData=d }
    }
    @discardableResult func save(columnID:String,row:TaskLine,text:String,isNew:Bool,baseRevision:Int) -> Bool {
        let cleaned=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !cleaned.isEmpty,cleaned.count<=2000,isNew ? columnID == "tasks" : true else { error="יש להזין טקסט קצר וברור."; return false }
        if !isNew && cleaned == row.text { return true }
        let lockURL=outboxURL.appendingPathExtension("lock")
        let fd=open(lockURL.path,O_CREAT|O_RDWR,S_IRUSR|S_IWUSR)
        guard fd>=0 else { error="לא ניתן לשמור כרגע. השינוי עדיין לא נשלח."; return false }
        defer { flock(fd,LOCK_UN); close(fd) }
        guard flock(fd,LOCK_EX)==0 else { error="לא ניתן לנעול את קובץ העריכות."; return false }
        do {
            var latest=EditOutbox()
            if FileManager.default.fileExists(atPath:outboxURL.path) { latest=try editDecoder().decode(EditOutbox.self,from:Data(contentsOf:outboxURL)) }
            guard [1,2].contains(latest.schemaVersion) else { throw NSError(domain:"Edits",code:1) }
            latest.revision += 1
            latest.edits.append(LocalEdit(id:UUID().uuidString,sequence:latest.revision,columnID:columnID,rowID:row.id,operation:isNew ? "add":"replace",section:row.section,baseText:isNew ? nil:row.text,text:cleaned,createdAt:Date(),baseSnapshotRevision:baseRevision))
            try editEncoder().encode(latest).write(to:outboxURL,options:.atomic)
            outbox=latest; error=nil; return true
        } catch { self.error="לא ניתן לשמור כרגע. השינוי עדיין לא נשלח."; return false }
    }
    @discardableResult func append(_ edit:LocalEdit) -> Bool {
        let fd=open(outboxURL.appendingPathExtension("lock").path,O_CREAT|O_RDWR,S_IRUSR|S_IWUSR)
        guard fd>=0 else { error="לא ניתן לשמור את העריכה.";return false }
        defer { flock(fd,LOCK_UN);close(fd) }
        guard flock(fd,LOCK_EX)==0 else { return false }
        do {
            var latest=EditOutbox()
            if FileManager.default.fileExists(atPath:outboxURL.path) { latest=try editDecoder().decode(EditOutbox.self,from:Data(contentsOf:outboxURL)) }
            guard [1,2].contains(latest.schemaVersion) else { throw NSError(domain:"Edits",code:2) }
            latest.schemaVersion=2; latest.revision += 1
            latest.edits.append(LocalEdit(id:edit.id,sequence:latest.revision,columnID:edit.columnID,rowID:edit.rowID,operation:edit.operation,section:edit.section,baseText:edit.baseText,text:edit.text,createdAt:edit.createdAt,baseSnapshotRevision:edit.baseSnapshotRevision,target:edit.target,listID:edit.listID,baseCompleted:edit.baseCompleted,completed:edit.completed,basePageHash:edit.basePageHash,parentID:edit.parentID))
            try editEncoder().encode(latest).write(to:outboxURL,options:.atomic)
            outbox=latest;error=nil;return true
        } catch { self.error="השמירה לא הצליחה. העריכה לא נשלחה.";return false }
    }
    func pending(target:String,revision:Int) -> [LocalEdit] {
        let acks=Dictionary(acknowledgements.acknowledgements.map { ($0.editID,$0) },uniquingKeysWith:{ _,n in n })
        let selected=outbox.edits.filter { $0.target==target }
        func key(_ e:LocalEdit)->String { (e.listID ?? e.columnID)+"/"+e.rowID+"/"+(e.operation=="setCompleted" ? "completed":"text") }
        var through:[String:Int]=[:]
        for e in selected { if let a=acks[e.id],a.status=="applied",revision>=a.snapshotRevision { through[key(e)]=max(through[key(e)] ?? 0,e.sequence) } }
        return selected.filter { $0.sequence>(through[key($0)] ?? 0) }.sorted { $0.sequence<$1.sequence }
    }
    func isConflict(_ id:String)->Bool { acknowledgements.acknowledgements.last(where: { $0.editID==id })?.status=="conflict" }
    func columnTitle(_ column:WorkColumn,revision:Int)->String { pending(target:"columnTitle",revision:revision).last(where:{ $0.columnID==column.id })?.text ?? column.title }
    func lists(_ source:[PageTaskList],revision:Int)->[PageTaskList] {
        var lists=source
        let listEdits=pending(target:"pageList",revision:revision)
        let taskEdits=pending(target:"pageTask",revision:revision)
        for e in listEdits+taskEdits {
            if let id=e.listID,!lists.contains(where:{ $0.id==id }) { lists.append(PageTaskList(id:id,title:"עריכות שמורות · מקור שהשתנה",items:[])) }
        }
        for e in listEdits { if let i=lists.firstIndex(where:{ $0.id==e.listID }) { lists[i].title=e.text } }
        for e in taskEdits {
            guard let i=lists.firstIndex(where:{ $0.id==e.listID }) else { continue }
            if !lists[i].items.contains(where:{ $0.id==e.rowID }) {
                lists[i].items.append(PageTask(id:e.rowID,text:e.operation=="setCompleted" ? e.text:e.baseText ?? e.text,completed:e.baseCompleted ?? false,parentID:e.parentID,pending:true,conflict:e.operation != "add",missingSource:e.operation != "add"))
            }
            guard let j=lists[i].items.firstIndex(where:{ $0.id==e.rowID }) else { continue }
            if e.operation=="setCompleted",let value=e.completed { lists[i].items[j].completed=value }
            else { lists[i].items[j].text=e.text }
            lists[i].items[j].pending=true
            lists[i].items[j].conflict=lists[i].items[j].conflict || isConflict(e.id)
        }
        return lists
    }
    func saveDraft(_ draft:EditDraft,columnID:String,text:String)->Bool {
        guard let target=draft.target else {
            var row=draft.row;if let base=draft.baseText { row.text=base }
            return save(columnID:columnID,row:row,text:text,isNew:draft.isNew,baseRevision:draft.revision)
        }
        let cleaned=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !cleaned.isEmpty,!cleaned.contains("\n"),!cleaned.contains("\r"),cleaned.count <= (target=="pageTask" ? 2000:120) else { error="יש להזין שורה אחת שאינה ריקה, עד 120 תווים בכותרת או 2,000 במשימה.";return false }
        if !draft.isNew && draft.baseText == nil && cleaned==draft.row.text { return true }
        return append(LocalEdit(id:UUID().uuidString,sequence:0,columnID:columnID,rowID:draft.row.id,operation:draft.isNew ? "add":target=="pageTask" ? "replace":"rename",section:"current",baseText:draft.isNew ? nil:draft.baseText ?? draft.row.text,text:cleaned,createdAt:Date(),baseSnapshotRevision:draft.revision,target:target,listID:draft.listID,basePageHash:draft.pageHash))
    }
    func toggle(_ task:PageTask,listID:String,snapshot:Snapshot)->Bool {
        guard task.checkable != false else { return false }
        return append(LocalEdit(id:UUID().uuidString,sequence:0,columnID:"tasks",rowID:task.id,operation:"setCompleted",section:"current",baseText:nil,text:task.text,createdAt:Date(),baseSnapshotRevision:snapshot.revision,target:"pageTask",listID:listID,baseCompleted:task.completed,completed:!task.completed,basePageHash:snapshot.taskPage?.hash))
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
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context:Context) -> NSScrollView {
        let scroll=NSTextView.scrollableTextView(); let view=scroll.documentView as! NSTextView
        view.delegate=context.coordinator; view.isRichText=false; view.isEditable=true; view.isSelectable=true; view.font=NSFont.systemFont(ofSize:13)
        view.alignment = .right; view.baseWritingDirection = .rightToLeft; view.textColor = .labelColor
        view.backgroundColor = .clear; view.drawsBackground=false; view.textContainerInset=NSSize(width:8,height:8)
        view.isAutomaticQuoteSubstitutionEnabled=false; view.string=text; return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        context.coordinator.parent=self
        let view=scroll.documentView as! NSTextView
        if view.string != text { view.string=text }
    }
    class Coordinator:NSObject,NSTextViewDelegate {
        var parent:RTLTextEditor
        init(_ parent:RTLTextEditor) { self.parent=parent }
        func textDidChange(_ notification:Notification) { if let view=notification.object as? NSTextView { parent.text=view.string } }
    }
}
struct EditDraft:Identifiable {
    let row:TaskLine
    let isNew:Bool
    let revision:Int
    var baseText:String? = nil
    var target:String? = nil
    var listID:String? = nil
    var pageHash:String? = nil
    var id:String { row.id }
}
struct EditLinePopover:View {
    let draft:EditDraft
    let save:(String)->Bool
    let cancel:()->Void
    @State var text:String
    @State var failed=false
    init(draft:EditDraft,save:@escaping(String)->Bool,cancel:@escaping()->Void) { self.draft=draft;self.save=save;self.cancel=cancel;_text=State(initialValue:draft.row.text) }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(draft.isNew ? "הוספת משימה":["pageList","columnTitle"].contains(draft.target ?? "") ? "עריכת כותרת":"עריכת השורה").font(.system(size:15,weight:.semibold))
            if let base=draft.baseText,base != draft.row.text {
                Text(rtl("המקור השתנה במקביל: "+base)).font(.system(size:10)).foregroundStyle(.orange).lineLimit(3)
            }
            RTLTextEditor(text:$text).frame(height:105).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
            Text(failed ? "השמירה לא הצליחה. אפשר לנסות שוב.":"נשמר מיד בלוח. dot תקבל את העדכון בסנכרון הבא כשהמק זמין.")
                .font(.system(size:10)).foregroundStyle(failed ? Color.red:Color.secondary).fixedSize(horizontal:false,vertical:true)
            HStack { Button("ביטול",action:cancel); Spacer(); Button("שמירה") { failed = !save(text) }.buttonStyle(.borderedProminent).disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) }
        }.padding(16).frame(width:340).environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
    }
}
struct EditableRows:View {
    let title:String
    let lines:[DisplayLine]
    let next:Bool
    let saver:(TaskLine)->((String)->Bool)
    @Environment(\.boardScale) var scale
    var body:some View {
        VStack(alignment:.leading,spacing:5*scale) {
            Text(rtl(title)).boardFont(9,weight:.medium).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
            ForEach(lines) { line in
                HStack(alignment:.top,spacing:5*scale) {
                    Image(systemName:next ? "arrow.left":"circle.fill").boardFont(next ? 7:3,weight:.medium).foregroundStyle(next ? mint:Color.secondary).frame(width:7*scale,height:13*scale)
                    InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,doubleClick:safeURL(line.row.url).map { url in { NSWorkspace.shared.open(url) } },save:saver(line.row))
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
    let store=LocalEditStore(outboxURL:directory.appendingPathComponent("outbox.json"),acknowledgementURL:directory.appendingPathComponent("acks.json"))
    let snapshot=try decodeSnapshot(Data(contentsOf:statusURL)); let column=snapshot.columns.first { $0.id=="tasks" }!
    let original=store.rows(column,revision:snapshot.revision).first!.row
    try check(store.save(columnID:"tasks",row:original,text:"בדיקת עריכה",isNew:false,baseRevision:snapshot.revision),"save")
    try check(store.rows(column,revision:snapshot.revision).first?.row.text == "בדיקת עריכה","immediate overlay")
    let edit=store.outbox.edits[0]
    try check(edit.baseText==original.text && edit.sequence==1,"base text and sequence")
    let restored=LocalEditStore(outboxURL:store.outboxURL,acknowledgementURL:store.acknowledgementURL)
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
    let fresh=LocalEditStore(outboxURL:store.outboxURL,acknowledgementURL:store.acknowledgementURL)
    try check(fresh.outbox.schemaVersion==2 && fresh.outbox.edits.count==store.outbox.edits.count,"v2 reload persistence")
    try check(!store.toggle(PageTask(id:"context",text:"הקשר",completed:false,checkable:false),listID:page.id,snapshot:snapshot),"noncheckbox context protected")
    try check(store.rows(column,revision:snapshot.revision).allSatisfy { $0.id != "title" && $0.id != "task-a" },"Page/title ops do not corrupt legacy rows")
    let conflictingDraft=EditDraft(row:TaskLine(id:"task-a",section:"current",text:"התוכן שלי",url:nil),isNew:false,revision:snapshot.revision,baseText:"מקור חדש",target:"pageTask",listID:page.id,pageHash:"hash-new")
    let previousCount=store.outbox.edits.count
    try check(store.saveDraft(conflictingDraft,columnID:"tasks",text:"התוכן שלי"),"keep local text when reconciling")
    try check(store.outbox.edits.count==previousCount+1 && store.outbox.edits.last?.baseText=="מקור חדש","conflict resubmission has new canonical base")
    let orphans=store.lists([],revision:snapshot.revision)
    try check(orphans.contains { $0.items.contains { $0.id=="task-a" && $0.missingSource && $0.conflict && $0.text=="התוכן שלי" } },"missing source retains visible proposal")
    try check(!store.saveDraft(textDraft,columnID:"tasks",text:"שורה\nנוספת"),"unsupported multiline rejected before queue")
    print("PASS 31 edit tests (v1 and Page v2): save, overlay, base version, persistence, add, pending receipt, applied receipt, conflict retention, empty guard, column guard, safe links, isolated files")
}
