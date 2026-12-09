import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import Combine
import ServiceManagement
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
    struct Quote: Decodable { let value:Double; let asOf:String; let changePercent: Double? }
    let schemaVersion:Int
    let usdIls:Quote?
    let btcUsd:Quote?
    let eurIls: Quote?
    let gbpIls: Quote?
    let chfIls: Quote?
    let ethUsd: Quote?
}
struct NewsArchive: Decodable { let items: [DailyNews.Story] }
struct NewsReplacement: Codable, Equatable {
    let at: Date
    let title: String
    let url: URL
    let replacement: URL
}
struct NewsRating: Codable, Equatable {
    let at: Date
    let title: String
    let url: URL
    let positive: Bool
    let detail: String?
}
struct NewsChoices: Codable, Equatable {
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
func cachedNewsThumbnail(_ url: URL, directory: URL) -> URL {
    let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent("news-thumbnails", isDirectory: true).appendingPathComponent(hash + ".jpg")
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
#if BATSAD_FIXTURE
let isFixture = true
let root = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Fixture", isDirectory: true)
#else
let isFixture = false
let root = home.appendingPathComponent("dot-progress", isDirectory: true)
#endif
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
private struct BoardReadback {
    var snapshot: Snapshot?
    var news: DailyNews?
    var archive: [DailyNews.Story]?
    var market: MarketQuotes?
    var generalNews: GeneralNews?
    var assets: NotionAssets?
    var savedNewsReceipt: SavedNewsReceipt?
    var statusFailed = false
    var artwork: [URL: CGImage?] = [:]
    var artworkIndex: [URL: URL]?
}

@MainActor
func runCleanInstallTest(sample: URL) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("Batsad-install-" + UUID().uuidString, isDirectory: true)
    defer { try? files.removeItem(at: directory) }
    let (layout, firstLaunch) = try loadInstalledBoardLayout(in: directory, background: false)
    let status = directory.appendingPathComponent("status.json")
    precondition(firstLaunch && layout.model.edgeDockEnabled == true && layout.model.automaticTiling != true)
    precondition(!files.fileExists(atPath: status.path))
    let sampleBytes = try Data(contentsOf: sample)
    try sampleBytes.write(to: status, options: .atomic)
    let snapshot = try decodeSnapshot(Data(contentsOf: status))
    precondition(snapshot.taskLists?.count == 4)
    layout.update {
        $0.density = .spacious
        $0.edgeDockEnabled = false
        $0.edgeDockWidth = 320
    }
    let (restored, subsequentLaunch) = try loadInstalledBoardLayout(in: directory, background: false)
    let actualBytes = try Data(contentsOf: status)
    precondition(!subsequentLaunch && restored.model == layout.model && actualBytes == sampleBytes)
    print("PASS clean install: data directory, default dock, four synthetic lists, and preservation on reopen")
}

// All mutable cache members are confined to BoardStore's serial read queue.
private final class BoardFiles: @unchecked Sendable {
    let directory: URL
    private var previous: [String: Data] = [:]
    private var imageStamps: [URL: String] = [:]
    private var newsURLs: [URL] = []
    private var archiveURLs: [URL] = []
    private var generalURLs: [URL] = []
    private var artworkIndex: [URL: URL] = [:]

    init(_ directory: URL) { self.directory = directory }

    private func changed<T>(_ name: String, decode: (Data) throws -> T?) throws -> T? {
        let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
        guard previous[name] != bytes, let value = try decode(bytes) else { return nil }
        previous[name] = bytes
        return value
    }

    func read() -> BoardReadback {
        var result = BoardReadback()
        result.savedNewsReceipt = try? changed("saved-news-receipt.json") { bytes in
            try JSONDecoder().decode(SavedNewsReceipt.self, from: bytes)
        }
        result.assets = try? changed("notion-assets.json", decode: NotionAssets.decode)
        result.market = try? changed("market-quotes.json") { bytes in
            let value = try JSONDecoder().decode(MarketQuotes.self, from: bytes)
            return value.schemaVersion == 1 ? value : nil
        }
        result.generalNews = try? changed("general-news.json") { bytes in
            let value = try JSONDecoder().decode(GeneralNews.self, from: bytes)
            guard value.schemaVersion == 1, value.israel.count <= 5, value.world.count <= 5,
                  (value.israel + value.world).allSatisfy({ safeURL($0.url.absoluteString)?.scheme == "https" }) else { return nil }
            let israel = value.israel.filter {
                ($0.source == "C14" && ["www.c14.co.il", "c14.co.il"].contains($0.url.host ?? "")) ||
                ($0.source.hasPrefix("כלכליסט · ") && ["www.calcalist.co.il", "calcalist.co.il"].contains($0.url.host ?? ""))
            }
            return GeneralNews(schemaVersion: 1, israel: israel, world: value.world)
        }
        result.archive = try? changed("news-archive.json") { bytes in
            let value = try JSONDecoder().decode(NewsArchive.self, from: bytes)
            guard value.items.count <= 28 else { return nil }
            return value.items.filter { safeURL($0.url.absoluteString)?.scheme == "https" }
        }
        result.news = try? changed("daily-news.json") { bytes in
            let value = try JSONDecoder().decode(DailyNews.self, from: bytes)
            return value.items.count <= 5 && value.items.allSatisfy { safeURL($0.url.absoluteString)?.scheme == "https" } ? value : nil
        }
        do { result.snapshot = try changed("status.json", decode: decodeSnapshot) }
        catch { result.statusFailed = true }

        if let news = result.news { newsURLs = Array(news.items.prefix(3)).compactMap(\.imageURL) }
        if let archive = result.archive { archiveURLs = archive.compactMap(\.imageURL) }
        if let news = result.generalNews { generalURLs = Array(news.israel.prefix(3)).compactMap(\.imageURL) }
        result.artworkIndex = try? changed("news-source-artwork.json") { bytes in
            let values = try JSONDecoder().decode([String: String].self, from: bytes)
            guard values.count <= 100 else { return nil }
            var index: [URL: URL] = [:]
            for (article, location) in values {
                if let article = safeURL(article), let image = safeURL(location), article.scheme == "https", image.scheme == "https" {
                    index[article] = image
                }
            }
            return index
        }
        if let index = result.artworkIndex { artworkIndex = index }
        let images = Set(newsURLs + generalURLs + archiveURLs + Array(artworkIndex.values))
        for url in imageStamps.keys.filter({ !images.contains($0) }) {
            imageStamps[url] = nil
            result.artwork[url] = .some(nil)
        }
        for url in images where safeURL(url.absoluteString)?.scheme == "https" {
            let file = cachedNewsThumbnail(url, directory: directory)
            let attrs = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey])
            let stamp = attrs.map { "\($0.contentModificationDate?.timeIntervalSince1970 ?? 0):\($0.fileSize ?? 0):\(String(describing: $0.fileResourceIdentifier))" } ?? "missing"
            guard imageStamps[url] != stamp else { continue }
            imageStamps[url] = stamp
            guard attrs?.fileSize ?? 0 > 0, attrs?.fileSize ?? 0 < 1_000_000,
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512,
                      kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary) else {
                result.artwork[url] = .some(nil)
                continue
            }
            result.artwork[url] = .some(image)
        }
        return result
    }
}

@MainActor final class BoardStore: ObservableObject {
    weak var undo: BoardUndo?
    @Published var snapshot: Snapshot?
    @Published var news: DailyNews?
    @Published var archive: [DailyNews.Story] = []
    @Published var newsChoices = NewsChoices()
    @Published private(set) var newsFeedbackFailed = false
    @Published var market: MarketQuotes?
    @Published var generalNews: GeneralNews?
    @Published private(set) var notionAssets: NotionAssets?
    @Published private(set) var thumbnails: [URL: NSImage] = [:]
    @Published private(set) var artworkIndex: [URL: URL] = [:]
    @Published var error: String?
    let assetEdits: NotionAssetEditStore
    let savedNews: SavedNewsStore
    private let directory: URL
    private let files: BoardFiles
    private let io = DispatchQueue(label: "batsad.board-read", qos: .utility)
    private let feedbackWriter: SnapshotWriter<NewsChoices>
    private var loading = false
    private(set) var lastRead = Date.distantPast
    private var cacheProcess: Process?
    private var lastCacheKey: Set<URL> = []
    private var lastCacheAt = Date.distantPast
    private var timer: Timer?
    private var reloadTaskPreferences: ((Snapshot?) -> Void)?
    var hasUnwrittenNewsChoices: Bool { feedbackWriter.hasWork }

    var newsRows: (active: [DailyNews.Story], previous: [DailyNews.Story]) {
        newsChoices.columns(for: news, archive: archive)
    }

    init(directory: URL = root, reloadInterval: TimeInterval = 5) {
        self.directory = directory
        files = BoardFiles(directory)
        assetEdits = NotionAssetEditStore(directory: directory, preview: isRendering)
        savedNews = SavedNewsStore(directory: directory, preview: isRendering)
        let choicesURL = directory.appendingPathComponent(isRendering ? "qa-news-feedback.json" : "news-feedback.json")
        feedbackWriter = SnapshotWriter(label: "batsad.news-feedback", background: true) { choices in
            try editEncoder().encode(choices).write(to: choicesURL, options: .atomic)
        }
        if let data = try? Data(contentsOf: choicesURL), let saved = try? editDecoder().decode(NewsChoices.self, from: data) {
            newsChoices = saved
        }
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: reloadInterval, repeats: true) { [weak self] tick in
            MainActor.assumeIsolated {
                guard let self else { tick.invalidate(); return }
                self.feedbackWriter.retry()
                self.savedNews.retry()
                self.reload()
            }
        }
    }

    func rateNews(_ story: DailyNews.Story, positive: Bool) {
        guard let news else { return }
        let previous = newsChoices
        var next = previous
        guard next.rate(story.url, positive: positive, edition: news, archive: archive,
                        illustrated: { sourceImage(for: $0.url, proposed: $0.imageURL) != nil }) else { return }
        let updated = next
        setNewsChoices(updated)
        undo?.register(positive ? "לייק לידיעה" : "החלפת ידיעה", redo: { [weak self] in
            self?.replaceNewsChoices(from: previous, to: updated) ?? false
        }) { [weak self] in self?.replaceNewsChoices(from: updated, to: previous) ?? false }
    }

    private func replaceNewsChoices(from expected: NewsChoices, to replacement: NewsChoices) -> Bool {
        guard newsChoices == expected else { return false }
        setNewsChoices(replacement)
        return true
    }

    private func setNewsChoices(_ choices: NewsChoices) {
        newsChoices = choices
        feedbackWriter.submit(choices) { [weak self] saved in
            if self?.newsFeedbackFailed == saved { self?.newsFeedbackFailed = !saved }
        }
    }

    func watchTaskPreferences(in layout: LayoutStore, drafts: DraftStore, boardHasFocus: @escaping () -> Bool) {
        reloadTaskPreferences = { [weak layout, weak drafts] snapshot in
            guard let layout, let drafts else { return }
            drafts.retry()
            layout.retry()
            layout.refreshSharedPreferences(snapshot: snapshot, editing: drafts.hasUnfinishedEditing,
                                            boardHasFocus: boardHasFocus())
        }
    }

    private func reload() {
        guard !loading else { return }
        loading = true
        assetEdits.reload()
        let files = files
        io.async { [weak self] in
            let result = files.read()
            DispatchQueue.main.async { self?.apply(result) }
        }
    }

    private func apply(_ result: BoardReadback) {
        loading = false
        lastRead = Date()
        if let receipt = result.savedNewsReceipt { savedNews.accept(receipt) }
        if let assets = result.assets, let date = assets.observedDate, date >= (notionAssets?.observedDate ?? .distantPast) {
            notionAssets = assets
            if !isRendering {
                writeReceipt("notion-assets-display-receipt.json", [
                    "observedAt": assets.observedAt, "count": assets.items.count, "sourceURL": assets.sourceURL.absoluteString
                ])
            }
        }
        if let general = result.generalNews { generalNews = general }
        if let market = result.market { self.market = market }
        if let archive = result.archive { self.archive = archive }
        if let news = result.news {
            self.news = news
            writeReceipt(isRendering ? "qa-news-display-receipt.json" : "news-display-receipt.json",
                         ["date": news.date, "messageID": news.messageID])
        }
        if let index = result.artworkIndex, index != artworkIndex { artworkIndex = index }
        if !result.artwork.isEmpty {
            var images = thumbnails
            for (url, value) in result.artwork {
                images[url] = value.map { NSImage(cgImage: $0, size: .zero) }
            }
            thumbnails = images
        }
        if let next = result.snapshot, next.revision >= (snapshot?.revision ?? 0) {
            snapshot = next
            writeReceipt(isRendering ? "qa-display-receipt.json" : "display-receipt.json", [
                "revision": next.revision, "loadedAt": Date().ISO8601Format(), "columnIDs": next.columns.map(\.id)
            ])
        }
        let unavailable = result.statusFailed || (result.snapshot.map { $0.revision < (snapshot?.revision ?? 0) } ?? false)
        let message = unavailable ? (snapshot == nil ? "ממתינה לקובץ הסטטוס" : "לא ניתן לקרוא את העדכון האחרון") : nil
        if error != message { error = message }
        reloadTaskPreferences?(snapshot)
        fillMissingArtwork()
    }

    private func writeReceipt(_ filename: String, _ values: [String: Any]) {
        let url = directory.appendingPathComponent(filename)
        io.async {
            if let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func sourceImage(for article: URL, proposed: URL?) -> NSImage? {
        proposed.flatMap { thumbnails[$0] } ?? artworkIndex[article].flatMap { thumbnails[$0] }
    }

    private func fillMissingArtwork() {
        guard !isRendering, !isFixture, cacheProcess == nil,
              let script = Bundle.main.url(forResource: "cache-news-images", withExtension: "py") else { return }
        let current = (news?.items.prefix(3).map { ($0.url, $0.imageURL) } ?? []) +
            (generalNews?.israel.prefix(3).map { ($0.url, $0.imageURL) } ?? [])
        let older = archive.prefix(10).compactMap { story in story.imageURL.map { (story.url, Optional($0)) } }
        let missing = Set((current + older).compactMap { sourceImage(for: $0.0, proposed: $0.1) == nil ? $0.0 : nil })
        guard !missing.isEmpty, missing != lastCacheKey || Date().timeIntervalSince(lastCacheAt) >= 1800 else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "--root", directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.cacheProcess = nil
                self?.reload()
            }
        }
        lastCacheKey = missing
        lastCacheAt = Date()
        do { try process.run(); cacheProcess = process } catch { cacheProcess = nil }
    }
}
func dateText(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "he_IL"); f.dateFormat = "dd.MM · HH:mm"; return f.string(from: date)
}
func statusText(_ status: String) -> String {
    ["active":"בטיפול", "waiting":"ממתין", "blocked":"חסום", "done":"הושלם", "unknown":"לא אומת"][status] ?? "לא אומת"
}
func statusColor(_ status: String) -> Color {
    switch status { case "active": return boardAccent
    case "waiting": return Color(nsColor: .systemOrange)
    case "blocked": return Color(nsColor: .systemRed)
    case "done": return Color(nsColor: .systemGreen)
    default: return .secondary }
}

struct BoardMaterial: View {
    var material: NSVisualEffectView.Material = .sidebar
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            WindowBlur(material: material)
        }
    }
}

private struct WindowBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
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
            Image(systemName: folded ? "chevron.left":"chevron.down").boardIconFont(9,weight:.semibold)
                .flipsForRightToLeftLayoutDirection(false).frame(width:21,height:18).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(boardAccent)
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
                Text(title).boardFont(BoardText.heading, weight: .semibold)
                Spacer(minLength: 4)
                Image(systemName: folded ? "chevron.left" : "chevron.down")
                    .boardIconFont(9, weight: .semibold).foregroundStyle(boardAccent)
                    .flipsForRightToLeftLayoutDirection(false).accessibilityHidden(true)
            }.frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).boardControlFocus(category: true)
        .accessibilityLabel(title).accessibilityValue(folded ? "מקופל" : "פתוח")
        .accessibilityAddTraits(.isHeader)
        .help(hint ?? (folded ? "פתיחת הקטגוריה" : "קיפול הקטגוריה"))
    }
}

let boardAccent = Color(nsColor: .controlAccentColor)
enum BoardPalette {
    static let cornerRadius: CGFloat = 16
    static let border = Color(nsColor: .separatorColor)
    static let textColor = brighterLabel(.labelColor)
    static let text = Color(nsColor: textColor)
    static let secondaryText = Color(nsColor: brighterLabel(.secondaryLabelColor))
    static let accentText = boardAccent.mix(with: .white, by: 0.20)

    private static func brighterLabel(_ color: NSColor) -> NSColor {
        var label = color
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            label = color.usingColorSpace(.sRGB) ?? color
        }
        return label.withAlphaComponent(min(1, label.alphaComponent * 1.20))
    }
}
struct CompactBullets: View {
    let title: String; let items: [String]; let next: Bool
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).boardFont(9,weight:.medium).foregroundStyle(.secondary)
            ForEach(Array(items.enumerated()),id:\.offset) { _,item in
                HStack(alignment:.top,spacing:5) {
                    Image(systemName:next ? "arrow.left":"circle.fill").boardIconFont(next ? 7:3,weight:.medium)
                        .foregroundStyle(next ? boardAccent:Color.secondary).frame(width:7,height:13)
                    Text(rtl(item)).boardFont(BoardText.body).lineSpacing(1).fixedSize(horizontal:false,vertical:true)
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
                Image(systemName:column.symbol).boardIconFont(11,weight:.medium).foregroundStyle(boardAccent)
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
                    ProgressView(value:Double(stages.filter(\.complete).count),total:Double(stages.count)).progressViewStyle(.linear).tint(boardAccent)
                }.help(stages.map { ($0.complete ? "✓ ":"○ ")+$0.title }.joined(separator:"\n"))
            }
            if compressed {
                VStack(alignment:.leading,spacing:6) {
                    if let line=currentRows.first { InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,columnID:column.id,context:rowContext(line.row)) } else { Text(rtl(column.summary)).boardFont(BoardText.body).lineLimit(2) }
                    HStack(alignment:.top,spacing:4) {
                        Image(systemName:"arrow.left").boardIconFont(7).foregroundStyle(boardAccent).frame(height:12)
                        if let line=nextRows.first { InlineEditableText(text:line.row.text,pending:line.pending,conflict:line.conflict,columnID:column.id,context:rowContext(line.row)) } else { Text("אין צעד נוסף").boardFont(10) }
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
                Button { details = true } label: { Image(systemName:"info.circle").boardIconFont(8.5) }.buttonStyle(.plain).help("כל הפרטים")
                if let url = safeURL(column.sourceURL) {
                    Link(destination:url) { Image(systemName:"arrow.up.left.square").boardIconFont(9) }.help(column.sourceLabel)
                }
                if column.id == "tasks" {
                    Button { (NSApp.delegate as? AppDelegate)?.presentEditor(columnID:column.id,draft:EditDraft(row:TaskLine(id:"user-"+UUID().uuidString,section:"next",text:"",url:nil),isNew:true,revision:revision)) } label: { Image(systemName:"plus").boardIconFont(9) }.buttonStyle(.plain).help("הוספת שורה למשימות").accessibilityLabel("הוספת משימה")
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
/// Native tracking works in the floating panel and follows the visible portion
/// of each control when content scrolls or disclosure changes its frame.
@MainActor final class LocalHoverProbe: NSView {
    private var area: NSTrackingArea?
    private var inside: Bool?
    var changed: (Bool) -> Void = { _ in }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { update(false) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        area = next
        addTrackingArea(next)
        DispatchQueue.main.async { [weak self] in self?.refreshPointer() }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        update(true)
    }

    override func mouseExited(with event: NSEvent) { update(false) }

    private func refreshPointer() {
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else { update(false); return }
        let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        update(visibleRect.contains(convert(point, from: nil)))
    }

    private func update(_ value: Bool) {
        guard value != inside else { return }
        inside = value
        changed(value)
    }
}

private final class BoardHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
            Image(systemName:symbol).boardIconFont(10,weight:.medium).foregroundStyle(active ? boardAccent:Color.primary.opacity(0.75))
                .frame(width:23,height:25)
                .background(Color.white.opacity(hovered ? 0.10:0.035),in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain).onHover { hovered = $0 }.help(help).accessibilityLabel(help).occupiedRegion()
    }
}
struct InsertionTarget: View {
    let dropped: () -> Bool
    @State private var over = false
    var body: some View {
        Color.clear.frame(width:5).overlay { if over { RoundedRectangle(cornerRadius:2).fill(boardAccent).frame(width:2) } }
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
                                .boardFont(expanded ? 18 : BoardText.body, weight: .semibold)
                                .foregroundStyle(.primary)
                                .lineLimit(expanded ? nil : 3)
                                .fixedSize(horizontal: false, vertical: true)
                            if !expanded && !caption.isEmpty {
                                Text(rtl(caption)).boardFont(BoardText.caption)
                                    .foregroundStyle(BoardPalette.text.opacity(0.82)).lineLimit(2)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .boardIconFont(9, weight: .semibold).foregroundStyle(.secondary).accessibilityHidden(true)
                    }.frame(minHeight: 28, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).boardControlFocus()
                    .accessibilityLabel(title).accessibilityValue(expanded ? "מורחבת" : "מכווצת")
                    .help(expanded ? "כיווץ הידיעה" : "הרחבת הידיעה")
                if !expanded { actions() }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !source.isEmpty { Text(rtl(source)).boardFont(BoardText.caption).foregroundStyle(.secondary) }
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
                        Text(hebrew ? rtl(detail) : detail).boardFont(BoardText.body).lineSpacing(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            .environment(\.layoutDirection, hebrew ? .rightToLeft : .leftToRight)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
                HStack {
                    if let sourceURL = safeURL(url.absoluteString) {
                        Link(destination: sourceURL) {
                            Label {
                                Text("לכתבה במקור").boardFont(BoardText.caption, weight: .medium)
                            } icon: {
                                Image(systemName: "arrow.up.right.square").boardIconFont(BoardText.caption, weight: .medium)
                            }.foregroundStyle(boardAccent)
                                .padding(.horizontal, 9).frame(minHeight: 28).contentShape(Rectangle())
                                .background(boardAccent.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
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

@MainActor private final class TaskDragMotion {
    var source: TaskPin?
    var branch: Set<String> = []
    var point = CGPoint.zero
    var cancelled = false

    func reset() {
        source = nil
        branch.removeAll()
        cancelled = false
    }
}

struct ScrollDuringTaskDrag: NSViewRepresentable {
    let active: Bool
    var insideCategory = false
    let scrolled: (CGFloat) -> Void

    final class Probe: NSView {
        private var timer: Timer?
        var scrolled: ((CGFloat) -> Void)?
        var insideCategory = false

        func track(_ active: Bool) {
            if !active { timer?.invalidate(); timer = nil; return }
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrollAtEdge() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func scrollAtEdge() {
            guard let scroll = enclosingScrollView, let window, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let size = clip.bounds.size
            let cursor = clip.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if insideCategory && !clip.visibleRect.contains(cursor) { return }
            let y = clip.isFlipped ? cursor.y - clip.bounds.minY : clip.bounds.maxY - cursor.y
            guard cursor.x >= clip.bounds.minX, cursor.x <= clip.bounds.maxX, y >= -14, y <= size.height + 14 else { return }
            let margin = min(48.0, size.height / 3)
            let speed = y < margin ? -min(10, (margin - y) / 4) : y > size.height - margin ? min(10, (y - size.height + margin) / 4) : 0
            guard speed != 0 else { return }
            let previous = clip.bounds.origin
            var desired = clip.bounds
            desired.origin.y += document.isFlipped ? speed : -speed
            let target = clip.constrainBoundsRect(desired).origin
            guard target != previous else { return }
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
            let delta = target.y - previous.y
            scrolled?(document.isFlipped ? delta : -delta)
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) {
        probe.insideCategory = insideCategory
        probe.scrolled = scrolled
        probe.track(active)
    }
    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.track(false) }
}

struct CompactBoard: View {
    @EnvironmentObject private var drafts: DraftStore
    @EnvironmentObject private var boardUndo: BoardUndo
    let countdown:CountdownStore
    @State private var countdownExpanded = false
    @ObservedObject var store: BoardStore
    @ObservedObject var layout: LayoutStore
    @ObservedObject var savedNews: SavedNewsStore
    @ObservedObject var edits: LocalEditStore
    @State private var dragging: String?
    @State private var draggingList: String?
    @State private var listDrop: DirectDrop?
    @State private var measuredLists:[String:CGRect]=[:]
    @State private var taskDrop: TaskDropDestination?
    @State private var taskRows: [TaskPin: CGRect] = [:]
    @State private var draggedTask: TaskPin?
    @State private var revealTaskDrop: TaskDropFocus?
    @State private var dragMotion = TaskDragMotion()
    @State private var taskMoveFailure: String?
    @State private var dropTarget: String?
    @State private var showDropChoice = false
    @State private var taskQuery=""
    @FocusState private var keyboardFocus: TaskFocusID?
    @State private var lastTaskFocus: TaskFocusID?
    @State private var focusBeforeSearch: TaskFocusID?
    @State private var contentWidth: CGFloat = 420
    @State private var scrollHeight = boardBaseHeight
    @State private var taskFocusOrder: [TaskFocusID] = []
    @State private var taskAddRequest: TaskAddRequest?
    @State private var openNewsDetail:URL?
    @State private var newsTabID: String?
    @State private var newCategory: NewCategory?
    @State private var taskListToRemove: PageTaskList?
    @State private var showHiddenTaskLists = false
    @State private var searchHovered=false
    @State private var collapseHovered=false
    var density: BoardDensity { layout.model.density ?? .compact }
    var searchFooter:some View {
        HStack(spacing:6) {
            searchField
            if edits.writeFailed || layout.writeFailed || drafts.writeFailed ||
                layout.hasSharedPreferenceConflicts || boardUndo.failure != nil {
                ToolButton(symbol: "exclamationmark.circle", help: "Saving and Sync", active: false) {
                    delegate?.showFooterSavingStatus()
                }.boardControlFocus()
            }
            if searchHovered {
                ToolButton(symbol:"gearshape",help:"Settings",active:false) { delegate?.showFooterSettings() }
            } else { Color.clear.frame(width:23,height:25).allowsHitTesting(false).accessibilityHidden(true) }
        }.padding(.horizontal,8).padding(.top,4).padding(.bottom,8)
            .contentShape(Rectangle()).background { HoverProbe { searchHovered=$0 } }.occupiedRegion()
    }
    var taskSearch:String { taskQuery.trimmingCharacters(in:.whitespacesAndNewlines) }
    var searchField:some View {
        HStack(spacing:6) {
            Image(systemName:"magnifyingglass").boardIconFont(10).foregroundStyle(.secondary)
            TextField("",text:$taskQuery).textFieldStyle(.plain).boardFont(BoardText.body)
                .multilineTextAlignment(.leading).help("חיפוש בכל המשימות").accessibilityLabel("חיפוש בכל המשימות")
                .focused($keyboardFocus, equals: .search)
                .onSubmit { focusFirstTask() }
                .onKeyPress(.downArrow) { focusFirstTask(); return .handled }
                .onKeyPress(.escape) {
                    if !taskQuery.isEmpty { taskQuery = ""; return .handled }
                    if let focusBeforeSearch { keyboardFocus = focusBeforeSearch; return .handled }
                    return .ignored
                }
            if !taskQuery.isEmpty {
                Button { taskQuery="" } label: { Image(systemName:"xmark.circle.fill").boardIconFont(10) }
                    .buttonStyle(.plain).help("ניקוי החיפוש").accessibilityLabel("ניקוי החיפוש")
            }
        }.padding(8).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
            .overlay { if keyboardFocus == .search { RoundedRectangle(cornerRadius:8).strokeBorder(boardAccent,lineWidth:1.5).allowsHitTesting(false) } }
            .occupiedRegion()
    }
    func focusFirstTask() {
        keyboardFocus = taskFocusOrder.first(where: {
            if case .row = $0 { return true }
            return false
        }) ?? taskFocusOrder.first ?? .search
    }
    func moveKeyboardFocus(from id: TaskFocusID, by step: Int) {
        guard let index = taskFocusOrder.firstIndex(of: id) else { return }
        let next = index + step
        if taskFocusOrder.indices.contains(next) { keyboardFocus = taskFocusOrder[next] }
        else if step > 0 { keyboardFocus = .search }
    }
    private func restoreTaskFocus(visible: [TaskFocusID]) {
        defer { taskFocusOrder = visible }
        guard let oldFocus = keyboardFocus ?? lastTaskFocus, oldFocus != .search,
              !visible.contains(oldFocus), delegate?.window.isKeyWindow == true,
              !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
        if let listID = oldFocus.listID, visible.contains(.list(listID)),
           !visible.contains(where: { if case .row(let pin) = $0 { return pin.listID == listID }; return false }) {
            keyboardFocus = .list(listID)
        } else if let index = taskFocusOrder.firstIndex(of: oldFocus), !visible.isEmpty {
            keyboardFocus = visible[min(index, visible.count - 1)]
        } else {
            keyboardFocus = visible.first ?? .search
        }
    }

    func addTaskFromKeyboard() {
        guard let snapshot = store.snapshot, let lists = snapshot.taskLists else { return }
        let available = layout.model.visibleTaskLists(edits.lists(lists, revision: snapshot.revision).map(\.id))
        let preferred = keyboardFocus?.listID ?? lastTaskFocus?.listID
        guard let target = preferred.flatMap({ available.contains($0) ? $0 : nil }) ?? available.first else { return }
        taskQuery = ""
        taskAddRequest = TaskAddRequest(listID:target)
    }
    func requestSibling(listID:String,afterID:String) {
        taskQuery = ""
        taskAddRequest = TaskAddRequest(listID:listID,afterID:afterID)
    }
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
    private func dropUnderPointer() -> TaskDropDestination? {
        guard let source = dragMotion.source, !dragMotion.cancelled,
              let proposal = taskDropDestination(at: dragMotion.point, lists: measuredLists, rows: taskRows,
                                                 sourceList: source.listID, excluding: dragMotion.branch),
              let snapshot = store.snapshot else { return nil }
        let shown = edits.lists(snapshot.taskLists ?? [], revision: snapshot.revision)
        guard let destination = shown.first(where: { $0.id == proposal.listID }),
              proposal.listID == source.listID || destination.items.count + dragMotion.branch.count <= 100 else { return nil }
        if let rowID = proposal.rowID {
            guard let row = destination.items.first(where: { $0.id == rowID }), !row.missingSource, !row.conflict,
                  proposal.relation != .child || !row.completed else { return nil }
        }
        return proposal
    }

    private func updateTaskDrop() {
        let candidate = dropUnderPointer()
        if taskDrop != candidate { taskDrop = candidate }
    }

    private func handleDrag(_ task: PageTask, from list: PageTaskList, value: DragGesture.Value, finished: Bool) {
        let source = TaskPin(listID: list.id, taskID: task.id)
        if dragMotion.source == nil && !finished {
            let branch = Set(PageTaskTree(list.items).branch(task.id, in: list.items).map(\.id))
            guard taskSearch.isEmpty, store.snapshot?.taskPage != nil, !task.conflict,
                  !drafts.hasTaskDraft(in: list.id, affecting: branch) else { return }
            dragMotion.source = source
            dragMotion.branch = branch
            draggedTask = source
        }
        guard dragMotion.source == source else { return }
        dragMotion.point = value.location
        if !finished { updateTaskDrop(); return }
        defer { cancelTaskDrag(list.id) }
        guard let target = dropUnderPointer(), let snapshot = store.snapshot else { return }
        if drafts.hasTaskDraft(in: list.id, affecting: dragMotion.branch) {
            taskMoveFailure = "יש לסיים את העריכה לפני העברת הענף."
            return
        }
        let lists = edits.lists(snapshot.taskLists ?? [], revision: snapshot.revision)
        guard let destination = lists.first(where: { $0.id == target.listID }) else { return }
        let targetRows = TaskPresentationDrag.ordered(destination.items, listID: destination.id, layout: layout.model)
        let anchor = target.rowID.flatMap { id in targetRows.first { $0.id == id } }
        let parentID = target.relation == .child ? anchor?.id : anchor?.parentID
        let allPeers = targetRows.filter { $0.parentID == parentID && !$0.missingSource }.map(\.id)
        let peers = allPeers.filter { !dragMotion.branch.contains($0) }
        let before: String?
        switch target.relation {
        case .list: before = peers.first
        case .before: before = anchor?.id
        case .after: before = anchor.flatMap { id in peers.drop(while: { $0 != id.id }).dropFirst().first }
        case .child: before = nil
        }
        let scope = TaskPresentationDrag.scope(listID: target.listID, parentID: parentID)
        if list.id == target.listID && task.parentID == parentID {
            guard let anchor else { return }
            layout.update(undoName: "סידור משימות") {
                _ = $0.placeRelative(task.id, target: anchor.id, after: target.relation == .after,
                                     available: allPeers, scope: scope)
            }
        } else {
            let placement = TaskPlacement(parentID: parentID, beforeID: before)
            guard edits.moveTask(task.id, from: list.id, to: target.listID, placement: placement,
                                 snapshot: snapshot, currentSnapshot: { [weak store] in store?.snapshot }) else {
                taskMoveFailure = edits.error ?? "מיקום היעד השתנה. אפשר לנסות שוב."
                return
            }
            layout.update { model in
                if model.isPaneCollapsed("list:" + target.listID) { model.togglePane("list:" + target.listID) }
                if let parentID, model.isTaskCollapsed(parentID, listID: target.listID) {
                    model.toggleTask(parentID, listID: target.listID)
                }
                if model.presentationOrder?[scope] != nil, let pivot = before ?? peers.last {
                    _ = model.placeRelative(task.id, target: pivot, after: before == nil, available: peers + [task.id], scope: scope)
                }
            }
        }
        revealTaskDrop = TaskDropFocus(pin: TaskPin(listID: target.listID, taskID: task.id))
    }

    private func cancelTaskDrag(_ source: String) {
        guard dragMotion.source?.listID == source else { return }
        dragMotion.reset()
        taskDrop = nil
        draggedTask = nil
    }

    private func taskDragScrolled(_ distance: CGFloat) {
        guard dragMotion.source != nil else { return }
        dragMotion.point.y += distance
        updateTaskDrop()
    }

    @ViewBuilder func card(_ id: String, snapshot: Snapshot, compressed: Bool = false) -> some View {
        if let column = snapshot.columns.first(where: { $0.id == id }) {
            if id=="tasks", let source=snapshot.taskLists {
                let lists = edits.lists(source, revision: snapshot.revision)
                let allLists = layout.model.visibleTaskLists(lists.map(\.id))
                VStack(spacing:density.spacing(7,12)) {
                    if taskSearch.isEmpty { taskCategoryControls(lists) }
                    ForEach(allLists,id:\.self) { listID in
                        PageTasksCard(snapshot:snapshot,layout:layout,edits:edits,listDrag:{ value,finished in
                            moveTaskList(listID,value:value,finished:finished,available:lists.map(\.id))
                        },dragTask:{ task,list,value,finished in
                            handleDrag(task, from: list, value: value, finished: finished)
                        },cancelDrag: cancelTaskDrag, draggingTask: draggedTask,
                          drop: taskDrop?.listID == listID ? taskDrop : nil, revealDrop: revealTaskDrop,
                          currentSnapshot:{ [weak store] in store?.snapshot },
                        detach:{ layout.update { $0.move(id,before:nil) } },listID:listID,search:taskSearch,addRequest:taskAddRequest,
                        addSibling:requestSibling,removeList:{ taskListToRemove = $0 })
                        .id("list:"+listID)
                        .background {
                            GeometryReader { g in
                                Color.clear.preference(key:DirectDragFrames.self,value:[listID:g.frame(in:.named("widget-task-lists"))])
                            }
                        }
                        .overlay(alignment:listDrop?.after==true ? .bottom:.top) {
                            if listDrop?.id==listID && draggingList != listID {
                                Rectangle().fill(boardAccent).frame(height:1.5).allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            if taskDrop?.listID == listID && taskDrop?.relation == .list {
                                RoundedRectangle(cornerRadius:12).strokeBorder(boardAccent,lineWidth:1.5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                    }
                }.coordinateSpace(name:"widget-task-lists")
                 .onPreferenceChange(DirectDragFrames.self) { measuredLists=$0 }
                 .onPreferenceChange(TaskRowFrames.self) { frames in
                     taskRows = frames
                     if dragMotion.source != nil { updateTaskDrop() }
                 }
                 .onDrop(of:[UTType.plainText],isTargeted:nil) { _ in target(id) }
            } else {
                CompactCard(column:column,revision:snapshot.revision,edits:edits,draggable:{ provider(id) },detach:{ layout.update { $0.move(id,before:nil) } },compressed:compressed,folded:layout.model.isPaneCollapsed("column:"+id),toggleFold:{ layout.update { $0.togglePane("column:"+id) } })
                    .onDrop(of:[UTType.plainText],isTargeted:nil) { _ in target(id) }
            }
        }
    }
    private func taskCategoryControls(_ lists: [PageTaskList]) -> some View {
        let hidden = lists.filter { layout.model.hiddenTaskListIDs?.contains($0.id) == true }
        return HStack(spacing: 8) {
            Rectangle().fill(BoardPalette.border).frame(height: 1)
                .frame(maxWidth: .infinity).accessibilityHidden(true)
            if !hidden.isEmpty {
                ToolButton(symbol: "arrow.uturn.backward", help: "החזרת רשימות מוסתרות", active: false) {
                    showHiddenTaskLists = true
                }
                .boardControlFocus()
                .sheet(isPresented: $showHiddenTaskLists) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("רשימות מוסתרות").font(.headline)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(hidden) { list in
                                    Button("החזר את ״\(list.title)״") {
                                        if layout.update({ $0.setTaskListHidden(list.id, hidden: false) }) {
                                            showHiddenTaskLists = false
                                        }
                                    }.frame(minHeight: 25)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: min(CGFloat(hidden.count) * 32, 192))
                        Button("סגירה") { showHiddenTaskLists = false }.keyboardShortcut(.cancelAction)
                    }
                    .padding(16).frame(width: 315).environment(\.layoutDirection, .rightToLeft)
                }
            }
            ToolButton(symbol: "plus", help: "הוספת רשימת משימות", active: true) { newCategory = .tasks }
                .boardControlFocus()
        }.padding(.horizontal, 8)
    }

    private func canDeleteTaskList(_ list: PageTaskList) -> Bool {
        guard let snapshot = store.snapshot, !drafts.hasListDraft(list.id) else { return false }
        return edits.canDeleteList(list, snapshot: snapshot)
    }

    private func saveCategory(_ kind: NewCategory, title: String, keyword: String) -> String? {
        switch kind {
        case .tasks:
            guard let snapshot = store.snapshot else { return "רשימות המשימות עדיין לא זמינות לסנכרון." }
            return edits.addTaskList(named: title, snapshot: snapshot) ? nil : edits.error ?? "הרשימה לא נשמרה."
        case .news:
            guard !title.isEmpty, title.count <= 60, !keyword.isEmpty, keyword.count <= 120 else {
                return "יש להזין שם ומילת חיפוש קצרים."
            }
            guard !layout.model.newsTabs.contains(where: { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }) else {
                return "כבר קיימת כרטיסייה בשם הזה."
            }
            let category = NewsCategory(id: UUID().uuidString, title: title, keyword: keyword)
            guard layout.update({ $0.newsCategories = $0.newsTabs + [category] }) else {
                return "הכרטיסייה לא נשמרה."
            }
            selectNewsTab(category)
            return nil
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
                    Image(systemName:"line.3.horizontal").boardIconFont(9,weight:.medium).foregroundStyle(.secondary)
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
    func newsRatingButton(_ story: DailyNews.Story, positive: Bool) -> some View {
        let liked = positive && store.newsChoices.rating(for: story.url) == true
        let symbol = positive ? (liked ? "hand.thumbsup.fill" : "hand.thumbsup") : "hand.thumbsdown"
        let label = positive ? "אהבתי" : "לא אהבתי"
        return Button { store.rateNews(story, positive: positive) } label: {
            Image(systemName: symbol).boardIconFont(10, weight: .medium)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(liked ? boardAccent : Color.secondary)
            .boardControlFocus()
            .help(positive ? "אהבתי · הצגת עוד כתבות כאלה" : "לא אהבתי · החלפת הידיעה")
            .accessibilityLabel(label + " — " + story.visibleTitle)
            .accessibilityAddTraits(liked ? .isSelected : [])
    }
    func saveArticleButton(url: URL, title: String, source: String, section: SavedNewsSection) -> some View {
        let saved = savedNews.contains(url)
        let label = saved ? "הסרה מהשמורות" : "שמירת כתבה"
        return Button {
            savedNews.toggle(url: url, title: title, source: source, section: section)
        } label: {
            Image(systemName: saved ? "star.fill" : "star").boardIconFont(11, weight: .medium)
                .foregroundStyle(saved ? Color.yellow : Color.secondary)
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).boardControlFocus()
            .disabled(!savedNews.readable || SavedArticle.canonicalURL(url) == nil)
            .help(label).accessibilityLabel(label + " — " + title)
            .accessibilityAddTraits(saved ? .isSelected : [])
    }
    @ViewBuilder func newsLine(_ story:DailyNews.Story, prominent:Bool) -> some View {
        let expanded = openNewsDetail == story.url
        let source = story.url.host() ?? ""
        NewsDisclosure(title:story.visibleTitle,caption:story.detail,source:story.url.host() ?? "",detail:story.detail,url:story.url,
                       image:prominent ? store.sourceImage(for: story.url, proposed: story.imageURL) : nil,expanded:expanded,
                       toggle:{ openNewsDetail=expanded ? nil:story.url }) {
            if expanded {
                HStack(spacing: 2) {
                    saveArticleButton(url: story.url, title: story.visibleTitle, source: source, section: .ai)
                    newsRatingButton(story, positive: true)
                    newsRatingButton(story, positive: false)
                }
            } else {
                VStack(spacing: 0) {
                    saveArticleButton(url: story.url, title: story.visibleTitle, source: source, section: .ai)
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
    @ViewBuilder func generalNewsGroup(_ title:String,id:String,articles:[GeneralNews.Article],illustrated:Bool=false) -> some View {
        let folded=layout.model.isPaneCollapsed(id)
        SectionFoldButton(title:title,folded:folded) { layout.update { $0.togglePane(id) } }
        if !folded {
            if articles.isEmpty {
                Text("ממתינה לכותרות מהמקור").boardFont(BoardText.caption).foregroundStyle(.secondary)
            }
            ForEach(articles) { article in
                generalNewsLine(article, illustrated: illustrated)
            }
        }
    }
    private func generalNewsLine(_ article: GeneralNews.Article, illustrated: Bool) -> some View {
        let expanded = openNewsDetail == article.url
        let date = expanded ? ISO8601DateFormatter().date(from:article.publishedAt):nil
        let source = article.source + (date.map { " · " + dateText($0) } ?? "")
        return NewsDisclosure(title:article.title,caption:article.source,source:source,detail:article.summary ?? "",url:article.url,
                              image:illustrated ? store.sourceImage(for: article.url, proposed: article.imageURL) : nil,expanded:expanded,
                              toggle:{ openNewsDetail=expanded ? nil:article.url }) {
            saveArticleButton(url: article.url, title: article.title, source: article.source, section: .world)
        }.id(article.url)
    }
    private var selectedNewsTab: NewsCategory? {
        layout.model.newsTabs.first(where: { $0.id == newsTabID }) ?? layout.model.newsTabs.first
    }
    private func selectNewsTab(_ category: NewsCategory) {
        if selectedNewsTab?.id != category.id { openNewsDetail = nil }
        newsTabID = category.id
        if layout.model.isPaneCollapsed("news") { layout.update { $0.togglePane("news") } }
    }
    private func removeNewsTab(_ category: NewsCategory) {
        if selectedNewsTab?.id == category.id { openNewsDetail = nil }
        layout.update { $0.newsCategories = $0.newsTabs.filter { $0.id != category.id } }
    }
    private func newsTab(_ category: NewsCategory) -> some View {
        let selected = selectedNewsTab?.id == category.id
        return Button {
            selectNewsTab(category)
        } label: {
            Group {
                if category.id == NewsCategory.ai.id {
                    Image(systemName:"cpu").boardIconFont(13,weight:.medium).frame(width:34)
                } else if category.id == NewsCategory.world.id {
                    Image(systemName:"globe").boardIconFont(13,weight:.medium).frame(width:34)
                } else {
                    Text(rtl(category.title)).boardFont(BoardText.caption,weight:.semibold).lineLimit(1)
                        .padding(.horizontal,8).frame(maxWidth:125)
                }
            }.foregroundStyle(selected ? boardAccent:Color.secondary)
                .frame(height:27).contentShape(Rectangle())
                .background(Color.white.opacity(selected ? 0.12:0.035),in:RoundedRectangle(cornerRadius:8))
        }.buttonStyle(.plain).help(category.title).accessibilityLabel(category.title)
            .accessibilityAddTraits(selected ? .isSelected:[])
            .boardControlFocus()
            .contextMenu { Button("הסרת הכרטיסייה", role: .destructive) { removeNewsTab(category) } }
    }
    @ViewBuilder private func customNews(_ keyword: String) -> some View {
        let stories = store.newsRows.active.filter {
            store.newsChoices.rating(for: $0.url) != false &&
            ($0.visibleTitle.localizedStandardContains(keyword) || $0.detail.localizedStandardContains(keyword))
        }
        let general = (store.generalNews?.israel ?? []) + (store.generalNews?.world ?? [])
        var seen = Set(stories.map(\.url))
        let articles = general.filter {
            ($0.title.localizedStandardContains(keyword) || $0.summary?.localizedStandardContains(keyword) == true) &&
            seen.insert($0.url).inserted
        }
        if stories.isEmpty && articles.isEmpty {
            Text("אין כרגע ידיעות שמתאימות ל״\(keyword)״").boardFont(BoardText.caption).foregroundStyle(.secondary)
        }
        ForEach(stories, id: \.url) { newsLine($0, prominent: false) }
        ForEach(articles) { generalNewsLine($0, illustrated: false) }
    }
    var newsCard: some View {
        let folded=layout.model.isPaneCollapsed("news")
        let rows=store.newsRows
        return VStack(alignment:.leading,spacing:density.spacing(8,12)) {
            HStack(spacing:6) {
                SectionFoldButton(title:"חדשות",folded:folded) { layout.update { $0.togglePane("news") } }
                    .fixedSize()
                    .contextMenu { newsCategoryActions }
                ScrollView(.horizontal) {
                    HStack(spacing:6) { ForEach(layout.model.newsTabs) { newsTab($0) } }
                }.scrollIndicators(.hidden).frame(height:30)
            }
            if !folded && selectedNewsTab?.id == NewsCategory.world.id {
                generalNewsGroup("ישראל · טק ופיננסים",id:"news:israel",articles:store.generalNews?.israel ?? [],illustrated:true)
                Divider().opacity(0.55)
                generalNewsGroup("מהעולם",id:"news:world",articles:store.generalNews?.world ?? [])
            } else if !folded && selectedNewsTab?.id == NewsCategory.ai.id {
                    VStack(alignment:.leading,spacing:density.spacing(8,13)) {
                        if rows.active.isEmpty {
                            Text(store.news==nil ? "מחכה לעדכון הראשון.":"אין ידיעה משמעותית חדשה היום.").boardFont(10).foregroundStyle(.secondary)
                        }
                        ForEach(Array(rows.active.enumerated()),id:\.element.url) { index,story in
                            if store.newsChoices.rating(for: story.url) != false {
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
            } else if !folded, let keyword = selectedNewsTab?.keyword {
                customNews(keyword)
            }
        }.padding(density.spacing(11,14)).frame(maxWidth:.infinity,alignment:.leading)
            .frame(minHeight:39,alignment:.topLeading)
            .background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12)).occupiedRegion()
    }
    @ViewBuilder private var newsCategoryActions: some View {
        Button("הוספת כרטיסייה…") { newCategory = .news }
        if let selectedNewsTab {
            Button("הסרת ״\(selectedNewsTab.title)״", role: .destructive) { removeNewsTab(selectedNewsTab) }
        }
        ForEach(NewsCategory.defaults.filter { !layout.model.newsTabs.contains($0) }) { category in
            Button("החזרת ״\(category.title)״") {
                if layout.update({ $0.newsCategories = $0.newsTabs + [category] }) { selectNewsTab(category) }
            }
        }
    }
    var body: some View {
        VStack(spacing:0) {
            VStack(spacing: 6) {
                MarketTicker(quotes: store.market) {
                    CountdownButton(timer: countdown, expanded: countdownExpanded) { countdownExpanded.toggle() }
                }
                if countdownExpanded {
                    CountdownControls(timer: countdown)
                }
                WeatherLine(place: layout.model.selectedWeatherPlace)
            }.padding(.horizontal,8).padding(.top,6).occupiedRegion()
                .onKeyPress(.escape) {
                    guard countdownExpanded else { return .ignored }
                    countdownExpanded = false
                    return .handled
                }
            if !drafts.available.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if let first = drafts.available.first {
                        if drafts.available.count == 1 {
                            Button { delegate?.openSavedDraft(first) } label: {
                                Label("המשך טיוטה", systemImage: "doc.text")
                            }.buttonStyle(.plain).foregroundStyle(boardAccent).frame(minHeight: 24)
                        } else {
                            Menu("טיוטות לשחזור (\(drafts.available.count))") {
                                ForEach(drafts.available) { draft in
                                    Button(String(draft.text.prefix(90))) { delegate?.openSavedDraft(draft) }
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                 .padding(.horizontal, 10).padding(.top, 4).occupiedRegion()
            }
            ScrollViewReader { scroll in
            ScrollView(.vertical) {
                VStack(spacing:density.spacing(8,12)) {
                    if let snapshot = store.snapshot {
                        if taskSearch.isEmpty {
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
                    .background { ScrollDuringTaskDrag(active: draggedTask != nil || draggingList != nil, scrolled: taskDragScrolled) }
            }.scrollIndicators(.visible)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scrollHeight = $0 }
            .onChange(of: revealTaskDrop) { _, request in
                guard let request else { return }
                DispatchQueue.main.async {
                    let focus = TaskFocusID.row(request.pin)
                    scroll.scrollTo("list:"+request.pin.listID)
                    keyboardFocus = focus
                }
            }
            .onChange(of: keyboardFocus) { oldFocus, next in
                guard let next else { return }
                lastTaskFocus = next
                if next == .search {
                    if let oldFocus, oldFocus != .search { focusBeforeSearch = oldFocus }
                } else if case .row(let pin) = next {
                    scroll.scrollTo("list:"+pin.listID)
                } else { scroll.scrollTo(next) }
            }
            .onChange(of:taskAddRequest) { _,request in
                guard let request else { return }
                DispatchQueue.main.async { scroll.scrollTo("list:"+request.listID) }
            }
            .onChange(of:openNewsDetail) { _,url in
                guard let url else { return }
                DispatchQueue.main.async { scroll.scrollTo(url) }
            }
            }
            searchFooter
        }.environment(\.boardScale,1.0)
        .environment(\.boardDensity, density)
        .environment(\.boardTextSize, layout.model.boardTextSize)
        .environment(\.boardContentWidth, contentWidth)
        .environment(\.boardScrollHeight, scrollHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        .environment(\.taskKeyboard, TaskKeyboardNavigation(focus: $keyboardFocus, lastFocused: lastTaskFocus,
                                                            move: moveKeyboardFocus, editingSearch: !taskSearch.isEmpty))
        .onPreferenceChange(TaskFocusOrder.self) { restoreTaskFocus(visible: $0) }
        .onKeyPress(.escape) {
            guard dragMotion.source != nil else { return .ignored }
            dragMotion.cancelled = true
            taskDrop = nil
            draggedTask = nil
            return .handled
        }
        .onReceive(NotificationCenter.default.publisher(for: focusTaskSearch)) { _ in keyboardFocus = .search }
        .onReceive(NotificationCenter.default.publisher(for: addTaskShortcut)) { _ in addTaskFromKeyboard() }
        .onReceive(NotificationCenter.default.publisher(for: addTaskSibling)) { notice in
            if let request=notice.object as? TaskAddRequest,let after=request.afterID { requestSibling(listID:request.listID,afterID:after) }
        }
        .foregroundStyle(BoardPalette.text, BoardPalette.secondaryText)
        .background { BoardMaterial() }
        .clipShape(RoundedRectangle(cornerRadius: BoardPalette.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: BoardPalette.cornerRadius)
                .strokeBorder(BoardPalette.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if layout.model.edgeDockEnabled == true && !isRendering {
                ZStack(alignment: .trailing) {
                    DockEdgeHover { collapseHovered = $0 }.accessibilityHidden(true)
                    if collapseHovered {
                        EdgeArrowButton(timer: countdown, opens: false) { delegate?.collapseEdgeFromBoard() }
                            .occupiedRegion()
                    }
                }.environment(\.layoutDirection, .leftToRight)
            }
        }
        .overlayPreferenceValue(OccupiedRegionsKey.self) { regions in
            GeometryReader { proxy in
                WindowBackgroundDrag(occupied:regions.map { proxy[$0] })
            }
        }
        .environment(\.layoutDirection,.rightToLeft).multilineTextAlignment(.leading).preferredColorScheme(.dark)
        .sheet(item: $newCategory) { kind in
            CategoryNameForm(kind: kind) { title, keyword in saveCategory(kind, title: title, keyword: keyword) }
        }
        .alert("להסיר את הרשימה?", isPresented: Binding(
            get: { taskListToRemove != nil }, set: { if !$0 { taskListToRemove = nil } }),
            presenting: taskListToRemove) { list in
            Button("הסתרה מהלוח") {
                if !drafts.hasListDraft(list.id) { layout.update { $0.setTaskListHidden(list.id, hidden: true) } }
            }
            if canDeleteTaskList(list) {
                Button("מחיקה", role: .destructive) {
                    if let current = store.snapshot, !drafts.hasListDraft(list.id) {
                        if !edits.deleteTaskList(list, snapshot: current) { edits.error = "הרשימה השתנתה. יש לנסות שוב." }
                    }
                }
            }
            Button("ביטול", role: .cancel) {}
        } message: { list in
            Text(canDeleteTaskList(list)
                 ? "אפשר למחוק את ״\(list.title)״ מדף המשימות או להסתיר אותה מהלוח."
                 : "אפשר להסתיר את ״\(list.title)״ ולהחזיר אותה דרך החץ ליד הפלוס. מחיקה זמינה לרשימה ריקה שסיימה להסתנכרן, כשנותרת רשימה נוספת.")
        }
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
    private var savedNewsWindow: NSPanel?
    private var weatherSearchWindow: NSPanel?
    private var editorDraft: LocalDraft?
    private var edgePanel:NSPanel?
    private var edgeManager:EdgeWindowManager?
    private var dockDisplay:NSNumber?
    private var dockExpanded=false
    private var dockAnimation: DockTransition?
    private var dockTicker: Timer?
    private var dockAnimationID = UUID()
    private var requestedDockExpansion: Bool?
    private var receiptWriter: SnapshotWriter<[String: Any]>?
    private var minimizingNeighbor: EdgeWindowManager.Neighbor?
    private var lastDockTrust=false
    private var lastDockState="off"
    private var openedTilingSettings = false
    private var appUpdates: AppUpdates?
    private var loginItemStatus = SMAppService.Status.notRegistered
    private let windowButtons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    var dockEnabled:Bool { !previewMode && layout?.model.edgeDockEnabled==true }
    let currentBaseWidth = boardBaseWidth
    var previewMode: Bool { CommandLine.arguments.contains(where: { $0.hasPrefix("--render") || $0 == "--ui-tests" }) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read before launch callbacks update the receipt, preserving the user's last geometry.
        var previousFrame: NSRect?
        var previousDockExpansion = false
        if !previewMode,
           let data = try? Data(contentsOf:root.appendingPathComponent("interaction-receipt.json")),
           let saved = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
           let frame = saved["frame"] as? [String:Double],
           let x = frame["x"], let y = frame["y"], let w = frame["width"], let h = frame["height"],
           [x,y,w,h].allSatisfy({ $0.isFinite }), w > 0, h > 0 {
            previousFrame = NSRect(x:x,y:y,width:w,height:h)
            previousDockExpansion = (saved["edgeDockEnabled"] as? Bool) == true && (saved["dockExpanded"] as? Bool) == true
        }
        let firstLaunch: Bool
        if previewMode {
            firstLaunch = false
            layout = LayoutStore(url: root.appendingPathComponent("qa-layout.json"), background: false)
            if CommandLine.arguments.contains("--render-live-preview"), let bytes = try? Data(contentsOf:root.appendingPathComponent("layout.json")), let saved = try? JSONDecoder().decode(BoardLayout.self,from:bytes) { layout.model = saved }
            else { layout.model = BoardLayout() }
        } else {
            do {
                let installation = try loadInstalledBoardLayout(in: root)
                layout = installation.0
                firstLaunch = installation.1
                loginItemStatus = SMAppService.mainApp.status
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "לא ניתן לפתוח את תיקיית הנתונים של בצד"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                NSApp.terminate(nil)
                return
            }
        }
        countdown = CountdownStore(url: previewMode ? nil : root.appendingPathComponent("countdown.json"))
        store = BoardStore()
        if CommandLine.arguments.contains("--render-live-preview") {
            for filename in ["local-edit-outbox.json","edit-acknowledgements.json"] {
                if let bytes=try? Data(contentsOf:root.appendingPathComponent(filename)) { try? bytes.write(to:root.appendingPathComponent("qa-"+filename),options:.atomic) }
            }
        }
        edits = LocalEditStore(outboxURL:root.appendingPathComponent(previewMode ? "qa-local-edit-outbox.json":"local-edit-outbox.json"),acknowledgementURL:root.appendingPathComponent(previewMode ? "qa-edit-acknowledgements.json":"edit-acknowledgements.json"))
        drafts = DraftStore(url: root.appendingPathComponent(previewMode ? "qa-drafts.json" : "drafts.json"),
                            submitted: Set(edits.outbox.edits.map(\.id)))
        if !previewMode {
            store.watchTaskPreferences(in: layout, drafts: drafts) { [weak self] in
                self?.window?.isKeyWindow == true
            }
        }
        edits.undo = boardUndo
        edits.currentSnapshot = { [weak store] in store?.snapshot }
        layout.undo = boardUndo
        store.undo = boardUndo
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:currentBaseWidth,height:boardBaseHeight),styleMask:[.titled,.resizable,.closable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        window.title = appDisplayName; window.appearance = NSAppearance(named:.darkAqua)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.acceptsMouseMovedEvents = true
        window.contentView = BoardHostingView(rootView:CompactBoard(countdown:countdown,store:store,layout:layout,savedNews:store.savedNews,edits:edits)
            .environmentObject(edits).environmentObject(drafts).environmentObject(boardUndo))
        NotificationCenter.default.addObserver(self, selector: #selector(applyEditorDirection(_:)),
                                               name: NSControl.textDidBeginEditingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applyEditorDirection(_:)),
                                               name: NSText.didBeginEditingNotification, object: nil)
        for button in windowButtons { window.standardWindowButton(button)?.isHidden = true }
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
        appMenu.addItem(NSMenuItem(title:"Quit \(appDisplayName)",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"))
        let editItem=NSMenuItem();let editMenu=NSMenu(title:"Edit");editItem.submenu=editMenu;mainMenu.addItem(editItem)
        let undoItem = NSMenuItem(title:"ביטול פעולה",action:#selector(undoLatest),keyEquivalent:"z")
        undoItem.target = self
        editMenu.addItem(undoItem)
        let redoItem = NSMenuItem(title: "ביצוע חוזר", action: #selector(redoLatest), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = self
        editMenu.addItem(redoItem)
        let controlUndo = NSMenuItem(title: "ביטול פעולה", action: #selector(undoWithControl), keyEquivalent: "z")
        controlUndo.keyEquivalentModifierMask = [.control]
        controlUndo.target = self
        controlUndo.allowsKeyEquivalentWhenHidden = true
        controlUndo.isHidden = true
        editMenu.addItem(controlUndo)
        let searchItem = NSMenuItem(title:"חיפוש במשימות",action:#selector(focusSearch),keyEquivalent:"f")
        searchItem.target = self
        editMenu.addItem(searchItem)
        let addItem = NSMenuItem(title:"הוספת משימה",action:#selector(addTaskFromMenu),keyEquivalent:"n")
        addItem.target = self
        editMenu.addItem(addItem)
        let preferences = NSMenuItem(title:"Settings…",action:#selector(openKeyboardSettings),keyEquivalent:",")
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
            showEdge(expanded:firstLaunch || previousDockExpansion,fitNeighbor:false)
            refreshEdgeManager()
            NotificationCenter.default.addObserver(self,selector:#selector(screenGeometryChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        } else { showBoard() }
        if !previewMode {
            appUpdates = try? AppUpdates(directory: root.appendingPathComponent("Updates", isDirectory: true)) { [weak self] in
                guard let self else { return false }
                return !self.drafts.hasOpenEditor && !self.store.assetEdits.hasOpenEditor
            }
        }
        if CommandLine.arguments.contains("--render-preview") || CommandLine.arguments.contains("--render-live-preview") {
            DispatchQueue.main.asyncAfter(deadline:.now()+1.0) { [weak self] in self?.capture("preview-compact.png"); NSApp.terminate(nil) }
        }
        if CommandLine.arguments.contains("--render-suite") { renderSuite() }
        if CommandLine.arguments.contains("--render-group-suite") { renderGroupSuite() }
        if CommandLine.arguments.contains("--ui-tests") { runUITests() }
    }
    @objc private func undoLatest() { applyUndo(redo: false) }
    @objc private func redoLatest() { applyUndo(redo: true) }
    @objc private func undoWithControl() {
        guard NSApp.keyWindow === window, !(window.firstResponder is NSTextView) else { return }
        boardUndo.perform()
    }

    private func applyUndo(redo: Bool) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable {
            if redo, editor.undoManager?.canRedo == true { editor.undoManager?.redo(); return }
            if !redo, editor.undoManager?.canUndo == true { editor.undoManager?.undo(); return }
            if editor.isFieldEditor || !editor.string.isEmpty || editor.hasMarkedText() { return }
        }
        boardUndo.perform(redo: redo)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard window != nil, hasUnwrittenChanges else { return .terminateNow }
        edits.flush()
        store.assetEdits.flush()
        drafts.retry()
        layout.retry()
        store.savedNews.retry()
        receiptWriter?.retry()
        let deadline = Date().addingTimeInterval(3)
        finishQuitting(sender, before: deadline)
        return .terminateLater
    }

    private var hasUnwrittenChanges: Bool {
        edits.hasUnwrittenEdits || drafts.hasUnwrittenDrafts || layout.hasUnwrittenLayout ||
        store.hasUnwrittenNewsChoices || store.savedNews.hasUnwrittenChanges || store.assetEdits.hasUnwrittenChanges ||
        receiptWriter?.hasWork == true
    }

    private func finishQuitting(_ sender: NSApplication, before deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self else { sender.reply(toApplicationShouldTerminate: false); return }
            if !self.hasUnwrittenChanges { sender.reply(toApplicationShouldTerminate: true) }
            else if Date() >= deadline { sender.reply(toApplicationShouldTerminate: false) }
            else { self.finishQuitting(sender, before: deadline) }
        }
    }

    @objc private func focusSearch() {
        if !window.isVisible { showBoard() }
        NotificationCenter.default.post(name: focusTaskSearch, object: nil)
    }
    @objc private func applyEditorDirection(_ notification: Notification) {
        let field = notification.object as? NSControl
        let editor = (notification.userInfo?["NSFieldEditor"] as? NSTextView)
            ?? (field?.currentEditor() as? NSTextView) ?? (notification.object as? NSTextView)
        guard let editor, let owner = editor.window,
              owner === window || owner.sheetParent === window || owner === weatherSearchWindow || owner === editorWindow else { return }
        let alignment = editor.alignment == .center ? NSTextAlignment.center : .right
        if field != nil {
            editor.useBoardWritingDirection(alignment: alignment)
        } else if !editor.isFieldEditor {
            DispatchQueue.main.async { [weak editor] in editor?.useBoardWritingDirection(alignment: alignment) }
        }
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
    @objc private func retryLocalSave() {
        edits.flush()
        layout.retry()
        drafts.retry()
    }
    @objc private func keepLocalTaskPreferences() {
        layout.chooseSharedPreferences(keepLocal: true, snapshot: store.snapshot, editing: drafts.hasUnfinishedEditing)
    }
    @objc private func acceptSharedTaskPreferences() {
        layout.chooseSharedPreferences(keepLocal: false, snapshot: store.snapshot, editing: drafts.hasUnfinishedEditing)
    }
    private func savingStatusMenu() -> NSMenu? {
        let menu = NSMenu(title: "מצב שמירה וסנכרון")
        menu.autoenablesItems = false

        func addStatus(_ title: String, action: Selector? = nil, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = action != nil && enabled
            menu.addItem(item)
        }

        if let notice = layout.sharedPreferenceNotice {
            addStatus(notice)
            if layout.hasSharedPreferenceConflicts {
                let canResolve = !drafts.hasUnfinishedEditing
                addStatus("שתף את ההעדפות שלי", action: #selector(keepLocalTaskPreferences), enabled: canResolve)
                addStatus("קבל את ההעדפות המשותפות", action: #selector(acceptSharedTaskPreferences), enabled: canResolve)
            }
        }
        if edits.writeFailed || layout.writeFailed {
            addStatus("השמירה המקומית ממתינה לניסיון נוסף")
        }
        if drafts.writeFailed {
            addStatus("שמירת טיוטות במק אינה זמינה כרגע")
        }
        if edits.writeFailed || layout.writeFailed || drafts.writeFailed {
            addStatus("נסה שוב", action: #selector(retryLocalSave))
        }
        if let failure = boardUndo.failure {
            addStatus(failure)
        }
        return menu.items.isEmpty ? nil : menu
    }
    @objc private func compactDensity() { layout.update { $0.density = .compact } }
    @objc private func spaciousDensity() { layout.update { $0.density = .spacious } }
    @objc private func setBoardTextSize(_ item: NSMenuItem) {
        guard let size = BoardTextSize(rawValue: item.tag) else { return }
        layout.update { $0.textPointSize = size == .regular ? nil : size.rawValue }
        recordInteraction("text-size")
    }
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
        let size = EdgeGeometry.buttonSize
        let edge = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        edge.title = "כפתור הווידג׳ט"
        edge.isReleasedWhenClosed = false
        edge.hidesOnDeactivate = false
        edge.isFloatingPanel = true
        edge.level = .floating
        edge.isOpaque = false
        edge.backgroundColor = .clear
        edge.hasShadow = false
        edge.isMovable = false
        edge.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        edge.contentView = NSHostingView(rootView: EdgeArrowButton(timer: countdown, opens: true) { [weak self] in
            self?.openEdgeFromTab()
        }.ignoresSafeArea())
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
    func animateEdge(expanded: Bool) {
        guard dockEnabled, expanded != (requestedDockExpansion ?? dockExpanded),
              let full = dockFrames(expanded: true), let destination = dockFrames(expanded: expanded) else { return }
        let id = UUID()
        dockAnimationID = id
        dockTicker?.invalidate()
        requestedDockExpansion = expanded
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate {
            let transition: DockTransition
            if let existing = dockAnimation {
                transition = existing
            } else {
                transition = DockTransition(frame: full.dock, snapshot: dockSnapshot(frame: full.dock),
                                            collapse: dockExpanded ? 0 : 1, reverseOpens: !expanded)
                transition.panel.contentView = NSHostingView(rootView: DockSlideView(transition: transition, countdown: countdown) { [weak self] in
                    guard let self, let requested = self.requestedDockExpansion else { return }
                    self.animateEdge(expanded: !requested)
                })
                dockAnimation = transition
                transition.panel.orderFrontRegardless()
                window.orderOut(nil)
                edgePanel?.orderOut(nil)
            }
            transition.reverseOpens = !expanded
            let start = transition.collapse
            let end: CGFloat = expanded ? 0 : 1
            let duration = max(0.1, EdgeGeometry.animationDuration * abs(Double(end - start)))
            let started = ProcessInfo.processInfo.systemUptime
            let ticker = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak transition] tick in
                MainActor.assumeIsolated {
                    guard let self, let transition, self.dockAnimationID == id else { tick.invalidate(); return }
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    let progress = elapsed / duration
                    transition.collapse = start + (end - start) * EdgeGeometry.eased(CGFloat(progress))
                    if progress >= 1 { self.finishDockAnimation(expanded: expanded) }
                }
            }
            dockTicker = ticker
            RunLoop.main.add(ticker, forMode: .common)
        }
        if let manager = edgeManager, let screen = dockScreen(), let top = NSScreen.screens.first?.frame.maxY {
            let frames = (EdgeGeometry.axRect(destination.left, primaryTop: top), EdgeGeometry.axRect(screen.frame, primaryTop: top))
            manager.withNeighbor { [weak self, weak manager] neighbor in
                guard self?.dockAnimationID == id else { return }
                manager?.fitCaptured(neighbor, frames: frames, animated: animate)
            }
        }
        if !animate { finishDockAnimation(expanded: expanded) }
    }

    private func dockSnapshot(frame: CGRect) -> NSImage? {
        if window.frame != frame { window.setFrame(frame, display: false) }
        guard let view = window.contentView, !view.bounds.isEmpty else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    private func finishDockAnimation(expanded: Bool) {
        dockTicker?.invalidate()
        dockTicker = nil
        let animation = dockAnimation
        dockAnimation = nil
        requestedDockExpansion = nil
        applyEdge(expanded: expanded, neighbor: nil)
        animation?.dismiss()
    }

    @objc func openEdgeFromTab() { animateEdge(expanded:true) }
    func collapseEdgeFromBoard() { animateEdge(expanded:false) }
    @objc func screenGeometryChanged() {
        guard dockEnabled else { return }
        if let requestedDockExpansion {
            dockAnimationID = UUID()
            finishDockAnimation(expanded: requestedDockExpansion)
        } else {
            showEdge(expanded: dockExpanded, fitNeighbor: false)
        }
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
        panel.contentView=NSHostingView(rootView:EditLinePopover(draft:draft,layout:layout,initialText:session.text,restored:restored,save:{ [weak self] text in
            guard let self else { return false }
            let saved=self.edits.saveDraft(draft,columnID:session.columnID,text:text,editID:session.id)
            if saved {
                if let snapshot = self.store.snapshot {
                    self.layout.placeNewTask(draft, in: self.edits.lists(snapshot.taskLists ?? [], revision: snapshot.revision))
                }
                self.drafts.finishSubmitted(session, journal: self.edits)
                self.closeEditor(discard: true)
            }
            return saved
        },cancel:{ [weak self] in self?.closeEditor(discard: true) },draftChanged:{ [weak self] text in
            self?.drafts.update(session, text: text)
        },nextTask:draft.target == "pageTask" ? {
            if let listID=draft.listID {
                NotificationCenter.default.post(name:addTaskSibling,object:TaskAddRequest(listID:listID,afterID:draft.row.id))
            }
        } : nil, deleteCleared: { [weak self] in
            guard let self, self.edits.deleteClearedTask(draft, editID: session.id) else { return false }
            self.drafts.finishSubmitted(session, journal: self.edits)
            self.closeEditor(discard: true)
            return true
        }))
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
    @objc func toggleBoard() { if dockEnabled { animateEdge(expanded:!(requestedDockExpansion ?? dockExpanded));return }; if window.isVisible { window.orderOut(nil) } else { showBoard() }; recordInteraction("toggle") }
    @objc private func minimizeBoard() {
        if dockEnabled { collapseEdgeFromBoard() }
        else { window.performMiniaturize(nil) }
    }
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
    @objc func statusItemPressed(_ sender:Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp { showSettings() }
        else { toggleBoard() }
    }
    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        let before = service.status
        do {
            if before == .enabled || before == .requiresApproval {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            loginItemStatus = service.status
            if loginItemStatus == before {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Couldn’t change Launch at Startup"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
        loginItemStatus = service.status
        recordInteraction("login-item")
    }
    @objc private func showLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
    @objc private func showWeatherSearch() {
        if let panel = weatherSearchWindow, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 375, height: 285),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "אזור מזג אוויר"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: WeatherPlaceSearch(current: layout.model.selectedWeatherPlace) { [weak self, weak panel] place in
            if self?.layout.update({ $0.weatherPlace = place }) == true { panel?.close() }
        } close: { [weak panel] in
            panel?.close()
        })
        panel.center()
        weatherSearchWindow = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
    @objc private func showSavedNews() {
        if savedNewsWindow == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 390),
                                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            panel.title = "כתבות שמורות"
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .none
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.contentView = NSHostingView(rootView: SavedNewsPanel(saved: store.savedNews, layout: layout) { [weak panel] in
                panel?.close()
            })
            panel.center()
            savedNewsWindow = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        savedNewsWindow?.makeKeyAndOrderFront(nil)
    }
    func settingsMenu() -> NSMenu {
        let menu = NSMenu(title: "Settings")
        menu.autoenablesItems = false
        func add(_ title: String, _ selector: Selector, _ state: NSControl.StateValue = .off) {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            entry.target = self
            entry.state = state
            menu.addItem(entry)
        }
        add("Saved Articles", #selector(showSavedNews))
        if let appUpdates {
            menu.addItem(appUpdates.menuItem())
        } else {
            let update = NSMenuItem(title: "Update", action: nil, keyEquivalent: "")
            update.isEnabled = false
            menu.addItem(update)
        }
        add("Weather Location…", #selector(showWeatherSearch))
        if !previewMode {
            loginItemStatus = SMAppService.mainApp.status
            let state: NSControl.StateValue
            switch loginItemStatus {
            case .enabled: state = .on
            case .requiresApproval: state = .mixed
            default: state = .off
            }
            add("Launch at Startup", #selector(toggleLoginItem), state)
            if loginItemStatus == .requiresApproval {
                add("Open Login Items Settings…", #selector(showLoginItemsSettings))
            }
        }
        if dockEnabled && layout.model.automaticTiling == true && !lastDockTrust {
            add("Open Accessibility Settings…", #selector(requestTilingPermission))
        }
        add("Always on Top", #selector(togglePin), layout.model.pinned ? .on : .off)
        menu.addItem(.separator())
        let density = layout.model.density ?? .compact
        add("Compact Density", #selector(compactDensity), density == .compact ? .on : .off)
        add("Spacious Density", #selector(spaciousDensity), density == .spacious ? .on : .off)
        menu.addItem(.separator())
        let textSizeItem = NSMenuItem(title: "Text Size", action: nil, keyEquivalent: "")
        let textSizeMenu = NSMenu(title: textSizeItem.title)
        for size in BoardTextSize.allCases {
            let option = NSMenuItem(title: "\(size.title) · \(size.rawValue) pt", action: #selector(setBoardTextSize(_:)), keyEquivalent: "")
            option.tag = size.rawValue
            option.target = self
            option.state = layout.model.boardTextSize == size ? .on : .off
            textSizeMenu.addItem(option)
        }
        textSizeItem.submenu = textSizeMenu
        menu.addItem(textSizeItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit \(appDisplayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }
    func showFooterSettings() {
        recordInteraction("footer-settings")
        showFooterMenu(settingsMenu())
    }
    func showFooterSavingStatus() {
        if let menu = savingStatusMenu() { showFooterMenu(menu) }
    }
    private func showFooterMenu(_ menu: NSMenu) {
        guard let view = window?.contentView else { return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        menu.popUp(positioning: nil, at: point, in: view)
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
        verified["windowButtonsHidden"] = windowButtons.allSatisfy { window.standardWindowButton($0)?.isHidden != false }
        verified["translucentWindow"] = !window.isOpaque
        verified["textPointSize"] = layout.model.boardTextSize.rawValue
        verified["windowLevel"] = window.level.rawValue
        verified["loginItemEnabled"] = loginItemStatus == .enabled
        verified["loginItemNeedsApproval"] = loginItemStatus == .requiresApproval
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
        if receiptWriter == nil {
            let url = root.appendingPathComponent(previewMode ? "qa-interaction-receipt.json" : "interaction-receipt.json")
            receiptWriter = SnapshotWriter(label: "batsad.window-receipt", background: true) { value in
                try JSONSerialization.data(withJSONObject: value, options: .sortedKeys).write(to: url, options: .atomic)
            }
        }
        receiptWriter?.submit(verified) { _ in }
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
        recordInteraction("resize-ended")
    }
    func windowDidResize(_ notification: Notification) { if !window.inLiveResize { recordInteraction("resize") } }
    func windowDidMove(_ notification: Notification) { recordInteraction("move") }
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
            let menuItems = self.settingsMenu().items.filter { !$0.isSeparatorItem }
            precondition(menuItems.map(\.title) == ["Saved Articles", "Update", "Weather Location…", "Always on Top",
                                                     "Compact Density", "Spacious Density", "Text Size", "Quit Batsad"])
            precondition(menuItems.first(where: { $0.title == "Update" })?.submenu == nil)
            precondition(menuItems.first(where: { $0.title == "Text Size" })?.submenu?.items.map(\.title) ==
                         ["Small · 12 pt", "Regular · 14 pt", "Large · 16 pt", "Extra Large · 18 pt"])
            let initial = self.layout.model.pinned; self.togglePin(); assert(self.layout.model.pinned != initial); self.togglePin()
            for scale:CGFloat in [0.88,1,1.55] { self.setScale(scale); assert(abs(self.window.frame.width-self.currentBaseWidth*scale)<2); assert(abs(self.window.frame.height-boardBaseHeight*scale)<2) }
            let disk = try! Data(contentsOf:self.layout.url); let restored = try! JSONDecoder().decode(BoardLayout.self,from:disk); assert(restored == self.layout.model)
            print("PASS interface tests: show/hide round-trip, settings content, pin toggle, min/default/max sizing, layout persistence")
            NSApp.terminate(nil)
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool) -> Bool { showBoard(); return true }
}
if CommandLine.arguments.dropFirst().first == "--apply-batsad-update" {
    let args = CommandLine.arguments
    guard args.count == 5, let parent = Int32(args[2]), parent > 1 else { exit(2) }
    Task { @MainActor in
        await AppUpdateInstaller.run(parent: parent, packageURL: URL(fileURLWithPath: args[3]), identity: args[4],
                                     directory: root.appendingPathComponent("Updates", isDirectory: true))
        exit(0)
    }
    RunLoop.main.run()
} else if CommandLine.arguments.contains("--interaction-tests") {
    MainActor.assumeIsolated { do { try runInteractionTests() } catch { fputs("FAIL \(error)\n", stderr); exit(1) } }
} else if CommandLine.arguments.contains("--asset-tests") {
    MainActor.assumeIsolated { do { try runNotionAssetTests() } catch { fputs("FAIL \(error)\n",stderr); exit(1) } }
} else if CommandLine.arguments.contains("--countdown-tests") {
    MainActor.assumeIsolated { runCountdownTests() }
} else if CommandLine.arguments.contains("--dock-tests") {
    runDockTests()
} else if CommandLine.arguments.contains("--news-tests") {
    runNewsTests()
} else if CommandLine.arguments.contains("--saved-news-tests") {
    do { try runSavedNewsTests() }
    catch { fputs("FAIL \(error)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--edit-tests") {
    MainActor.assumeIsolated { do { try runEditTests() } catch { fputs("FAIL \(error)\n",stderr); exit(1) } }
} else if CommandLine.arguments.contains("--task-preferences-tests") {
    MainActor.assumeIsolated { do { try runSharedPreferenceTests() } catch { fputs("FAIL \(error)\n",stderr);exit(1) } }
} else if CommandLine.arguments.contains("--layout-tests") {
    do { try runLayoutTests() } catch { fputs("FAIL \(error)\n",stderr); exit(1) }
} else if let option = CommandLine.arguments.firstIndex(of: "--install-test") {
    guard CommandLine.arguments.indices.contains(option + 1) else {
        fputs("Usage: dot-progress --install-test /path/to/synthetic-status.json\n", stderr)
        exit(2)
    }
    let sample = URL(fileURLWithPath: CommandLine.arguments[option + 1])
    MainActor.assumeIsolated {
        do { try runCleanInstallTest(sample: sample) }
        catch { fputs("FAIL \(error)\n", stderr); exit(1) }
    }
} else if CommandLine.arguments.contains("--self-test") {
    do { let data = try Data(contentsOf:statusURL); let snapshot = try decodeSnapshot(data); print("PASS schema=\(snapshot.schemaVersion) revision=\(snapshot.revision) columns=\(snapshot.columns.count)") }
    catch { fputs("FAIL \(error)\n",stderr); exit(1) }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared; app.setActivationPolicy(isRendering ? .accessory:.regular); app.appearance = NSAppearance(named:.darkAqua)
        let delegate = AppDelegate(); app.delegate = delegate; app.run()
    }
}
