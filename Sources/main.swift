import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

struct Snapshot: Codable {
    let schemaVersion: Int
    let revision: Int
    let updatedAt: Date
    let checkedAt: Date
    let syncMode: String
    let syncNote: String
    let columns: [WorkColumn]
    let taskLists: [PageTaskList]?
    let taskPage: PageProvenance?
}
struct DailyNews: Decodable {
    let date: String
    let messageID: String
    let items: [Story]
    struct Story: Decodable { let title: String; let detail: String; let url: URL }
}
struct WorkColumn: Codable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    let status: String
    let summary: String
    let current: [String]
    let next: [String]
    let verifiedAt: Date
    let sourceLabel: String
    let sourceURL: String?
    let items: [TaskLine]?
    let stages: [WorkStage]?
}
let home = FileManager.default.homeDirectoryForCurrentUser
let root: URL = {
    if let override = ProcessInfo.processInfo.environment["DOT_PROGRESS_DATA_DIR"], !override.isEmpty {
        return URL(fileURLWithPath:override,isDirectory:true)
    }
    let app = Bundle.main.bundleURL
    if app.pathExtension=="app" {
        let parent = app.deletingLastPathComponent()
        if parent.lastPathComponent=="build" { return parent.deletingLastPathComponent() }
    }
    return home.appendingPathComponent("dot-progress",isDirectory:true)
}()
let statusURL = root.appendingPathComponent("status.json")
let isRendering = CommandLine.arguments.contains(where: { $0.hasPrefix("--render") || $0 == "--ui-tests" })
func decodeSnapshot(_ data: Data) throws -> Snapshot {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let result = try decoder.decode(Snapshot.self, from: data)
    guard result.schemaVersion == 1, result.revision >= 1,
          !result.columns.isEmpty, result.columns.count <= 12,
          Set(result.columns.map(\.id)).count == result.columns.count else {
        throw NSError(domain: "dot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid status format"])
    }
    return result
}
@MainActor final class BoardStore: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var news: DailyNews?
    private var lastNewsBytes: Data?
    @Published var error: String?
    @Published var now = Date()
    private var lastData: Data?
    private var timer: Timer?
    init() {
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.now = Date(); self?.reload() }
        }
    }
    func reload() {
        if let bytes = try? Data(contentsOf:root.appendingPathComponent("daily-news.json")),
           bytes != lastNewsBytes, let next = try? JSONDecoder().decode(DailyNews.self,from:bytes),
           next.items.count <= 5, next.items.allSatisfy({ $0.url.scheme == "https" }) {
            lastNewsBytes = bytes; news = next
            let receipt = ["date":next.date,"messageID":next.messageID]
            if let payload = try? JSONEncoder().encode(receipt) {
                try? payload.write(to:root.appendingPathComponent(isRendering ? "qa-news-display-receipt.json":"news-display-receipt.json"),options:.atomic)
            }
        }
        do {
            let bytes = try Data(contentsOf: statusURL)
            if bytes != lastData {
                let next = try decodeSnapshot(bytes)
                if let old = snapshot, next.revision < old.revision {
                    throw NSError(domain: "dot", code: 2, userInfo: [NSLocalizedDescriptionKey: "Older snapshot rejected"])
                }
                snapshot = next; lastData = bytes
                // Receipt proves that the running view model consumed this exact revision.
                let receipt: [String: Any] = ["revision": next.revision, "loadedAt": ISO8601DateFormatter().string(from: Date()), "columnIDs": next.columns.map(\.id)]
                if let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) {
                    try? data.write(to: root.appendingPathComponent(isRendering ? "qa-display-receipt.json":"display-receipt.json"), options: .atomic)
                }
            }
            error = nil
        } catch {
            self.error = snapshot == nil ? "אין עדיין עדכון זמין. ממתינה לקובץ הסטטוס." : "לא ניתן לקרוא את העדכון האחרון. מוצגת הגרסה התקינה האחרונה."
        }
    }
}
func dateText(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "he_IL"); f.dateFormat = "dd.MM · HH:mm"; return f.string(from: date)
}
func statusText(_ status: String) -> String {
    ["active":"בטיפול", "waiting":"ממתין", "blocked":"חסום", "done":"הושלם", "unknown":"לא אומת"][status] ?? "לא אומת"
}
func statusColor(_ status: String) -> Color {
    switch status { case "active": return Color(red:0.54,green:0.86,blue:0.74)
    case "waiting": return Color(red:0.96,green:0.74,blue:0.43)
    case "blocked": return Color(red:0.96,green:0.57,blue:0.52)
    case "done": return Color(red:0.55,green:0.74,blue:0.97)
    default: return .secondary }
}
struct NativeMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView(); view.material = .hudWindow; view.blendingMode = .behindWindow; view.state = .active; view.appearance = NSAppearance(named:.darkAqua); return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

let boardBaseHeight: CGFloat = 615
let boardBaseWidth: CGFloat = 420
let expandedPaneHeight: CGFloat = 240

struct PaneFoldButton: View {
    let title: String
    let folded: Bool
    let action: () -> Void
    var body: some View {
        Button(action:action) {
            Image(systemName: folded ? "chevron.left":"chevron.down").boardFont(9,weight:.semibold)
                .flipsForRightToLeftLayoutDirection(false).frame(width:21,height:18).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(mint)
            .help(folded ? "הרחבה":"מזעור").accessibilityLabel((folded ? "הרחבה: ":"מזעור: ")+title)
    }
}
let mint = Color(red:0.54,green:0.86,blue:0.74)
struct CompactBullets: View {
    let title: String; let items: [String]; let next: Bool
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).boardFont(9,weight:.medium).foregroundStyle(.secondary)
            ForEach(Array(items.enumerated()),id:\.offset) { _,item in
                HStack(alignment:.top,spacing:5) {
                    Image(systemName:next ? "arrow.left":"circle.fill").boardFont(next ? 7:3,weight:.medium)
                        .foregroundStyle(next ? mint:Color.secondary).frame(width:7,height:13)
                    Text(rtl(item)).boardFont(10.5).lineSpacing(1).fixedSize(horizontal:false,vertical:true)
                }
            }
        }
    }
}
struct CompactCard: View {
    let column: WorkColumn
    let revision: Int
    @ObservedObject var edits:LocalEditStore
    @Environment(\.boardScale) var scale
    let draggable: () -> NSItemProvider
    let detach: () -> Void
    var compressed = false
    let folded: Bool
    let toggleFold: () -> Void
    @State private var details = false
    var displayTitle:String { edits.columnTitle(column,revision:revision) }
    var titleEdit:LocalEdit? { edits.pending(target:"columnTitle",revision:revision).last(where:{ $0.columnID==column.id }) }
    func titleSaver()->((String)->Bool) {
        let base=titleEdit.map { edits.isConflict($0.id) } == true ? column.title:nil
        let draft=EditDraft(row:TaskLine(id:"title",section:"current",text:displayTitle,url:nil),isNew:false,revision:revision,baseText:base,target:"columnTitle")
        return { text in edits.saveDraft(draft,columnID:column.id,text:text) }
    }
    var rows:[DisplayLine] { edits.rows(column,revision:revision) }
    var currentRows:[DisplayLine] { rows.filter { $0.row.section == "current" } }
    var nextRows:[DisplayLine] { rows.filter { $0.row.section == "next" } }
    func rowSaver(_ row:TaskLine)->((String)->Bool) {
        let conflicting=rows.first(where:{ $0.id==row.id })?.conflict == true
        let base=conflicting ? (column.items?.first(where:{ $0.id==row.id })?.text ?? row.text):nil
        let draft=EditDraft(row:row,isNew:false,revision:revision,baseText:base)
        return { text in edits.saveDraft(draft,columnID:column.id,text:text) }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:5) {
                Image(systemName:column.symbol).boardFont(11,weight:.medium).foregroundStyle(mint)
                InlineEditableText(text:displayTitle,size:12,weight:.semibold,lineLimit:1,pending:titleEdit != nil,conflict:titleEdit.map { edits.isConflict($0.id) } ?? false,doubleClick:{ details=true },save:titleSaver())
                Spacer(minLength:2)
                Circle().fill(statusColor(column.status)).frame(width:5,height:5)
                Text(statusText(column.status)).boardFont(8.5,weight:.medium).foregroundStyle(statusColor(column.status)).lineLimit(1).fixedSize()
                PaneFoldButton(title:displayTitle,folded:folded,action:toggleFold)
            }
            .contentShape(Rectangle()).onDrag(draggable)
            .help("\(column.title) · \(statusText(column.status))\n\(column.summary)\nלחיצה לעריכת הכותרת · לחיצה כפולה לפרטים · גרירה לשינוי סדר או קיבוץ")
            .accessibilityLabel("\(column.title), \(statusText(column.status)), \(column.summary)")
            if !folded {
            Divider().opacity(0.6)
            if let stages=column.stages,!stages.isEmpty {
                VStack(alignment:.leading,spacing:3*scale) {
                    Text(rtl("\(stages.filter(\.complete).count) מתוך \(stages.count) שלבים")).boardFont(8).foregroundStyle(.secondary)
                    ProgressView(value:Double(stages.filter(\.complete).count),total:Double(stages.count)).progressViewStyle(.linear).tint(mint)
                }.help(stages.map { ($0.complete ? "✓ ":"○ ")+$0.title }.joined(separator:"\n"))
            }
            if compressed {
                VStack(alignment:.leading,spacing:6) {
                    if let line=currentRows.first { InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,save:rowSaver(line.row)) } else { Text(rtl(column.summary)).boardFont(10.5).lineLimit(2) }
                    HStack(alignment:.top,spacing:4) {
                        Image(systemName:"arrow.left").boardFont(7).foregroundStyle(mint).frame(height:12)
                        if let line=nextRows.first { InlineEditableText(text:line.row.text,size:10,pending:line.pending,conflict:line.conflict,save:rowSaver(line.row)) } else { Text("אין צעד נוסף").boardFont(10) }
                    }
                    Spacer(minLength:0)
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment:.leading,spacing:10) {
                        EditableRows(title:["crm","whatsapp"].contains(column.id) ? "האחרון שבוצע":"איפה עומדים",lines:currentRows,next:false,saver:rowSaver)
                        if column.id != "tasks" { EditableRows(title:"מה נשאר",lines:nextRows,next:true,saver:rowSaver) }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.bottom,1)
                }.scrollIndicators(.visible).clipped()
            }
            HStack(spacing:4) {
                Button { details = true } label: { Image(systemName:"info.circle").boardFont(8.5) }.buttonStyle(.plain).help("כל הפרטים")
                if let url = safeURL(column.sourceURL) {
                    Link(destination:url) { Image(systemName:"arrow.up.left.square").boardFont(9) }.help(column.sourceLabel)
                }
                if column.id == "tasks" {
                    Button { (NSApp.delegate as? AppDelegate)?.presentEditor(columnID:column.id,draft:EditDraft(row:TaskLine(id:"user-"+UUID().uuidString,section:"next",text:"",url:nil),isNew:true,revision:revision)) } label: { Image(systemName:"plus").boardFont(9) }.buttonStyle(.plain).help("הוספת שורה למשימות").accessibilityLabel("הוספת משימה")
                }
                Text("נבדק \(dateText(column.verifiedAt))").boardFont(8).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength:0)
            }.help(column.sourceLabel)
            }
        }
        .padding(9)
        .frame(maxWidth:.infinity)
        .frame(height:folded ? 39:expandedPaneHeight,alignment:.topLeading).clipped()
        .background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(Color.white.opacity(0.065),lineWidth:0.5))
        .contextMenu {
            Text(rtl(column.summary))
            Divider()
            Button("הוצאה לעמודה נפרדת",action:detach)
        }
        .popover(isPresented:$details,arrowEdge:.bottom) {
            VStack(alignment:.leading,spacing:12) {
                HStack { Text(rtl(displayTitle)).boardFont(17,weight:.semibold); Spacer(); Button("סגירה") { details = false }.buttonStyle(.borderless) }
                Text(rtl(column.summary)).boardFont(12).foregroundStyle(.secondary)
                ScrollView { VStack(alignment:.leading,spacing:15) {
                    EditableRows(title:["crm","whatsapp"].contains(column.id) ? "האחרון שבוצע":"איפה עומדים",lines:currentRows,next:false,saver:rowSaver)
                    if column.id != "tasks" { EditableRows(title:"מה נשאר",lines:nextRows,next:true,saver:rowSaver) }
                }.frame(maxWidth:.infinity,alignment:.leading) }
            }.padding(16).frame(width:310,height:350).environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children:.contain)
    }
}
// The transparent native layer receives only unoccupied background presses.
// Card contents and controls keep their own SwiftUI click/drag/scroll handlers.
struct OccupiedRegionsKey: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) { value += nextValue() }
}
extension View {
    func occupiedRegion() -> some View { anchorPreference(key:OccupiedRegionsKey.self,value:.bounds) { [$0] } }
}
final class BackgroundDragView: NSView {
    var occupied: [CGRect] = []
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
    override func hitTest(_ point:NSPoint) -> NSView? {
        let local = convert(point,from:superview)
        guard NSApp.currentEvent?.type == .leftMouseDown,
              bounds.insetBy(dx:7,dy:7).contains(local),
              !occupied.contains(where:{ $0.contains(local) }) else { return nil }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let initial = window.frame
        let start = window.convertPoint(toScreen:event.locationInWindow)
        var moved = false
        while let next = window.nextEvent(matching:[.leftMouseDragged,.leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let point = window.convertPoint(toScreen:next.locationInWindow)
            let dx = point.x-start.x, dy = point.y-start.y
            guard moved || hypot(dx,dy) >= 3 else { continue }
            moved = true
            window.setFrameOrigin(NSPoint(x:initial.minX+dx,y:initial.minY))
        }
        if moved { (NSApp.delegate as? AppDelegate)?.recordInteraction("background-drag-ended") }
    }
}
struct WindowBackgroundDrag: NSViewRepresentable {
    let occupied: [CGRect]
    func makeNSView(context:Context) -> BackgroundDragView { BackgroundDragView() }
    func updateNSView(_ view:BackgroundDragView,context:Context) { view.occupied = occupied }
}
struct ToolButton: View {
    let symbol: String; let help: String; let active: Bool; let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action:action) {
            Image(systemName:symbol).boardFont(10,weight:.medium).foregroundStyle(active ? mint:Color.primary.opacity(0.75))
                .frame(width:23,height:25)
                .background(Color.white.opacity(hovered ? 0.10:0.035),in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain).onHover { hovered = $0 }.help(help).accessibilityLabel(help).occupiedRegion()
    }
}
struct InsertionTarget: View {
    let dropped: () -> Bool
    @State private var over = false
    var body: some View {
        Color.clear.frame(width:5).overlay { if over { RoundedRectangle(cornerRadius:2).fill(mint).frame(width:2) } }
            .onDrop(of:[UTType.plainText],isTargeted:$over) { _ in dropped() }
    }
}
struct CompactBoard: View {
    @ObservedObject var store: BoardStore
    @ObservedObject var layout: LayoutStore
    @ObservedObject var edits: LocalEditStore
    @State private var dragging: String?
    @State private var dropTarget: String?
    @State private var showDropChoice = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }
    func provider(_ value: String) -> NSItemProvider { dragging = value; delegate?.recordInteraction("drag-start:"+value); return NSItemProvider(object:value as NSString) }
    func moveBefore(_ groupID: String?) -> Bool {
        guard let value = dragging else { return false }
        if value.hasPrefix("group:") { layout.update { $0.moveGroup(String(value.dropFirst(6)),before:groupID) } }
        else { layout.update { $0.move(value,before:groupID) } }
        dragging = nil; return true
    }
    func target(_ id: String) -> Bool {
        guard let value = dragging, value != id else { return false }
        if value.hasPrefix("group:") {
            let groupID = layout.model.groups.first(where: { $0.columnIDs.contains(id) })?.id
            return moveBefore(groupID)
        }
        dropTarget = id; showDropChoice = true; delegate?.recordInteraction("drop-on:"+id); return true
    }
    func finish(_ operation: String) {
        guard let source = dragging, let target = dropTarget else { return }
        if operation == "move" {
            let targetGroup = layout.model.groups.first(where: { $0.columnIDs.contains(target) })?.id
            layout.update { $0.move(source,before:targetGroup) }
        } else { layout.update { $0.combine(source,with:target,kind:operation) } }
        dragging = nil; dropTarget = nil
    }
    @ViewBuilder func card(_ id: String, snapshot: Snapshot, compressed: Bool = false) -> some View {
        if let column = snapshot.columns.first(where: { $0.id == id }) {
            if id=="tasks", let lists=snapshot.taskLists,!lists.isEmpty {
                let allLists = layout.model.visibleTaskLists(lists.map(\.id))
                VStack(spacing:7) {
                    ForEach(allLists,id:\.self) { listID in
                        PageTasksCard(column:column,snapshot:snapshot,layout:layout,edits:edits,draggable:{ provider(id) },detach:{ layout.update { $0.move(id,before:nil) } },listID:listID)
                    }
                }.onDrop(of:[UTType.plainText],isTargeted:nil) { _ in target(id) }
            } else {
                CompactCard(column:column,revision:snapshot.revision,edits:edits,draggable:{ provider(id) },detach:{ layout.update { $0.move(id,before:nil) } },compressed:compressed,folded:layout.model.isPaneCollapsed("column:"+id),toggleFold:{ layout.update { $0.togglePane("column:"+id) } })
                    .onDrop(of:[UTType.plainText],isTargeted:nil) { _ in target(id) }
            }
        }
    }
    @ViewBuilder func groupView(_ group: ColumnGroup, snapshot: Snapshot) -> some View {
        if group.kind == "single", let id = group.columnIDs.first {
            card(id,snapshot:snapshot)
        }
        else {
            VStack(spacing:5) {
                HStack(spacing:4) {
                    Image(systemName:group.kind == "stack" ? "square.3.layers.3d":"rectangle.split.1x2")
                    Text("\(group.kind == "stack" ? "ערימה" : "זו מעל זו") · \(group.columnIDs.count)")
                    Spacer()
                    Image(systemName:"line.3.horizontal")
                }.boardFont(8.5,weight:.medium).foregroundStyle(.secondary)
                    .padding(.horizontal,7).frame(height:15).contentShape(Rectangle())
                    .onDrag { provider("group:"+group.id) }
                    .help("גרירת העמודה המקובצת")
                    .contextMenu {
                        Button(group.kind == "stack" ? "הצגת כולם זה מעל זה":"הפיכה לערימה") {
                            layout.update { value in
                                if let index = value.groups.firstIndex(where: { $0.id == group.id }) { value.groups[index].kind = group.kind == "stack" ? "vertical":"stack" }
                            }
                        }
                        Button("פירוק לעמודות נפרדות") { for id in group.columnIDs { layout.update { $0.move(id,before:nil) } } }
                    }
                if group.kind == "stack", !group.columnIDs.contains("tasks") {
                    ScrollView(.horizontal) {
                        HStack(spacing:4) {
                            ForEach(group.columnIDs,id:\.self) { id in
                                Button {
                                    layout.update { value in if let index = value.groups.firstIndex(where: { $0.id == group.id }) { value.groups[index].activeColumnID = id } }
                                } label: {
                                    Text(snapshot.columns.first(where: { $0.id == id }).map { edits.columnTitle($0,revision:snapshot.revision) } ?? id).boardFont(9,weight:.medium).lineLimit(1)
                                        .padding(.horizontal,6).padding(.vertical,4)
                                        .background(Color.white.opacity(group.activeColumnID == id ? 0.12:0.025),in:Capsule())
                                }.buttonStyle(.plain).onDrag { provider(id) }
                            }
                        }
                    }.scrollIndicators(.hidden).frame(height:23)
                    card(group.activeColumnID ?? group.columnIDs[0],snapshot:snapshot)
                } else {
                    ForEach(group.columnIDs,id:\.self) { id in card(id,snapshot:snapshot,compressed:true) }
                }
            }
        }
    }
    var newsCard: some View {
        let folded=layout.model.isPaneCollapsed("news")
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:6) {
                Image(systemName:"newspaper").foregroundStyle(mint)
                Text("חדשות הבוקר").boardFont(14,weight:.semibold)
                Spacer()
                if let news=store.news { Text(news.date).boardFont(9).foregroundStyle(.secondary) }
                PaneFoldButton(title:"חדשות הבוקר",folded:folded) { layout.update { $0.togglePane("news") } }
            }
            if !folded { ScrollView(.vertical) { VStack(alignment:.leading,spacing:8) {
            if let news=store.news {
                if news.items.isEmpty { Text("אין ידיעה משמעותית חדשה היום.").boardFont(10).foregroundStyle(.secondary) }
                ForEach(Array(news.items.enumerated()),id:\.offset) { _,story in
                    VStack(alignment:.leading,spacing:2) {
                        Link(destination:story.url) {
                            HStack(alignment:.firstTextBaseline,spacing:5) {
                                Text(story.title).boardFont(11,weight:.semibold).fixedSize(horizontal:false,vertical:true)
                                Image(systemName:"arrow.up.right").boardFont(7)
                            }
                        }.foregroundStyle(mint)
                        if !story.detail.isEmpty {
                            Text(story.detail).boardFont(9.5).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            } else { Text("מחכה לעדכון הבוקר הראשון.").boardFont(10).foregroundStyle(.secondary) }
            }.frame(maxWidth:.infinity,alignment:.leading) }.scrollIndicators(.visible).clipped() }
        }.padding(11).frame(maxWidth:.infinity,alignment:.leading)
            .frame(height:folded ? 39:expandedPaneHeight,alignment:.topLeading).clipped()
            .background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12)).occupiedRegion()
    }
    var compactSync: String {
        guard let snapshot = store.snapshot else { return "אין נתונים" }
        if let error = store.error { return error }
        if store.now.timeIntervalSince(snapshot.checkedAt) > 3600 { return "העדכון האחרון לפני יותר משעה" }
        return snapshot.syncMode == "scheduled" ? "עדכון כל 15 דק׳ כשהמק זמין":"עדכון מקומי"
    }
    @ViewBuilder var iconRail: some View {
        VStack(spacing:5) {
            ToolButton(symbol:layout.model.pinned ? "pin.fill":"pin",help:"הצמדה מעל חלונות",active:layout.model.pinned) { delegate?.togglePin() }
            ToolButton(symbol:"rectangle.righthalf.inset.filled",help:"הצמדה לימין",active:false) { delegate?.placeInCorner() }
            ToolButton(symbol:"minus",help:"הסתרת הלוח",active:false) { delegate?.window.orderOut(nil) }
        }.frame(width:30).padding(.top,2).occupiedRegion()
    }
    var body: some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                // One scroll surface covers the news, task cards, and the full right-hand rail.
                HStack(alignment:.top,spacing:7) {
                    VStack(spacing:8) {
                        if let snapshot = store.snapshot {
                            newsCard
                            ForEach(layout.model.groups) { group in
                                InsertionTarget { moveBefore(group.id) }.frame(height:8)
                                groupView(group,snapshot:snapshot).frame(maxWidth:.infinity).occupiedRegion()
                            }
                            InsertionTarget { moveBefore(nil) }.frame(height:8)
                            HStack(spacing:4) {
                                Image(systemName:store.error == nil ? "clock":"exclamationmark.triangle").boardFont(8)
                                Text(compactSync).boardFont(8.5).lineLimit(1)
                                Spacer(minLength:2)
                                Text(dateText(snapshot.updatedAt)).boardFont(8.5).lineLimit(1)
                            }.foregroundStyle(.secondary).padding(.horizontal,7).help(snapshot.syncNote)
                        } else {
                            Text(store.error ?? "ממתינה לעדכון").boardFont(11).frame(maxWidth:.infinity)
                        }
                    }.frame(maxWidth:.infinity,alignment:.topTrailing)
                        .environment(\.layoutDirection,.rightToLeft)
                    iconRail.environment(\.layoutDirection,.rightToLeft)
                }.frame(maxWidth:.infinity,minHeight:max(1,proxy.size.height-16),alignment:.topLeading)
                    .padding(8).environment(\.layoutDirection,.leftToRight)
            }.scrollIndicators(.visible).environment(\.boardScale,1.0)
        }
        .background {
            if reduceTransparency { Color(red:0.10,green:0.11,blue:0.13) }
            else { ZStack { NativeMaterial(); Color(red:0.07,green:0.08,blue:0.10).opacity(0.60) } }
        }
        .clipShape(RoundedRectangle(cornerRadius:16))
        .overlayPreferenceValue(OccupiedRegionsKey.self) { regions in
            GeometryReader { proxy in
                WindowBackgroundDrag(occupied:regions.map { proxy[$0] })
            }
        }
        .environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
        .onReceive(store.$snapshot) { value in if let value { layout.reconcile(value.columns.map(\.id)) } }
        .confirmationDialog("איך לסדר את הנושאים?",isPresented:$showDropChoice,titleVisibility:.visible) {
            Button("הזזה לפני העמודה") { finish("move") }
            Button("ערימה עם מעבר בין נושאים") { finish("stack") }
            Button("שתיים זו מעל זו") { finish("vertical") }
            Button("ביטול",role:.cancel) { dragging = nil; dropTarget = nil }
        }
    }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var item: NSStatusItem!
    var store: BoardStore!
    var layout: LayoutStore!
    var edits: LocalEditStore!
    var editorWindow:NSPanel?
    let currentBaseWidth = boardBaseWidth
    var previewMode: Bool { CommandLine.arguments.contains(where: { $0.hasPrefix("--render") || $0 == "--ui-tests" }) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read before launch callbacks update the receipt, preserving the user's last geometry.
        var previousFrame: NSRect?
        if !previewMode,
           let data = try? Data(contentsOf:root.appendingPathComponent("interaction-receipt.json")),
           let saved = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
           let frame = saved["frame"] as? [String:Double],
           let x = frame["x"], let y = frame["y"], let w = frame["width"], let h = frame["height"],
           [x,y,w,h].allSatisfy({ $0.isFinite }), w > 0, h > 0 {
            previousFrame = NSRect(x:x,y:y,width:w,height:h)
        }
        store = BoardStore(); layout = LayoutStore(url:root.appendingPathComponent(previewMode ? "qa-layout.json":"layout.json")); if previewMode {
            if CommandLine.arguments.contains("--render-live-preview"), let bytes = try? Data(contentsOf:root.appendingPathComponent("layout.json")), let saved = try? JSONDecoder().decode(BoardLayout.self,from:bytes) { layout.model = saved }
            else { layout.model = BoardLayout() }
        }; layout.reconcile(store.snapshot?.columns.map(\.id) ?? [])
        if CommandLine.arguments.contains("--render-live-preview") {
            for filename in ["local-edit-outbox.json","edit-acknowledgements.json"] {
                if let bytes=try? Data(contentsOf:root.appendingPathComponent(filename)) { try? bytes.write(to:root.appendingPathComponent("qa-"+filename),options:.atomic) }
            }
        }
        edits = LocalEditStore(outboxURL:root.appendingPathComponent(previewMode ? "qa-local-edit-outbox.json":"local-edit-outbox.json"),acknowledgementURL:root.appendingPathComponent(previewMode ? "qa-edit-acknowledgements.json":"edit-acknowledgements.json"))
        if !previewMode && layout.model.normalWindowConfigured != true {
            layout.update { $0.normalWindowConfigured = true; $0.pinned = false }
        }
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:currentBaseWidth,height:boardBaseHeight),styleMask:[.titled,.resizable,.closable,.miniaturizable],backing:.buffered,defer:false)
        window.title = "dot Progress"; window.appearance = NSAppearance(named:.darkAqua)
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(red:0.10,green:0.11,blue:0.13,alpha:1)
        window.contentView = NSHostingView(rootView:CompactBoard(store:store,layout:layout,edits:edits))
        window.isReleasedWhenClosed = false; window.isMovable = true
        window.hasShadow = true; window.collectionBehavior = [.fullScreenPrimary,.fullScreenAllowsTiling]
        window.delegate = self; applyLimits(); applyPin()
        if !previewMode, let previousFrame, let visible = NSScreen.screens.first(where:{ $0.visibleFrame.intersects(previousFrame) })?.visibleFrame {
            let width = min(visible.width,max(window.minSize.width,previousFrame.width))
            let height = min(visible.height,max(window.minSize.height,previousFrame.height))
            let x=min(max(previousFrame.minX,visible.minX),visible.maxX-width)
            let y=min(max(previousFrame.minY,visible.minY),visible.maxY-height)
            window.setFrame(NSRect(x:x,y:y,width:width,height:height),display:false)
        } else { placeInCorner() }
        item = NSStatusBar.system.statusItem(withLength:previewMode ? 0:NSStatusItem.variableLength)
        item.button?.title = "dot"; item.button?.toolTip = "dot Progress: לחיצה להצגה או הסתרה, קליק ימני להגדרות"; item.button?.target = self; item.button?.action = #selector(statusItemPressed(_:))
        item.button?.sendAction(on:[.leftMouseUp,.rightMouseUp])
        let mainMenu = NSMenu(); let appItem = NSMenuItem(); mainMenu.addItem(appItem); let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title:"Quit dot Progress",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"))
        let editItem=NSMenuItem();let editMenu=NSMenu(title:"Edit");editItem.submenu=editMenu;mainMenu.addItem(editItem)
        for (title,action,key) in [("Undo","undo:","z"),("Cut","cut:","x"),("Copy","copy:","c"),("Paste","paste:","v"),("Select All","selectAll:","a")] {
            editMenu.addItem(NSMenuItem(title:title,action:NSSelectorFromString(action),keyEquivalent:key))
        }
        let windowItem=NSMenuItem(title:"Window",action:nil,keyEquivalent:"")
        let windowMenu=NSMenu(title:"Window"); windowItem.submenu=windowMenu; mainMenu.addItem(windowItem)
        windowMenu.addItem(NSMenuItem(title:"Minimize",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m"))
        let dockRight=NSMenuItem(title:"הצמדה לימין",action:#selector(placeInCorner),keyEquivalent:""); dockRight.target=self; windowMenu.addItem(dockRight)
        NSApp.mainMenu = mainMenu; NSApp.windowsMenu=windowMenu
        showBoard()
        if CommandLine.arguments.contains("--render-preview") || CommandLine.arguments.contains("--render-live-preview") {
            DispatchQueue.main.asyncAfter(deadline:.now()+1.0) { [weak self] in self?.capture("preview-compact.png"); NSApp.terminate(nil) }
        }
        if CommandLine.arguments.contains("--render-suite") { renderSuite() }
        if CommandLine.arguments.contains("--render-group-suite") { renderGroupSuite() }
        if CommandLine.arguments.contains("--ui-tests") { runUITests() }
    }
    func presentEditor(columnID:String,draft:EditDraft) {
        closeEditor()
        let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:372,height:250),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        panel.title=draft.isNew ? "הוספת משימה":"עריכת משימה"
        panel.appearance=NSAppearance(named:.darkAqua);panel.isReleasedWhenClosed=false;panel.hidesOnDeactivate=false
        panel.contentView=NSHostingView(rootView:EditLinePopover(draft:draft,save:{ [weak self] text in
            guard let self else { return false }
            let saved=self.edits.saveDraft(draft,columnID:columnID,text:text)
            if saved { self.closeEditor() };return saved
        },cancel:{ [weak self] in self?.closeEditor() }))
        let screen=window.screen ?? NSScreen.main!
        let visible=screen.visibleFrame
        let x=min(visible.maxX-panel.frame.width-8,max(visible.minX+8,window.frame.midX-panel.frame.width/2))
        let y=min(visible.maxY-panel.frame.height-8,max(visible.minY+8,window.frame.midY-panel.frame.height/2))
        panel.setFrameOrigin(NSPoint(x:x,y:y));editorWindow=panel
        window.addChildWindow(panel,ordered:.above)
        NSApp.activate(ignoringOtherApps:true);panel.makeKeyAndOrderFront(nil)
        recordInteraction("edit-open:"+draft.row.id)
    }
    func closeEditor() {
        if let editorWindow { window.removeChildWindow(editorWindow);editorWindow.close() }
        editorWindow=nil
    }
    func applyLimits() {
        window.aspectRatio = .zero
        window.minSize = NSSize(width:260,height:220)
        window.maxSize = NSSize(width:5000,height:5000)
    }
    func fitScreen(_ visible:NSRect,width requestedWidth:CGFloat,x requestedX:CGFloat,display:Bool=true) {
        let width=min(visible.width,min(window.maxSize.width,max(window.minSize.width,requestedWidth)))
        let x=min(visible.maxX-width,max(visible.minX,requestedX))
        let target=NSRect(x:x,y:visible.minY,width:width,height:visible.height)
        if window.frame != target { window.setFrame(target,display:display) }
    }
    func applyPin() { window.level = layout.model.pinned ? .floating:.normal }
    func updateGeometry() { if window != nil { applyLimits() } }
    @objc func togglePin() { layout.update { $0.pinned.toggle() }; applyPin() }
    @objc func placeInCorner() {
        if previewMode { window.setFrameOrigin(NSPoint(x:-10000,y:-10000)); return }
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        if layout.model.pinned { layout.update { $0.pinned = false }; applyPin() }
        fitScreen(visible,width:window.frame.width,x:visible.maxX-window.frame.width)
    }
    @objc func showBoard() { if window.isMiniaturized { window.deminiaturize(nil) }; window.makeKeyAndOrderFront(nil); if let editorWindow, editorWindow.isVisible { editorWindow.makeKeyAndOrderFront(nil) }; recordInteraction("show") }
    @objc func toggleBoard() { if window.isVisible { window.orderOut(nil) } else { showBoard() }; recordInteraction("toggle") }
    @objc func resetLayout() { layout.reset(store.snapshot?.columns.map(\.id) ?? []); updateGeometry() }
    @objc func cycleSize() {
        let scale = window.frame.width/currentBaseWidth
        setScale(scale < 1.05 ? 1.3 : scale < 1.4 ? 0.88 : 1.0)
    }
    func setScale(_ scale:CGFloat) {
        if previewMode {
            window.setFrame(NSRect(origin:window.frame.origin,size:NSSize(width:currentBaseWidth*scale,height:boardBaseHeight*scale)),display:true)
            placeInCorner()
        } else if let visible=(window.screen ?? NSScreen.main)?.visibleFrame {
            fitScreen(visible,width:currentBaseWidth*scale,x:window.frame.maxX-currentBaseWidth*scale)
        }
    }
    func windowDidChangeScreen(_ notification:Notification) { updateGeometry() }
    @objc func defaultSize() { setScale(1) }
    @objc func smallSize() { setScale(0.88) }
    @objc func largeSize() { setScale(1.55) }
    @objc func statusItemPressed(_ sender:Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp { showSettings() }
        else { toggleBoard() }
    }
    func settingsMenu() -> NSMenu {
        let menu = NSMenu(title:"הגדרות הווידג׳ט")
        func add(_ title:String,_ selector:Selector,_ state:NSControl.StateValue? = nil) {
            let entry = NSMenuItem(title:title,action:selector,keyEquivalent:""); entry.target = self; if let state { entry.state = state }; menu.addItem(entry)
        }
        add(window.isVisible ? "הסתרת הלוח":"הצגת הלוח",#selector(toggleBoard))
        add("הצמדה לימין",#selector(placeInCorner))
        add("תמיד מעל החלונות",#selector(togglePin),layout.model.pinned ? .on:.off)
        menu.addItem(.separator())
        add("גודל קטן",#selector(smallSize));add("גודל רגיל",#selector(defaultSize));add("גודל גדול",#selector(largeSize))
        menu.addItem(.separator());add("איפוס סדר וקיבוץ",#selector(resetLayout))
        menu.addItem(.separator()); menu.addItem(NSMenuItem(title:"סגירת dot Progress",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"))
        return menu
    }
    func showSettings() {
        recordInteraction("right-click-settings")
        item.menu = settingsMenu(); item.button?.performClick(nil); item.menu = nil
    }
    func recordInteraction(_ action:String) {
        guard let window else { return }; let frame = window.frame
        let receipt:[String:Any] = ["action":action,"at":ISO8601DateFormatter().string(from:Date()),"visible":window.isVisible,"frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height],"groupCount":layout?.model.groups.count ?? 0]
        var verified=receipt
        verified["nativeWindow"] = window.styleMask.contains(.miniaturizable) && !(window is NSPanel)
        verified["windowLevel"] = window.level.rawValue
        if let visible=window.screen?.visibleFrame {
            verified["visibleScreen"]=["x":visible.minX,"y":visible.minY,"width":visible.width,"height":visible.height]
        }
        if let data = try? JSONSerialization.data(withJSONObject:verified,options:.sortedKeys) { try? data.write(to:root.appendingPathComponent(previewMode ? "qa-interaction-receipt.json":"interaction-receipt.json"),options:.atomic) }
    }
    func windowDidResize(_ notification:Notification) { recordInteraction("resize") }
    func windowDidMove(_ notification:Notification) { recordInteraction("move") }
    func capture(_ filename:String) {
        guard let view = window.contentView else { return }; view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { return }
        view.cacheDisplay(in:view.bounds,to:rep)
        if let data = rep.representation(using:.png,properties:[:]) { try? data.write(to:root.appendingPathComponent(filename)) }
    }
    func renderSuite() {
        let cases:[(String,CGFloat)] = [("preview-compact-min.png",0.88),("preview-compact.png",1),("preview-compact-max.png",1.55)]
        for (i,test) in cases.enumerated() {
            DispatchQueue.main.asyncAfter(deadline:.now()+Double(i)*1.2+1) { [weak self] in
                self?.setScale(test.1)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { self?.capture(test.0) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { NSApp.terminate(nil) }
    }
    func renderGroupSuite() {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8) { [weak self] in
            guard let self else { return }; self.layout.update { $0.combine("tasks",with:"crm",kind:"stack") }; self.updateGeometry()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { self.capture("preview-stack.png") }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+2.2) { [weak self] in
            guard let self else { return }; self.layout.reset(self.store.snapshot?.columns.map(\.id) ?? []); self.layout.update { $0.combine("tasks",with:"crm",kind:"vertical") }; self.updateGeometry()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { self.capture("preview-vertical.png") }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+3.5) { NSApp.terminate(nil) }
    }
    func runUITests() {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { [weak self] in
            guard let self else { return }
            self.showBoard(); assert(self.window.isVisible); self.toggleBoard(); assert(!self.window.isVisible); self.toggleBoard(); assert(self.window.isVisible)
            assert(self.settingsMenu().items.contains(where: { $0.title == "תמיד מעל החלונות" }))
            let initial = self.layout.model.pinned; self.togglePin(); assert(self.layout.model.pinned != initial); self.togglePin()
            for scale:CGFloat in [0.88,1,1.55] { self.setScale(scale); assert(abs(self.window.frame.width-self.currentBaseWidth*scale)<2); assert(abs(self.window.frame.height-boardBaseHeight*scale)<2) }
            let disk = try! Data(contentsOf:self.layout.url); let restored = try! JSONDecoder().decode(BoardLayout.self,from:disk); assert(restored == self.layout.model)
            print("PASS interface tests: show/hide round-trip, settings content, pin toggle, min/default/max sizing, layout persistence")
            NSApp.terminate(nil)
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool) -> Bool { showBoard(); return true }
}
if CommandLine.arguments.contains("--edit-tests") {
    MainActor.assumeIsolated { do { try runEditTests() } catch { fputs("FAIL \(error)\n",stderr); exit(1) } }
} else if CommandLine.arguments.contains("--layout-tests") {
    do { try runLayoutTests() } catch { fputs("FAIL \(error)\n",stderr); exit(1) }
} else if CommandLine.arguments.contains("--self-test") {
    do { let data = try Data(contentsOf:statusURL); let snapshot = try decodeSnapshot(data); print("PASS schema=\(snapshot.schemaVersion) revision=\(snapshot.revision) columns=\(snapshot.columns.count)") }
    catch { fputs("FAIL \(error)\n",stderr); exit(1) }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared; app.setActivationPolicy(isRendering ? .accessory:.regular); app.appearance = NSAppearance(named:.darkAqua)
        let delegate = AppDelegate(); app.delegate = delegate; app.run()
    }
}
