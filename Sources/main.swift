import AppKit
import CryptoKit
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
    struct Story: Decodable {
        let title: String
        let detail: String
        let url: URL
        let imageURL: URL?
        var displayTitle: String? = nil
        var visibleTitle:String { displayTitle ?? title }
    }
}
struct GeneralNews: Decodable {
    struct Article: Decodable, Identifiable {
        let title:String
        let url:URL
        let source:String
        let publishedAt:String
        let imageURL:URL?
        let summary:String?
        var id:URL { url }
    }
    let schemaVersion:Int
    let israel:[Article]
    let world:[Article]
}
struct MarketQuotes: Decodable {
    struct Quote: Decodable { let value:Double; let asOf:String }
    let schemaVersion:Int
    let usdIls:Quote?
    let btcUsd:Quote?
}
struct NewsArchive: Decodable { let items: [DailyNews.Story] }
struct NewsReplacement: Codable {
    let at: Date
    let title: String
    let url: URL
    let replacement: URL
}
struct NewsRating: Codable {
    let at: Date
    let title: String
    let url: URL
    let positive: Bool
    let detail: String?
}
struct NewsChoices: Codable {
    var editionID = ""
    var visible:[URL] = []
    var feedback:[NewsReplacement] = []
    var ratings:[NewsRating]? = nil

    func rating(for url: URL) -> Bool? {
        ratings?.last(where: { $0.url == url })?.positive
    }

    func columns(for edition: DailyNews?, archive: [DailyNews.Story]) -> (active: [DailyNews.Story], previous: [DailyNews.Story]) {
        newsColumns(current: edition?.items ?? [], archive: archive,
                    preferred: editionID == edition?.messageID ? visible : [])
    }

    mutating func rate(_ url: URL, positive: Bool, edition: DailyNews, archive: [DailyNews.Story],
                       illustrated: (DailyNews.Story) -> Bool) -> Bool {
        let rows = columns(for: edition, archive: archive)
        guard let index = rows.active.firstIndex(where: { $0.url == url }),
              rating(for: url) != false, rating(for: url) != positive else { return false }
        let story = rows.active[index]
        let at = Date()
        var recent = (ratings ?? []).filter { $0.url != url }
        recent.append(NewsRating(at: at, title: story.visibleTitle, url: url, positive: positive, detail: story.detail))
        ratings = Array(recent.suffix(150))
        if !positive {
            let needsSourceImage = index < 3 && illustrated(story)
            let pool = needsSourceImage ? rows.previous.filter(illustrated) : rows.previous
            if let replacement = newsCandidate(pool, feedback: feedback, ratings: recent) {
                editionID = edition.messageID
                visible = rows.active.map(\.url)
                visible[index] = replacement.url
                feedback.append(NewsReplacement(at: at, title: story.title, url: url, replacement: replacement.url))
                feedback = Array(feedback.suffix(150))
            }
        }
        return true
    }
}
func newsColumns(current:[DailyNews.Story], archive:[DailyNews.Story], preferred:[URL]) -> (active:[DailyNews.Story],previous:[DailyNews.Story]) {
    var seen=Set<URL>()
    let edition=Array(current.filter { seen.insert($0.url).inserted }.prefix(5))
    seen.removeAll()
    let pool=(current+archive).filter { seen.insert($0.url).inserted }
    let byURL=Dictionary(uniqueKeysWithValues:pool.map { ($0.url,$0) })
    seen.removeAll()
    // The sent edition defines the slots and order. Only explicit local choices
    // may replace a slot; archive rows and missing artwork never fill or sort it.
    let active=edition.enumerated().compactMap { index,original -> DailyNews.Story? in
        if index<preferred.count,let choice=byURL[preferred[index]],seen.insert(choice.url).inserted { return choice }
        if seen.insert(original.url).inserted { return original }
        guard let fallback=edition.first(where:{ !seen.contains($0.url) }) else { return nil }
        seen.insert(fallback.url);return fallback
    }
    let keys=Set(active.map(\.url))
    return (active,pool.filter{!keys.contains($0.url)})
}
// Recognize near-duplicate headlines in the local archive. The morning digest
// also uses the rating's description to match topics across different wording.
private func similarNewsTitle(_ lhs: String, _ rhs: String) -> Bool {
    if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
    func terms(_ title: String) -> Set<Substring> {
        Set(title.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 })
    }
    let a = terms(lhs), b = terms(rhs)
    let matches = a.intersection(b).count
    return matches >= 3 && matches * 3 >= 2 * min(a.count, b.count)
}
func newsCandidate(_ pool: [DailyNews.Story], feedback: [NewsReplacement], ratings: [NewsRating] = []) -> DailyNews.Story? {
    let skips = Dictionary(grouping: feedback, by: \.url)
    let negatives = ratings.filter { !$0.positive }
    let positives = ratings.filter(\.positive)
    let candidates = pool.enumerated().compactMap { index, story -> (story: DailyNews.Story, liked: Bool, skips: Int, index: Int)? in
        guard !negatives.contains(where: { $0.url == story.url || similarNewsTitle($0.title, story.visibleTitle) }) else { return nil }
        let liked = positives.contains { $0.url != story.url && similarNewsTitle($0.title, story.visibleTitle) }
        return (story, liked, skips[story.url]?.count ?? 0, index)
    }
    return candidates.min { lhs, rhs in
        if lhs.liked != rhs.liked { return lhs.liked }
        if lhs.skips != rhs.skips { return lhs.skips < rhs.skips }
        return lhs.index < rhs.index
    }?.story
}
func cachedNewsThumbnail(_ url:URL) -> URL {
    let hash=SHA256.hash(data:Data(url.absoluteString.utf8)).map { String(format:"%02x",$0) }.joined()
    return root.appendingPathComponent("news-thumbnails",isDirectory:true).appendingPathComponent(hash+".jpg")
}
func hasNewsThumbnail(_ story:DailyNews.Story)->Bool {
    guard let url=story.imageURL,url.scheme=="https",url.host != nil,url.user==nil,url.password==nil else { return false }
    return NSImage(contentsOf: cachedNewsThumbnail(url))?.isValid == true
}
func runNewsTests() {
    let rows=(0..<8).map{ n in DailyNews.Story(title:"News \(n)",detail:"",url:URL(string:"https://example.org/\(n)")!,imageURL:nil) }
    let first=newsColumns(current:Array(rows.prefix(4)),archive:Array(rows.suffix(4)),preferred:[])
    precondition(first.active.map(\.url)==Array(rows.prefix(4)).map(\.url) && first.previous.count==4)
    let chosen=newsCandidate(first.previous,feedback:[])!
    var urls=first.active.map(\.url);urls[1]=chosen.url
    let after=newsColumns(current:Array(rows.prefix(4)),archive:Array(rows.suffix(4)),preferred:urls)
    precondition(after.active[1].url==chosen.url && after.active[0].url==first.active[0].url && after.previous.contains{ $0.url==first.active[1].url })
    precondition(Set(after.active.map(\.url)+after.previous.map(\.url)).count==8)
    let noImages=newsColumns(current:Array(rows.prefix(5)),archive:Array(rows.suffix(3)),preferred:[])
    precondition(noImages.active.map(\.url)==Array(rows.prefix(5)).map(\.url))
    let sparse=rows.enumerated().map { index,row in DailyNews.Story(title:row.title,detail:row.detail,url:row.url,imageURL:index==1 || index==4 ? URL(string:"https://example.org/image.jpg"):nil) }
    precondition(newsColumns(current:Array(sparse.prefix(5)),archive:Array(sparse.suffix(3)),preferred:[]).active.map(\.url)==Array(rows.prefix(5)).map(\.url))
    precondition(newsColumns(current:[],archive:rows,preferred:rows.map(\.url)).active.isEmpty)
    precondition(newsColumns(current:Array(rows.prefix(4)),archive:Array(rows.suffix(4)),preferred:rows.map(\.url)).active.count==4)
    let invalid=newsColumns(current:Array(rows.prefix(5))+[rows[0]],archive:rows,preferred:[URL(string:"https://example.org/missing")!,rows[0].url])
    precondition(invalid.active.count==5 && Set(invalid.active.map(\.url)).count==5)

    let image = URL(string: "https://example.org/image.jpg")!
    let base = DailyNews.Story(title: "Repo Search Agent adds code indexing", detail: "Search a repository by symbol.", url: rows[0].url, imageURL: image)
    let duplicate = DailyNews.Story(title: "Repo Search Agent now supports code indexing", detail: "", url: rows[5].url, imageURL: image)
    let illustrated = DailyNews.Story(title: "Open Video adds smart trimming", detail: "", url: rows[7].url, imageURL: image)
    let edition = DailyNews(date: "2026-12-05", messageID: "first", items: [base] + rows[1..<5])
    let archive = [duplicate, rows[6], illustrated]
    var votes = NewsChoices()
    precondition(votes.rate(base.url, positive: true, edition: edition, archive: archive, illustrated: { $0.imageURL != nil }))
    precondition(votes.columns(for: edition, archive: archive).active.map(\.url) == edition.items.map(\.url))
    precondition(votes.rating(for: base.url) == true && votes.ratings?.first?.detail == base.detail)
    precondition(votes.rate(base.url, positive: false, edition: edition, archive: archive, illustrated: { $0.imageURL != nil }))
    precondition(votes.columns(for: edition, archive: archive).active.map(\.url) == [illustrated.url] + edition.items.dropFirst().map(\.url))
    precondition(votes.rating(for: base.url) == false && votes.ratings?.count == 1)
    precondition(newsCandidate([base, duplicate, rows[6]], feedback: votes.feedback, ratings: votes.ratings!)?.url == rows[6].url)
    let newEdition = DailyNews(date: "2026-12-06", messageID: "second", items: Array(rows[1...5]))
    precondition(votes.columns(for: newEdition, archive: archive).active.map(\.url) == newEdition.items.map(\.url))
    precondition(votes.rate(illustrated.url, positive: false, edition: edition, archive: archive, illustrated: { $0.imageURL != nil }))
    let restored = try! editDecoder().decode(NewsChoices.self, from: editEncoder().encode(votes))
    precondition(restored.rating(for: illustrated.url) == false)
    precondition(restored.columns(for: edition, archive: archive).active.filter { restored.rating(for: $0.url) != false }.map(\.url) == edition.items.dropFirst().map(\.url))
    print("PASS news: edition order, missing artwork, explicit ratings, illustrated replacements, exhausted alternatives, and persisted preferences")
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
let root = home.appendingPathComponent("dot-progress", isDirectory: true)
let statusURL = root.appendingPathComponent("status.json")
let appDisplayName = "Batsad"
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
    weak var undo: BoardUndo?
    @Published var snapshot: Snapshot?
    @Published var news: DailyNews?
    @Published var archive:[DailyNews.Story] = []
    @Published var newsChoices:NewsChoices = NewsChoices()
    @Published private(set) var newsFeedbackFailed = false
    @Published var market:MarketQuotes?
    @Published var generalNews:GeneralNews?
    @Published private(set) var notionAssets: NotionAssets?
    let assetEdits = NotionAssetEditStore(directory: root, preview: isRendering)
    private var lastAssetBytes: Data?
    private var lastGeneralBytes:Data?
    private var lastMarketBytes:Data?
    private var lastArchiveBytes:Data?
    private let newsChoiceURL=root.appendingPathComponent(isRendering ? "qa-news-feedback.json":"news-feedback.json")
    var newsRows:(active:[DailyNews.Story],previous:[DailyNews.Story]) {
        newsChoices.columns(for: news, archive: archive)
    }
    func rateNews(_ story:DailyNews.Story,positive:Bool) {
        guard let news else { return }
        let previous = newsChoices
        var next = previous
        guard next.rate(story.url, positive: positive, edition: news, archive: archive, illustrated: hasNewsThumbnail) else { return }
        guard saveNewsChoices(next) else { return }
        undo?.register(positive ? "לייק לידיעה" : "החלפת ידיעה") { [weak self] in
            self?.saveNewsChoices(previous) ?? false
        }
    }
    private func saveNewsChoices(_ next: NewsChoices) -> Bool {
        do {
            try editEncoder().encode(next).write(to: newsChoiceURL, options: .atomic)
            newsChoices = next
            newsFeedbackFailed = false
            return true
        } catch {
            newsFeedbackFailed = true
            return false
        }
    }
    private var lastNewsBytes: Data?
    @Published var error: String?
    @Published var now = Date()
    private var lastData: Data?
    private var timer: Timer?
    init() {
        if let data=try? Data(contentsOf:newsChoiceURL),let saved=try? editDecoder().decode(NewsChoices.self,from:data) { newsChoices=saved }
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.now = Date(); self?.reload() }
        }
    }
    func reload() {
        assetEdits.reload()
        if let bytes = try? Data(contentsOf: root.appendingPathComponent("notion-assets.json")),
           bytes != lastAssetBytes, let next = try? NotionAssets.decode(bytes),
           let date = next.observedDate, date >= (notionAssets?.observedDate ?? .distantPast) {
            notionAssets = next
            lastAssetBytes = bytes
            if !isRendering {
                let receipt: [String: Any] = ["observedAt": next.observedAt, "count": next.items.count,
                                              "sourceURL": next.sourceURL.absoluteString]
                if let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) {
                    try? data.write(to: root.appendingPathComponent("notion-assets-display-receipt.json"), options: .atomic)
                }
            }
        }
        if let bytes=try? Data(contentsOf:root.appendingPathComponent("general-news.json")),bytes != lastGeneralBytes,
           let next=try? JSONDecoder().decode(GeneralNews.self,from:bytes),next.schemaVersion==1,
           next.israel.count<=5,next.world.count<=5,
           (next.israel+next.world).allSatisfy({ $0.url.scheme=="https" && $0.url.host != nil && $0.url.user==nil && $0.url.password==nil }) {
            let allowed=next.israel.filter {
                ($0.source=="C14" && ["www.c14.co.il","c14.co.il"].contains($0.url.host ?? "")) ||
                ($0.source.hasPrefix("כלכליסט · ") && ["www.calcalist.co.il","calcalist.co.il"].contains($0.url.host ?? ""))
            }
            generalNews=GeneralNews(schemaVersion:1,israel:allowed,world:next.world);lastGeneralBytes=bytes
        }
        if let bytes=try? Data(contentsOf:root.appendingPathComponent("market-quotes.json")),bytes != lastMarketBytes,
           let next=try? JSONDecoder().decode(MarketQuotes.self,from:bytes),next.schemaVersion==1 {
            market=next;lastMarketBytes=bytes
        }
        if let data=try? Data(contentsOf:root.appendingPathComponent("news-archive.json")),data != lastArchiveBytes,
           let value=try? JSONDecoder().decode(NewsArchive.self,from:data),value.items.count<=28 {
            archive=value.items.filter{ $0.url.scheme=="https" && $0.url.host != nil && $0.url.user==nil && $0.url.password==nil }
            lastArchiveBytes=data
        }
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

struct SectionFoldButton: View {
    let title: String
    let folded: Bool
    var hint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).boardFont(10, weight: .semibold).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Image(systemName: folded ? "chevron.left" : "chevron.down")
                    .boardFont(9, weight: .semibold).foregroundStyle(mint)
                    .flipsForRightToLeftLayoutDirection(false).accessibilityHidden(true)
            }.frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).boardControlFocus()
        .accessibilityLabel(title).accessibilityValue(folded ? "מקופל" : "פתוח")
        .accessibilityAddTraits(.isHeader)
        .help(hint ?? (folded ? "פתיחת הקטגוריה" : "קיפול הקטגוריה"))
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
    func titleContext()->EditDraft {
        let base=titleEdit.map { edits.isConflict($0.id) } == true ? column.title:nil
        return EditDraft(row:TaskLine(id:"title",section:"current",text:displayTitle,url:nil),isNew:false,revision:revision,baseText:base,target:"columnTitle")
    }
    var rows:[DisplayLine] { edits.rows(column,revision:revision) }
    var currentRows:[DisplayLine] { rows.filter { $0.row.section == "current" } }
    var nextRows:[DisplayLine] { rows.filter { $0.row.section == "next" } }
    func rowContext(_ row:TaskLine)->EditDraft {
        let conflicting=rows.first(where:{ $0.id==row.id })?.conflict == true
        let base=conflicting ? (column.items?.first(where:{ $0.id==row.id })?.text ?? row.text):nil
        return EditDraft(row:row,isNew:false,revision:revision,baseText:base)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:5) {
                Image(systemName:column.symbol).boardFont(11,weight:.medium).foregroundStyle(mint)
                InlineEditableText(text:displayTitle,size:12,weight:.semibold,lineLimit:1,pending:titleEdit != nil,conflict:titleEdit.map { edits.isConflict($0.id) } ?? false,doubleClick:{ details=true },columnID:column.id,context:titleContext())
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
                    if let line=currentRows.first { InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,columnID:column.id,context:rowContext(line.row)) } else { Text(rtl(column.summary)).boardFont(10.5).lineLimit(2) }
                    HStack(alignment:.top,spacing:4) {
                        Image(systemName:"arrow.left").boardFont(7).foregroundStyle(mint).frame(height:12)
                        if let line=nextRows.first { InlineEditableText(text:line.row.text,size:10,pending:line.pending,conflict:line.conflict,columnID:column.id,context:rowContext(line.row)) } else { Text("אין צעד נוסף").boardFont(10) }
                    }
                    Spacer(minLength:0)
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            } else {
                    VStack(alignment:.leading,spacing:10) {
                        EditableRows(title:["crm","whatsapp"].contains(column.id) ? "האחרון שבוצע":"איפה עומדים",lines:currentRows,next:false,columnID:column.id,context:rowContext)
                        if column.id != "tasks" { EditableRows(title:"מה נשאר",lines:nextRows,next:true,columnID:column.id,context:rowContext) }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.bottom,1)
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
        .frame(minHeight:39,alignment:.topLeading)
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
                    EditableRows(title:["crm","whatsapp"].contains(column.id) ? "האחרון שבוצע":"איפה עומדים",lines:currentRows,next:false,columnID:column.id,context:rowContext)
                    if column.id != "tasks" { EditableRows(title:"מה נשאר",lines:nextRows,next:true,columnID:column.id,context:rowContext) }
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
/// Local cursor detection also works when native text fields and overlay layers
/// own the mouse tracking areas. It never intercepts clicks or logs the cursor.
@MainActor final class LocalHoverProbe:NSView {
    private static let probes=NSHashTable<LocalHoverProbe>.weakObjects()
    private static var timer:Timer?
    private static var monitor:Any?
    private static var physicalPoint:NSPoint?
    private static var pointer:NSPoint?
    private var inside:Bool?
    var changed:(Bool)->Void = { _ in }
    override func hitTest(_ point:NSPoint)->NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window==nil { Self.probes.remove(self);update(false);return }
        Self.probes.add(self)
        if Self.timer==nil {
            let ticker=Timer(timeInterval:0.08,repeats:true) { _ in
                MainActor.assumeIsolated { LocalHoverProbe.checkAll() }
            }
            Self.timer=ticker;RunLoop.main.add(ticker,forMode:.common)
            Self.monitor=NSEvent.addLocalMonitorForEvents(matching:[.mouseMoved,.mouseEntered,.mouseExited,.leftMouseDown,.leftMouseUp,.leftMouseDragged,.rightMouseDown,.scrollWheel]) { event in
                if let window=event.window,window.title==appDisplayName {
                    MainActor.assumeIsolated {
                        LocalHoverProbe.pointer=window.convertPoint(toScreen:event.locationInWindow)
                        LocalHoverProbe.physicalPoint=NSEvent.mouseLocation
                    }
                }
                return event
            }
        }
    }
    private func update(_ value:Bool) {
        if value != inside { inside=value;changed(value) }
    }
    private static func checkAll() {
        let views=probes.allObjects
        guard !views.isEmpty else {
            timer?.invalidate();timer=nil
            if let monitor { NSEvent.removeMonitor(monitor);Self.monitor=nil }
            pointer=nil;physicalPoint=nil;return
        }
        let physical=NSEvent.mouseLocation
        if physicalPoint != physical { physicalPoint=physical;pointer=physical }
        guard let point=pointer else { return }
        for view in views {
            guard let window=view.window,window.isVisible,window.frame.contains(point),!view.isHiddenOrHasHiddenAncestor else {
                view.update(false);continue
            }
            let insideWindow=window.convertPoint(fromScreen:point)
            let local=view.convert(insideWindow,from:nil)
            view.update(view.bounds.contains(local) && view.visibleRect.contains(local))
        }
    }
}
struct HoverProbe:NSViewRepresentable {
    let changed:(Bool)->Void
    func makeNSView(context:Context)->LocalHoverProbe { let view=LocalHoverProbe();view.changed=changed;return view }
    func updateNSView(_ view:LocalHoverProbe,context:Context) { view.changed=changed }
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

private struct NewsDisclosure<Actions: View>: View {
    let title: String
    let caption: String
    let source: String
    let detail: String
    let url: URL
    let image: NSImage?
    let expanded: Bool
    let toggle: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: expanded ? 8 : 0) {
            HStack(alignment: .top, spacing: 6) {
                Button(action: toggle) {
                    HStack(alignment: .top, spacing: 8) {
                        if !expanded, let image {
                            Image(nsImage: image).resizable().scaledToFill()
                                .frame(width: 68, height: 40).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 5)).accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rtl(title))
                                .boardFont(expanded ? 15 : 10.5, weight: .semibold)
                                .foregroundStyle(expanded ? Color.primary : mint)
                                .lineLimit(expanded ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                            if !expanded && !caption.isEmpty {
                                Text(rtl(caption)).boardFont(9.5).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .boardFont(9, weight: .semibold).foregroundStyle(.secondary).accessibilityHidden(true)
                    }.frame(minHeight: 28, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).boardControlFocus()
                    .accessibilityLabel(title).accessibilityValue(expanded ? "מורחבת" : "מכווצת")
                    .help(expanded ? "כיווץ הידיעה" : "הרחבת הידיעה")
                if !expanded { actions() }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !source.isEmpty { Text(rtl(source)).boardFont(10).foregroundStyle(.secondary) }
                    if let image {
                        Color.clear.frame(height: 118)
                            .overlay { Image(nsImage: image).resizable().scaledToFill() }
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityLabel("תמונת מקור")
                    }
                    if detail.isEmpty {
                        Text("תקציר המקור אינו זמין").boardFont(11).foregroundStyle(.secondary)
                    } else {
                        let hebrew = detail.range(of: #"[\u0590-\u05FF]"#, options: .regularExpression) != nil
                        Text(hebrew ? rtl(detail) : detail).font(.body).lineSpacing(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            .environment(\.layoutDirection, hebrew ? .rightToLeft : .leftToRight)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
                HStack {
                    if let sourceURL = safeURL(url.absoluteString) {
                        Link(destination: sourceURL) {
                            Label("לכתבה במקור", systemImage: "arrow.up.right.square")
                                .boardFont(11, weight: .medium).foregroundStyle(mint)
                                .padding(.horizontal, 9).frame(minHeight: 28).contentShape(Rectangle())
                                .background(mint.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain).boardControlFocus().help("פתיחת הכתבה בדפדפן")
                    }
                    Spacer(minLength: 0)
                    actions()
                }
            }
        }
        .padding(expanded ? 10 : 0).frame(maxWidth: .infinity, alignment: .leading)
        .background(expanded ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .multilineTextAlignment(.leading).environment(\.layoutDirection, .rightToLeft)
        .onKeyPress(.escape) {
            guard expanded else { return .ignored }
            toggle()
            return .handled
        }
    }
}

struct CompactBoard: View {
    @EnvironmentObject private var drafts: DraftStore
    @EnvironmentObject private var undo: BoardUndo
    let countdown:CountdownStore
    @ObservedObject var store: BoardStore
    @ObservedObject var layout: LayoutStore
    @ObservedObject var edits: LocalEditStore
    @State private var dragging: String?
    @State private var draggingList: String?
    @State private var listDrop: DirectDrop?
    @State private var measuredLists:[String:CGRect]=[:]
    @State private var taskDropTarget: String?
    @State private var taskMoveFailure: String?
    @State private var dropTarget: String?
    @State private var showDropChoice = false
    @State private var taskQuery=""
    @FocusState private var keyboardFocus: TaskFocusID?
    @State private var lastTaskFocus: TaskFocusID?
    @State private var taskFocusOrder: [TaskFocusID] = []
    @State private var taskAddRequest: TaskAddRequest?
    @State private var openNewsDetail:URL?
    @State private var generalNewsSelected=false
    @State private var searchHovered=false
    @State private var collapseHovered=false
    var density: BoardDensity { layout.model.density ?? .compact }
    var searchFooter:some View {
        HStack(spacing:6) {
            searchField
            if searchHovered {
                ToolButton(symbol:"gearshape",help:"הגדרות הווידג׳ט",active:false) { delegate?.showFooterSettings() }
            } else { Color.clear.frame(width:23,height:25).allowsHitTesting(false).accessibilityHidden(true) }
        }.padding(.horizontal,8).padding(.top,4).padding(.bottom,8)
            .contentShape(Rectangle()).background { HoverProbe { searchHovered=$0 } }.occupiedRegion()
    }
    var taskSearch:String { taskQuery.trimmingCharacters(in:.whitespacesAndNewlines) }
    var searchField:some View {
        HStack(spacing:6) {
            Image(systemName:"magnifyingglass").boardFont(10).foregroundStyle(.secondary)
            TextField("",text:$taskQuery).textFieldStyle(.plain).font(.system(size:11))
                .multilineTextAlignment(.trailing).environment(\.layoutDirection,.leftToRight).help("חיפוש בכל המשימות").accessibilityLabel("חיפוש בכל המשימות")
                .focused($keyboardFocus, equals: .search)
                .onSubmit { focusFirstTask() }
            if !taskQuery.isEmpty {
                Button { taskQuery="" } label: { Image(systemName:"xmark.circle.fill").boardFont(10) }
                    .buttonStyle(.plain).help("ניקוי החיפוש").accessibilityLabel("ניקוי החיפוש")
            }
        }.padding(8).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
            .overlay { if keyboardFocus == .search { RoundedRectangle(cornerRadius:8).strokeBorder(mint,lineWidth:1.5).allowsHitTesting(false) } }
            .occupiedRegion()
    }
    func focusFirstTask() {
        keyboardFocus = taskFocusOrder.first(where: {
            if case .row = $0 { return true }
            return false
        }) ?? taskFocusOrder.first
    }
    func moveKeyboardFocus(from id: TaskFocusID, by step: Int) {
        guard let index = taskFocusOrder.firstIndex(of: id) else { return }
        let next = index + step
        if taskFocusOrder.indices.contains(next) { keyboardFocus = taskFocusOrder[next] }
        else if step > 0 { keyboardFocus = .search }
    }
    func addTaskFromKeyboard() {
        guard let lists = store.snapshot?.taskLists, !lists.isEmpty else { return }
        let available = layout.model.visibleTaskLists(lists.map(\.id))
        let preferred = keyboardFocus?.listID ?? lastTaskFocus?.listID
        guard let target = preferred.flatMap({ available.contains($0) ? $0 : nil }) ?? available.first else { return }
        taskQuery = ""
        taskAddRequest = TaskAddRequest(listID:target)
    }
    func requestSibling(listID:String,afterID:String) {
        taskQuery = ""
        taskAddRequest = TaskAddRequest(listID:listID,afterID:afterID)
    }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }
    func provider(_ value: String) -> NSItemProvider { dragging = value; delegate?.recordInteraction("drag-start:"+value); return NSItemProvider(object:value as NSString) }
    func moveBefore(_ groupID: String?) -> Bool {
        guard let value = dragging else { return false }
        if value.hasPrefix("group:") { layout.update(undoName:"סידור הלוח") { $0.moveGroup(String(value.dropFirst(6)),before:groupID) } }
        else { layout.update(undoName:"סידור הלוח") { $0.move(value,before:groupID) } }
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
            layout.update(undoName:"סידור הלוח") { $0.move(source,before:targetGroup) }
        } else { layout.update(undoName:"סידור הלוח") { $0.combine(source,with:target,kind:operation) } }
        dragging = nil; dropTarget = nil
    }
    func moveTaskList(_ source:String,value:DragGesture.Value,finished:Bool,available:[String]) {
        guard taskSearch.isEmpty else { return }
        let hit=directDrop(at:value.location,source:source,frames:measuredLists,allowed:Set(available))
        if !finished { draggingList=source;listDrop=hit;return }
        defer { draggingList=nil;listDrop=nil }
        guard let hit else { return }
        layout.update(undoName:"סידור רשימות") { _=$0.placeRelative(source,target:hit.id,after:hit.after,available:available,scope:"task-lists") }
    }
    func transferTask(_ task:PageTask,from list:PageTaskList,value:DragGesture.Value,finished:Bool) -> Bool {
        let destination=taskDropList(at:value.location,source:list.id,frames:measuredLists)
        let movable=task.checkable != false && !task.conflict && store.snapshot?.taskPage != nil
        if !finished {
            taskDropTarget=movable ? destination:nil
            return destination != nil
        }
        taskDropTarget=nil
        guard let destination else { return false }
        guard movable,let snapshot=store.snapshot else { return true }
        let ids=Set(PageTaskTree(list.items).branch(task.id,in:list.items).map(\.id))
        if drafts.hasTaskDraft(in:list.id,affecting:ids) {
            taskMoveFailure="יש לסיים את העריכה או לשמור את הטיוטה לפני העברת הענף."
            return true
        }
        guard edits.moveTask(task.id,from:list.id,to:destination,snapshot:snapshot,currentSnapshot:{ [weak store] in store?.snapshot }) else {
            taskMoveFailure=edits.error ?? "הרשימה או המשימה השתנתה. אפשר לנסות שוב אחרי שהנתונים יתעדכנו."
            return true
        }
        let rows=edits.lists(snapshot.taskLists ?? [],revision:snapshot.revision)
            .first(where:{$0.id==destination})?.items ?? []
        let roots=rows.filter { $0.parentID==nil && !$0.missingSource }.map(\.id)
        layout.update { model in
            if model.isPaneCollapsed("list:"+destination) { model.togglePane("list:"+destination) }
            let scope=TaskPresentationDrag.scope(listID:destination,parentID:nil)
            if model.presentationOrder?[scope] != nil,
               let first=model.ordered(roots,scope:scope).first(where:{$0 != task.id}) {
                _=model.reorder(task.id,before:first,available:roots,scope:scope)
            }
        }
        return true
    }
    @ViewBuilder func card(_ id: String, snapshot: Snapshot, compressed: Bool = false) -> some View {
        if let column = snapshot.columns.first(where: { $0.id == id }) {
            if id=="tasks", let lists=snapshot.taskLists,!lists.isEmpty {
                let allLists = layout.model.visibleTaskLists(lists.map(\.id))
                VStack(spacing:density.spacing(7,12)) {
                    ForEach(allLists,id:\.self) { listID in
                        PageTasksCard(column:column,snapshot:snapshot,layout:layout,edits:edits,listDrag:{ value,finished in
                            moveTaskList(listID,value:value,finished:finished,available:lists.map(\.id))
                        },moveAcrossLists:{ task,list,value,finished in
                            transferTask(task,from:list,value:value,finished:finished)
                        },currentSnapshot:{ [weak store] in store?.snapshot },
                        detach:{ layout.update { $0.move(id,before:nil) } },listID:listID,search:taskSearch,addRequest:taskAddRequest,addSibling:requestSibling)
                        .background {
                            GeometryReader { g in
                                Color.clear.preference(key:DirectDragFrames.self,value:[listID:g.frame(in:.named("widget-task-lists"))])
                            }
                        }
                        .overlay(alignment:listDrop?.after==true ? .bottom:.top) {
                            if listDrop?.id==listID && draggingList != listID {
                                Rectangle().fill(mint).frame(height:1.5).allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            if taskDropTarget==listID {
                                RoundedRectangle(cornerRadius:12).strokeBorder(mint,lineWidth:1.5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                    }
                }.coordinateSpace(name:"widget-task-lists")
                 .onPreferenceChange(DirectDragFrames.self) { measuredLists=$0 }
                 .onDrop(of:[UTType.plainText],isTargeted:nil) { _ in target(id) }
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
            let tabs=group.kind == "stack" && !group.columnIDs.contains("tasks")
            VStack(spacing:5) {
                HStack(spacing:5) {
                    if tabs {
                        ScrollView(.horizontal) {
                            HStack(spacing:4) {
                                ForEach(group.columnIDs,id:\.self) { id in
                                    Button {
                                        layout.update { value in if let index = value.groups.firstIndex(where:{ $0.id == group.id }) { value.groups[index].activeColumnID = id } }
                                    } label: {
                                        Text(snapshot.columns.first(where:{ $0.id == id }).map { edits.columnTitle($0,revision:snapshot.revision) } ?? id)
                                            .boardFont(9,weight:.medium).lineLimit(1)
                                            .padding(.horizontal,6).padding(.vertical,4)
                                            .background(Color.white.opacity(group.activeColumnID == id ? 0.12:0.025),in:Capsule())
                                    }.buttonStyle(.plain).onDrag { provider(id) }
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }.scrollIndicators(.hidden).frame(height:23)
                    } else { Spacer(minLength:0) }
                    Image(systemName:"line.3.horizontal").boardFont(9,weight:.medium).foregroundStyle(.secondary)
                        .frame(width:24,height:23).contentShape(Rectangle())
                        .onDrag { provider("group:"+group.id) }
                        .help("גרירת הקבוצה").accessibilityLabel("גרירת הקבוצה")
                        .contextMenu {
                            Button(tabs ? "הצגת כולם זה מעל זה":"מעבר בין נושאים") {
                                layout.update { value in
                                    if let index=value.groups.firstIndex(where:{ $0.id == group.id }) { value.groups[index].kind = tabs ? "vertical":"stack" }
                                }
                            }
                            Button("פירוק לחלוניות נפרדות") { for id in group.columnIDs { layout.update { $0.move(id,before:nil) } } }
                        }
                }
                if tabs { card(group.activeColumnID ?? group.columnIDs[0],snapshot:snapshot) }
                else { ForEach(group.columnIDs,id:\.self) { id in card(id,snapshot:snapshot,compressed:true) } }
            }
        }
    }
    func sourceThumbnail(_ url:URL) -> NSImage? {
        guard url.scheme=="https",url.host != nil,url.user==nil,url.password==nil else { return nil }
        return NSImage(contentsOf:cachedNewsThumbnail(url))
    }
    func newsRatingButton(_ story: DailyNews.Story, positive: Bool) -> some View {
        let liked = positive && store.newsChoices.rating(for: story.url) == true
        let symbol = positive ? (liked ? "hand.thumbsup.fill" : "hand.thumbsup") : "hand.thumbsdown"
        let label = positive ? "אהבתי" : "לא אהבתי"
        return Button { store.rateNews(story, positive: positive) } label: {
            Image(systemName: symbol).boardFont(10, weight: .medium)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(liked ? mint : Color.secondary)
            .boardControlFocus()
            .help(positive ? "אהבתי · הצגת עוד כתבות כאלה" : "לא אהבתי · החלפת הידיעה")
            .accessibilityLabel(label + " — " + story.visibleTitle)
            .accessibilityAddTraits(liked ? .isSelected : [])
    }
    @ViewBuilder func newsLine(_ story:DailyNews.Story, prominent:Bool) -> some View {
        let expanded = openNewsDetail == story.url
        NewsDisclosure(title:story.visibleTitle,caption:story.detail,source:story.url.host() ?? "",detail:story.detail,url:story.url,
                       image:prominent ? story.imageURL.flatMap(sourceThumbnail):nil,expanded:expanded,
                       toggle:{ openNewsDetail=expanded ? nil:story.url }) {
            if expanded {
                HStack(spacing: 2) {
                    newsRatingButton(story, positive: true)
                    newsRatingButton(story, positive: false)
                }
            } else {
                VStack(spacing: 0) {
                    newsRatingButton(story, positive: true)
                    newsRatingButton(story, positive: false)
                }
            }
        }.id(story.url).contextMenu {
            Button("אהבתי") { store.rateNews(story, positive: true) }
            Button("לא אהבתי · החלפת הידיעה") { store.rateNews(story, positive: false) }
            if let source = safeURL(story.url.absoluteString) { Link("לכתבה במקור",destination:source) }
        }
    }
    func marketLabel(_ symbol:String,quote:MarketQuotes.Quote?,currency:String,digits:Int,source:String) -> some View {
        let formatter=NumberFormatter()
        formatter.locale=Locale(identifier:"en_US")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits=digits; formatter.maximumFractionDigits=digits
        let amount=quote.flatMap { formatter.string(from:NSNumber(value:$0.value)) }.map{currency+$0} ?? "—"
        let timestamp=quote.flatMap { q -> Date? in
            let f=ISO8601DateFormatter()
            f.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            return f.date(from:q.asOf) ?? ISO8601DateFormatter().date(from:q.asOf)
        }
        let visible=(timestamp.map{ Date().timeIntervalSince($0)>((currency=="$") ? 3600:432000) } ?? false) ? amount+"*" : amount
        return HStack(spacing:4) {
            Image(systemName:symbol).boardFont(10,weight:.medium).foregroundStyle(.secondary)
            Text("\u{2066}"+visible+"\u{2069}").boardFont(10,weight:.semibold).monospacedDigit().foregroundStyle(mint)
        }.lineLimit(1).minimumScaleFactor(0.72).help(source+(timestamp.map{" · "+dateText($0)} ?? " · אין נתון מאומת"))
         .accessibilityElement(children:.combine)
    }
    var marketStrip:some View {
        HStack(spacing:8) {
            marketLabel("dollarsign.circle",quote:store.market?.usdIls,currency:"₪",digits:2,source:"בנק ישראל · תאריך השער היציג")
            Spacer(minLength:0)
            marketLabel("bitcoinsign.circle",quote:store.market?.btcUsd,currency:"$",digits:0,source:"קוינבייס · מחיר ספוט אחרון שנקלט")
        }.padding(.horizontal,9).padding(.vertical,5).frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder func generalNewsGroup(_ title:String,id:String,articles:[GeneralNews.Article],illustrated:Bool=false) -> some View {
        let folded=layout.model.isPaneCollapsed(id)
        SectionFoldButton(title:title,folded:folded) { layout.update { $0.togglePane(id) } }
        if !folded {
            if articles.isEmpty {
                Text("ממתינה לכותרות מהמקור").boardFont(9.5).foregroundStyle(.secondary)
            }
            ForEach(articles) { article in
                let expanded = openNewsDetail == article.url
                let date = expanded ? ISO8601DateFormatter().date(from:article.publishedAt):nil
                let source = article.source + (date.map { " · " + dateText($0) } ?? "")
                NewsDisclosure(title:article.title,caption:article.source,source:source,detail:article.summary ?? "",url:article.url,
                               image:illustrated ? article.imageURL.flatMap(sourceThumbnail):nil,expanded:expanded,
                               toggle:{ openNewsDetail=expanded ? nil:article.url }) { EmptyView() }
                    .id(article.url)
            }
        }
    }
    func newsTab(symbol:String,label:String,general:Bool) -> some View {
        Button {
            if generalNewsSelected != general { openNewsDetail=nil }
            generalNewsSelected=general
            if layout.model.isPaneCollapsed("news") { layout.update { $0.togglePane("news") } }
        } label: {
            Image(systemName:symbol).boardFont(13,weight:.medium)
                .foregroundStyle(generalNewsSelected==general ? mint:Color.secondary)
                .frame(width:34,height:27).contentShape(Rectangle())
                .background(Color.white.opacity(generalNewsSelected==general ? 0.12:0.035),in:RoundedRectangle(cornerRadius:8))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
            .accessibilityAddTraits(generalNewsSelected==general ? .isSelected:[])
            .boardControlFocus()
    }
    var newsCard: some View {
        let folded=layout.model.isPaneCollapsed("news")
        let rows=store.newsRows
        return VStack(alignment:.leading,spacing:density.spacing(8,12)) {
            HStack(spacing:6) {
                newsTab(symbol:"cpu",label:"חדשות AI",general:false)
                newsTab(symbol:"globe",label:"חדשות ישראל והעולם",general:true)
                SectionFoldButton(title:"חדשות",folded:folded) { layout.update { $0.togglePane("news") } }
            }
            if !folded && generalNewsSelected {
                generalNewsGroup("ישראל · טק ופיננסים",id:"news:israel",articles:store.generalNews?.israel ?? [],illustrated:true)
                Divider().opacity(0.55)
                generalNewsGroup("מהעולם",id:"news:world",articles:store.generalNews?.world ?? [])
            } else if !folded {
                    VStack(alignment:.leading,spacing:density.spacing(8,13)) {
                        if rows.active.isEmpty {
                            Text(store.news==nil ? "מחכה לעדכון הראשון.":"אין ידיעה משמעותית חדשה היום.").boardFont(10).foregroundStyle(.secondary)
                        }
                        ForEach(Array(rows.active.enumerated()),id:\.element.url) { index,story in
                            if store.newsChoices.rating(for: story.url) != false {
                                if index==3 { Divider().opacity(0.55) }
                                newsLine(story,prominent:index<3)
                            }
                        }
                        if rows.active.contains(where: { store.newsChoices.rating(for: $0.url) == false }) {
                            Text("אין כרגע חלופה מתאימה").boardFont(9.5).foregroundStyle(.secondary)
                        }
                        if store.newsFeedbackFailed {
                            Text("הדירוג לא נשמר. אפשר לנסות שוב.").boardFont(9.5).foregroundStyle(.orange)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(density.spacing(11,14)).frame(maxWidth:.infinity,alignment:.leading)
            .frame(minHeight:39,alignment:.topLeading)
            .background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12)).occupiedRegion()
    }
    var body: some View {
        VStack(spacing:0) {
            CountdownBar(timer:countdown).padding(.horizontal,8).padding(.top,6)
            if let failure = undo.failure {
                Text(failure).boardFont(9.5).foregroundStyle(.orange).padding(6)
            }
            if !drafts.available.isEmpty || drafts.writeFailed {
                VStack(alignment: .leading, spacing: 4) {
                    if let first = drafts.available.first {
                        if drafts.available.count == 1 {
                            Button { delegate?.openSavedDraft(first) } label: {
                                Label("המשך טיוטה", systemImage: "doc.text")
                            }.buttonStyle(.plain).foregroundStyle(mint).frame(minHeight: 24)
                        } else {
                            Menu("טיוטות לשחזור (\(drafts.available.count))") {
                                ForEach(drafts.available) { draft in
                                    Button(String(draft.text.prefix(90))) { delegate?.openSavedDraft(draft) }
                                }
                            }
                        }
                    }
                    if drafts.writeFailed {
                        Text("שמירת טיוטות במק אינה זמינה כרגע").boardFont(9.5).foregroundStyle(.orange)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                 .padding(.horizontal, 10).padding(.top, 4).occupiedRegion()
            }
            ScrollViewReader { scroll in
            ScrollView(.vertical) {
                VStack(spacing:density.spacing(8,12)) {
                    if let snapshot = store.snapshot {
                        if taskSearch.isEmpty {
                            marketStrip
                            newsCard
                            PinnedTasksCard(snapshot:snapshot,layout:layout,edits:edits,addSibling:requestSibling)
                        }
                        if taskSearch.isEmpty, let assets = store.notionAssets {
                            NotionAssetsCard(snapshot: assets, edits: store.assetEdits, layout: layout)
                        }
                        if snapshot.columns.contains(where: { $0.id=="tasks" }) {
                            card("tasks",snapshot:snapshot).frame(maxWidth:.infinity).occupiedRegion()
                        }
                    } else {
                        Text(store.error ?? "ממתינה לעדכון").boardFont(11).frame(maxWidth:.infinity)
                    }
                }.frame(maxWidth:.infinity,alignment:.topLeading).padding(8)
            }.scrollIndicators(.visible)
            .onChange(of: keyboardFocus) { _, next in
                guard let next else { return }
                lastTaskFocus = next
                if next != .search { scroll.scrollTo(next) }
            }
            .onChange(of:taskAddRequest) { _,request in
                guard let request,request.afterID != nil else { return }
                DispatchQueue.main.async { scroll.scrollTo(request.id.uuidString) }
            }
            .onChange(of:openNewsDetail) { _,url in
                guard let url else { return }
                DispatchQueue.main.async { scroll.scrollTo(url) }
            }
            }
            searchFooter
        }.environment(\.boardScale,1.0)
        .environment(\.boardDensity, density)
        .environment(\.taskKeyboard, TaskKeyboardNavigation(focus: $keyboardFocus, lastFocused: lastTaskFocus, move: moveKeyboardFocus))
        .onPreferenceChange(TaskFocusOrder.self) { taskFocusOrder = $0 }
        .onReceive(NotificationCenter.default.publisher(for: focusTaskSearch)) { _ in keyboardFocus = .search }
        .onReceive(NotificationCenter.default.publisher(for: addTaskShortcut)) { _ in addTaskFromKeyboard() }
        .onReceive(NotificationCenter.default.publisher(for: addTaskSibling)) { notice in
            if let request=notice.object as? TaskAddRequest,let after=request.afterID { requestSibling(listID:request.listID,afterID:after) }
        }
        .background {
            if reduceTransparency { Color(red:0.10,green:0.11,blue:0.13) }
            else { ZStack { NativeMaterial(); Color(red:0.07,green:0.08,blue:0.10).opacity(0.60) } }
        }
        .clipShape(RoundedRectangle(cornerRadius:16))
        .overlay(alignment:.leading) {
            if layout.model.edgeDockEnabled==true && !isRendering {
                Color.clear.frame(width:10).contentShape(Rectangle())
                    .background(alignment:.leading) {
                        HoverProbe { collapseHovered=$0 }.frame(width:collapseHovered ? 28:10)
                    }
                    .overlay(alignment:.leading) {
                        if collapseHovered {
                            Button { delegate?.collapseEdgeFromBoard() } label: {
                                Image(systemName:"chevron.right").boardFont(12,weight:.semibold).foregroundStyle(mint)
                                    .frame(width:28,height:48).background(.regularMaterial,in:RoundedRectangle(cornerRadius:8))
                            }.buttonStyle(.plain).help("כיווץ לפס הימני").accessibilityLabel("כיווץ לפס הימני")
                                .occupiedRegion()
                        }
                    }
                    .occupiedRegion()
            }
        }
        .overlayPreferenceValue(OccupiedRegionsKey.self) { regions in
            GeometryReader { proxy in
                WindowBackgroundDrag(occupied:regions.map { proxy[$0] })
            }
        }
        .environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
        .alert("המשימה לא הועברה",isPresented:Binding(
            get:{ taskMoveFailure != nil },set:{ if !$0 { taskMoveFailure=nil } })) {
            Button("אישור",role:.cancel) { taskMoveFailure=nil }
        } message: { Text(taskMoveFailure ?? "") }
        .onReceive(store.$snapshot) { value in if let value { layout.reconcile(value.columns.map(\.id)) } }
        .confirmationDialog("איך לסדר את הנושאים?",isPresented:$showDropChoice,titleVisibility:.visible) {
            Button("הזזה לפני העמודה") { finish("move") }
            Button("מעבר בין נושאים") { finish("stack") }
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
    var drafts: DraftStore!
    private let boardUndo = BoardUndo()
    var countdown:CountdownStore!
    var editorWindow:NSPanel?
    private var editorDraft: LocalDraft?
    private var edgePanel:NSPanel?
    private var edgeManager:EdgeWindowManager?
    private var dockDisplay:NSNumber?
    private var dockExpanded=false
    private var dockAnimation:NSPanel?
    private var minimizingNeighbor: EdgeWindowManager.Neighbor?
    private var lastDockTrust=false
    private var lastDockState="off"
    private var openedTilingSettings = false
    var dockEnabled:Bool { !previewMode && layout?.model.edgeDockEnabled==true }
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
        countdown=CountdownStore(url:previewMode ? nil:root.appendingPathComponent("countdown.json"))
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
        drafts = DraftStore(url: root.appendingPathComponent(previewMode ? "qa-drafts.json" : "drafts.json"),
                            submitted: Set(edits.outbox.edits.map(\.id)))
        edits.undo = boardUndo
        layout.undo = boardUndo
        store.undo = boardUndo
        if !previewMode && layout.model.normalWindowConfigured != true {
            layout.update { $0.normalWindowConfigured = true; $0.pinned = false }
        }
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:currentBaseWidth,height:boardBaseHeight),styleMask:[.titled,.resizable,.closable,.miniaturizable],backing:.buffered,defer:false)
        window.title = appDisplayName; window.appearance = NSAppearance(named:.darkAqua)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(red:0.10,green:0.11,blue:0.13,alpha:1)
        window.contentView = NSHostingView(rootView:CompactBoard(countdown:countdown,store:store,layout:layout,edits:edits)
            .environmentObject(edits).environmentObject(drafts).environmentObject(boardUndo))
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
        item.button?.title = appDisplayName; item.button?.toolTip = "\(appDisplayName) · לחיצה להצגה או הסתרה, קליק ימני להגדרות"; item.button?.target = self; item.button?.action = #selector(statusItemPressed(_:))
        item.button?.sendAction(on:[.leftMouseUp,.rightMouseUp])
        let mainMenu = NSMenu(); let appItem = NSMenuItem(); mainMenu.addItem(appItem); let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title:"סגירת \(appDisplayName)",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"))
        let editItem=NSMenuItem();let editMenu=NSMenu(title:"Edit");editItem.submenu=editMenu;mainMenu.addItem(editItem)
        let undoItem = NSMenuItem(title:"ביטול פעולה",action:#selector(undoLatest),keyEquivalent:"z")
        undoItem.target = self
        editMenu.addItem(undoItem)
        let searchItem = NSMenuItem(title:"חיפוש במשימות",action:#selector(focusSearch),keyEquivalent:"f")
        searchItem.target = self
        editMenu.addItem(searchItem)
        let addItem = NSMenuItem(title:"הוספת משימה",action:#selector(addTaskFromMenu),keyEquivalent:"n")
        addItem.target = self
        editMenu.addItem(addItem)
        let preferences = NSMenuItem(title:"הגדרות הווידג׳ט",action:#selector(openKeyboardSettings),keyEquivalent:",")
        preferences.target = self
        appMenu.addItem(preferences)
        for (title,action,key) in [("Cut","cut:","x"),("Copy","copy:","c"),("Paste","paste:","v"),("Select All","selectAll:","a")] {
            editMenu.addItem(NSMenuItem(title:title,action:NSSelectorFromString(action),keyEquivalent:key))
        }
        let windowItem=NSMenuItem(title:"Window",action:nil,keyEquivalent:"")
        let windowMenu=NSMenu(title:"Window"); windowItem.submenu=windowMenu; mainMenu.addItem(windowItem)
        let minimizeItem = NSMenuItem(title:"מזעור",action:#selector(minimizeBoard),keyEquivalent:"m")
        minimizeItem.target = self
        windowMenu.addItem(minimizeItem)
        let dockRight=NSMenuItem(title:"הצמדה לימין",action:#selector(placeInCorner),keyEquivalent:""); dockRight.target=self; windowMenu.addItem(dockRight)
        NSApp.mainMenu = mainMenu; NSApp.windowsMenu=windowMenu
        if !previewMode && CommandLine.arguments.contains("--enable-edge-dock") {
            layout.update { $0.edgeDockEnabled=true; $0.automaticTiling=true }
        }
        if dockEnabled {
            dockDisplay=(window.screen ?? NSScreen.main)?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            if layout.model.edgeDockWidth==nil { layout.update { $0.edgeDockWidth=Double(window.frame.width) } }
            setupEdgePanel()
            showEdge(expanded:false,fitNeighbor:false)
            refreshEdgeManager()
            NotificationCenter.default.addObserver(self,selector:#selector(screenGeometryChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        } else { showBoard() }
        if CommandLine.arguments.contains("--render-preview") || CommandLine.arguments.contains("--render-live-preview") {
            DispatchQueue.main.asyncAfter(deadline:.now()+1.0) { [weak self] in self?.capture("preview-compact.png"); NSApp.terminate(nil) }
        }
        if CommandLine.arguments.contains("--render-suite") { renderSuite() }
        if CommandLine.arguments.contains("--render-group-suite") { renderGroupSuite() }
        if CommandLine.arguments.contains("--ui-tests") { runUITests() }
    }
    @objc private func undoLatest() {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable {
            editor.undoManager?.undo()
        } else {
            boardUndo.perform()
        }
    }
    @objc private func focusSearch() {
        if !window.isVisible { showBoard() }
        NotificationCenter.default.post(name: focusTaskSearch, object: nil)
    }
    @objc private func addTaskFromMenu() {
        if !window.isVisible { showBoard() }
        NotificationCenter.default.post(name: addTaskShortcut, object: nil)
    }
    @objc private func openKeyboardSettings() {
        if !window.isVisible { showBoard() }
        guard let view = window.contentView else { return }
        settingsMenu().popUp(positioning:nil,at:NSPoint(x:14,y:24),in:view)
    }
    @objc private func compactDensity() { layout.update { $0.density = .compact } }
    @objc private func spaciousDensity() { layout.update { $0.density = .spacious } }
    func dockScreen()->NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)==dockDisplay
        } ?? NSScreen.screens.first
    }
    private func dockFrames(expanded:Bool)->(dock:CGRect,left:CGRect)? {
        guard let screen=dockScreen() else { return nil }
        let width=CGFloat(layout.model.edgeDockWidth ?? Double(window.frame.width))
        return EdgeGeometry.frames(visible:screen.visibleFrame,expandedWidth:expanded ? width:nil)
    }
    func setupEdgePanel() {
        guard edgePanel==nil else { return }
        let edge=NSPanel(contentRect:NSRect(x:0,y:0,width:24,height:100),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        edge.title="פס הווידג׳ט";edge.isReleasedWhenClosed=false;edge.hidesOnDeactivate=false
        edge.isFloatingPanel=true;edge.level = .floating
        edge.isOpaque=false;edge.backgroundColor = .clear;edge.hasShadow=false
        edge.isMovable=false;edge.collectionBehavior=[.canJoinAllSpaces,.ignoresCycle]
        edge.contentView=NSHostingView(rootView:EdgeTab(timer:countdown,open:{ [weak self] in self?.openEdgeFromTab() }).ignoresSafeArea())
        edgePanel=edge
    }
    func refreshEdgeManager() {
        if !dockEnabled || layout.model.automaticTiling != true {
            edgeManager?.stop();edgeManager=nil;lastDockTrust=false;lastDockState="off"
            recordInteraction("dock-manual");return
        }
        if edgeManager==nil {
            let manager=EdgeWindowManager(geometry:{ [weak self] in
                guard let self, self.dockAnimation == nil,
                      let frame=self.dockFrames(expanded:self.dockExpanded),let screen=self.dockScreen(),let top=NSScreen.screens.first?.frame.maxY else { return nil }
                return (EdgeGeometry.axRect(frame.left,primaryTop:top),EdgeGeometry.axRect(screen.frame,primaryTop:top))
            })
            manager.trustChanged = { [weak self] trust in
                self?.lastDockTrust = trust
                self?.lastDockState = trust ? "ready" : "permission-required"
                if trust { self?.openedTilingSettings = false }
                self?.recordInteraction("dock-trust")
            }
            manager.placement={ [weak self] _,_ in self?.lastDockState="placed";self?.recordInteraction("dock-neighbor-fit") }
            edgeManager=manager
        }
        edgeManager?.start()
    }
    func showEdge(expanded:Bool,fitNeighbor:Bool=true) {
        guard dockEnabled, dockAnimation == nil else { return }
        let neighbor = fitNeighbor ? edgeManager?.captureNeighbor() : nil
        applyEdge(expanded: expanded, neighbor: neighbor)
    }
    private func applyEdge(expanded: Bool, neighbor: EdgeWindowManager.Neighbor?) {
        guard dockEnabled,let frames=dockFrames(expanded:expanded) else { return }
        let opening = expanded && !dockExpanded
        dockExpanded=expanded
        if expanded {
            edgePanel?.orderOut(nil)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.isMovable=false;window.level = .floating
            window.setFrame(frames.dock,display:true)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps:true)
        } else {
            window.orderOut(nil)
            setupEdgePanel()
            edgePanel?.setFrame(frames.dock,display:true)
            edgePanel?.orderFrontRegardless()
        }
        recordInteraction(expanded ? "dock-expanded":"dock-collapsed")
        edgeManager?.fitCaptured(neighbor)
        if opening && !openedTilingSettings { requestTilingPermission() }
    }
    func animateEdge(expanded:Bool) {
        guard dockEnabled, dockAnimation == nil, expanded != dockExpanded else { return }
        let neighbor = edgeManager?.captureNeighbor()
        guard let compact=dockFrames(expanded:false)?.dock, let full=dockFrames(expanded:true)?.dock,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let view=window.contentView else {
            applyEdge(expanded: expanded, neighbor: neighbor);return
        }
        if expanded { window.setFrame(full,display:false) }
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width>2,view.bounds.height>2,
              let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {
            applyEdge(expanded: expanded, neighbor: neighbor);return
        }
        view.cacheDisplay(in:view.bounds,to:rep)
        let image=NSImage(size:view.bounds.size);image.addRepresentation(rep)
        let start=expanded ? compact:full, end=expanded ? full:compact
        let panel=NSPanel(contentRect:start,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.backgroundColor=NSColor(red:0.075,green:0.09,blue:0.11,alpha:1)
        panel.level = .floating;panel.hidesOnDeactivate=false;panel.hasShadow=false
        panel.ignoresMouseEvents=true;panel.collectionBehavior=[.canJoinAllSpaces,.ignoresCycle]
        let mask=NSView(frame:NSRect(origin:.zero,size:start.size));mask.wantsLayer=true;mask.layer?.masksToBounds=true
        let thumbnail=NSImageView(frame:NSRect(x:start.width-full.width,y:0,width:full.width,height:full.height))
        thumbnail.image=image;thumbnail.imageScaling = .scaleAxesIndependently;thumbnail.autoresizingMask = [.minXMargin]
        mask.addSubview(thumbnail);panel.contentView=mask;dockAnimation=panel
        panel.setFrame(start,display:true);panel.orderFrontRegardless()
        window.orderOut(nil);edgePanel?.orderOut(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration=0.21; context.timingFunction=CAMediaTimingFunction(name:.easeInEaseOut)
            panel.animator().setFrame(end,display:true)
        } completionHandler: { [weak self,weak panel] in
            MainActor.assumeIsolated {
                guard let self,let panel,self.dockAnimation===panel else { return }
                self.dockAnimation=nil
                self.applyEdge(expanded: expanded, neighbor: neighbor)
                panel.orderOut(nil)
            }
        }
    }
    @objc func openEdgeFromTab() { animateEdge(expanded:true) }
    func collapseEdgeFromBoard() { animateEdge(expanded:false) }
    @objc func screenGeometryChanged() { if dockEnabled { showEdge(expanded:dockExpanded,fitNeighbor:false) } }
    @objc func toggleEdgeMode() {
        if dockEnabled {
            layout.update { $0.edgeDockEnabled=false }
            edgePanel?.orderOut(nil); window.isMovable=true
            refreshEdgeManager();applyPin();showBoard()
        } else {
            layout.update { $0.edgeDockEnabled=true; if $0.automaticTiling==nil { $0.automaticTiling=false }; $0.edgeDockWidth=Double(window.frame.width) }
            dockDisplay=(window.screen ?? NSScreen.main)?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            showEdge(expanded:false,fitNeighbor:false);refreshEdgeManager()
        }
    }
    @objc func toggleAutoTiling() {
        guard dockEnabled else { return }
        let enabled = layout.model.automaticTiling != true
        layout.update { $0.automaticTiling = enabled }
        refreshEdgeManager()
        if enabled && !lastDockTrust { requestTilingPermission() }
    }
    @objc private func requestTilingPermission() {
        guard edgeManager?.openAccessibilitySettings() == true else { return }
        openedTilingSettings = true
        recordInteraction("dock-accessibility-settings")
    }
    func presentEditor(columnID:String,draft:EditDraft) {
        closeEditor()
        guard let session = drafts.begin(draft, columnID: columnID) else { return }
        presentDraft(session, restored: false)
    }
    func openSavedDraft(_ draft: LocalDraft) {
        closeEditor()
        guard drafts.activate(draft) else { return }
        presentDraft(draft, restored: true)
    }
    private func presentDraft(_ session: LocalDraft, restored: Bool) {
        let draft = session.context
        editorDraft = session
        let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:372,height:250),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        panel.title=restored ? "המשך טיוטה" : draft.isNew ? "הוספת משימה":"עריכת משימה"
        panel.appearance=NSAppearance(named:.darkAqua);panel.isReleasedWhenClosed=false;panel.hidesOnDeactivate=false
        panel.delegate = self
        panel.contentView=NSHostingView(rootView:EditLinePopover(draft:draft,initialText:session.text,restored:restored,save:{ [weak self] text in
            guard let self else { return false }
            let saved=self.edits.saveDraft(draft,columnID:session.columnID,text:text,editID:session.id)
            if saved { self.closeEditor(discard: true) };return saved
        },cancel:{ [weak self] in self?.closeEditor(discard: true) },draftChanged:{ [weak self] text in
            self?.drafts.update(session, text: text)
        },nextTask:draft.target == "pageTask" ? {
            if let listID=draft.listID {
                NotificationCenter.default.post(name:addTaskSibling,object:TaskAddRequest(listID:listID,afterID:draft.row.id))
            }
        } : nil))
        let screen=window.screen ?? NSScreen.main!
        let visible=screen.visibleFrame
        let x=min(visible.maxX-panel.frame.width-8,max(visible.minX+8,window.frame.midX-panel.frame.width/2))
        let y=min(visible.maxY-panel.frame.height-8,max(visible.minY+8,window.frame.midY-panel.frame.height/2))
        panel.setFrameOrigin(NSPoint(x:x,y:y));editorWindow=panel
        window.addChildWindow(panel,ordered:.above)
        NSApp.activate(ignoringOtherApps:true);panel.makeKeyAndOrderFront(nil)
        recordInteraction("edit-open:"+draft.row.id)
    }
    func closeEditor(discard: Bool = false) {
        if let editorDraft { drafts.release(editorDraft, discard: discard) }
        editorDraft = nil
        if let editorWindow { editorWindow.delegate=nil; window.removeChildWindow(editorWindow);editorWindow.close() }
        editorWindow = nil
    }
    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSWindow, panel === editorWindow else { return }
        if let editorDraft { drafts.release(editorDraft, discard: false) }
        editorDraft = nil
        window.removeChildWindow(panel)
        editorWindow = nil
    }
    func applyLimits() {
        window.resizeIncrements = NSSize(width:1,height:1)
        window.minSize = NSSize(width:260,height:220)
        window.maxSize = NSSize(width:5000,height:5000)
    }
    func fitScreen(_ visible:NSRect,width requestedWidth:CGFloat,x requestedX:CGFloat,display:Bool=true) {
        let width=min(visible.width,min(window.maxSize.width,max(window.minSize.width,requestedWidth)))
        let x=min(visible.maxX-width,max(visible.minX,requestedX))
        let target=NSRect(x:x,y:visible.minY,width:width,height:visible.height)
        if window.frame != target { window.setFrame(target,display:display) }
    }
    func applyPin() { window.level = dockEnabled || layout.model.pinned ? .floating:.normal }
    func updateGeometry() { if window != nil { applyLimits() } }
    @objc func togglePin() { layout.update { $0.pinned.toggle() }; applyPin() }
    @objc func placeInCorner() {
        if previewMode { window.setFrameOrigin(NSPoint(x:-10000,y:-10000)); return }
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        if layout.model.pinned { layout.update { $0.pinned = false }; applyPin() }
        fitScreen(visible,width:window.frame.width,x:visible.maxX-window.frame.width)
    }
    @objc func showBoard() { if dockEnabled { showEdge(expanded:true);return }; if window.isMiniaturized { window.deminiaturize(nil) }; window.makeKeyAndOrderFront(nil); if let editorWindow, editorWindow.isVisible { editorWindow.makeKeyAndOrderFront(nil) }; recordInteraction("show") }
    @objc func toggleBoard() { if dockEnabled { animateEdge(expanded:!dockExpanded);return }; if window.isVisible { window.orderOut(nil) } else { showBoard() }; recordInteraction("toggle") }
    @objc private func minimizeBoard() {
        if dockEnabled { collapseEdgeFromBoard() }
        else { window.performMiniaturize(nil) }
    }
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
        add(window.isVisible ? "כיווץ הלוח":"הצגת הלוח",#selector(toggleBoard))
        add(dockEnabled ? "חזרה לחלון רגיל":"פס קבוע בימין",#selector(toggleEdgeMode),dockEnabled ? .on:.off)
        if dockEnabled {
            let automaticTiling = layout.model.automaticTiling == true
            add("התאמת החלון הפעיל",#selector(toggleAutoTiling),automaticTiling ? .on:.off)
            if automaticTiling && !lastDockTrust {
                add("פתיחת הגדרות נגישות…",#selector(requestTilingPermission))
            }
        } else { add("הצמדה לימין",#selector(placeInCorner)) }
        add("תמיד מעל החלונות",#selector(togglePin),layout.model.pinned ? .on:.off)
        menu.addItem(.separator())
        let density = layout.model.density ?? .compact
        add("צפיפות קומפקטית",#selector(compactDensity),density == .compact ? .on:.off)
        add("צפיפות מרווחת",#selector(spaciousDensity),density == .spacious ? .on:.off)
        menu.addItem(.separator())
        add("גודל קטן",#selector(smallSize));add("גודל רגיל",#selector(defaultSize));add("גודל גדול",#selector(largeSize))
        menu.addItem(.separator());add("איפוס סדר וקיבוץ",#selector(resetLayout))
        menu.addItem(.separator()); menu.addItem(NSMenuItem(title:"סגירת \(appDisplayName)",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"))
        return menu
    }
    func showFooterSettings() {
        guard let view=window?.contentView else { return }
        recordInteraction("footer-settings")
        let point=view.convert(window.mouseLocationOutsideOfEventStream,from:nil)
        settingsMenu().popUp(positioning:nil,at:point,in:view)
    }
    func showSettings() {
        recordInteraction("right-click-settings")
        item.menu = settingsMenu(); item.button?.performClick(nil); item.menu = nil
    }
    func recordInteraction(_ action:String) {
        guard let window else { return }; let frame = window.frame
        let receipt:[String:Any] = ["action":action,"at":ISO8601DateFormatter().string(from:Date()),"visible":window.isVisible,"frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height],"groupCount":layout?.model.groups.count ?? 0]
        var verified=receipt
        verified["version"]=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
        verified["build"]=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? ""
        verified["nativeWindow"] = window.styleMask.contains(.miniaturizable) && !(window is NSPanel)
        verified["windowLevel"] = window.level.rawValue
        verified["edgeDockEnabled"] = dockEnabled
        verified["dockExpanded"] = dockExpanded
        verified["stripVisible"] = edgePanel?.isVisible ?? false
        verified["automaticTiling"] = layout?.model.automaticTiling ?? false
        verified["accessibilityGranted"] = lastDockTrust
        verified["dockStatus"] = lastDockState
        if let edgePanel,edgePanel.isVisible {
            let strip=edgePanel.frame
            verified["stripFrame"]=["x":strip.minX,"y":strip.minY,"width":strip.width,"height":strip.height]
        }
        if let visible=window.screen?.visibleFrame {
            verified["visibleScreen"]=["x":visible.minX,"y":visible.minY,"width":visible.width,"height":visible.height]
        }
        if let data = try? JSONSerialization.data(withJSONObject:verified,options:.sortedKeys) { try? data.write(to:root.appendingPathComponent(previewMode ? "qa-interaction-receipt.json":"interaction-receipt.json"),options:.atomic) }
    }
    func windowShouldClose(_ sender:NSWindow)->Bool {
        if dockEnabled && sender===window { collapseEdgeFromBoard();return false }
        return true
    }
    func windowWillMiniaturize(_ notification: Notification) {
        guard dockEnabled, (notification.object as? NSWindow) === window else { return }
        minimizingNeighbor = edgeManager?.captureNeighbor()
    }
    func windowDidMiniaturize(_ notification: Notification) {
        guard dockEnabled, (notification.object as? NSWindow) === window else { return }
        let neighbor = minimizingNeighbor
        minimizingNeighbor = nil
        applyEdge(expanded: false, neighbor: neighbor)
    }
    func windowDidEndLiveResize(_ notification:Notification) {
        if dockEnabled && dockExpanded {
            layout.update { $0.edgeDockWidth=Double(window.frame.width) }
            showEdge(expanded:true)
        }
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
if CommandLine.arguments.contains("--handoff-tests") {
    do { try runTaskHandoffTests() } catch { fputs("FAIL \(error)\n",stderr);exit(1) }
} else if CommandLine.arguments.contains("--countdown-tests") {
    MainActor.assumeIsolated { runCountdownTests() }
} else if CommandLine.arguments.contains("--dock-tests") {
    runDockTests()
} else if CommandLine.arguments.contains("--news-tests") {
    runNewsTests()
} else if CommandLine.arguments.contains("--edit-tests") {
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
