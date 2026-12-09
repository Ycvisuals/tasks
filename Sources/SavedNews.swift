import AppKit
import CryptoKit
import SwiftUI

enum SavedNewsSection: String, Codable {
    case ai = "AI"
    case world = "ישראל והעולם"
}

struct SavedArticle: Codable, Equatable, Identifiable {
    let id: String
    let url: URL
    let title: String
    let source: String
    let section: SavedNewsSection
    let savedAt: Date
    let active: Bool
    let changeID: UUID

    static func canonicalURL(_ input: URL) -> URL? {
        guard var components = URLComponents(url: input, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        components.fragment = nil
        guard let url = components.url, url.absoluteString.utf8.count <= 1800 else { return nil }
        return url
    }

    static func id(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct SavedNewsJournal: Codable, Equatable {
    var schemaVersion = 1
    var entries: [String: SavedArticle] = [:]

    var valid: Bool {
        schemaVersion == 1 && entries.allSatisfy { key, article in
            key == article.id && article.id == SavedArticle.id(for: article.url) &&
            SavedArticle.canonicalURL(article.url) == article.url && !article.title.isEmpty
        }
    }

    mutating func toggle(url input: URL, title: String, source: String, section: SavedNewsSection, now: Date = Date()) -> Bool {
        let headline = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = SavedArticle.canonicalURL(input), !headline.isEmpty else { return false }
        let id = SavedArticle.id(for: url)
        let previous = entries[id]
        let active = previous?.active != true
        entries[id] = SavedArticle(id: id, url: url, title: String(headline.prefix(320)),
                                   source: String(source.prefix(120)), section: section,
                                   savedAt: active ? now : (previous?.savedAt ?? now),
                                   active: active, changeID: UUID())
        return true
    }
}

struct SavedNewsReceipt: Codable, Equatable {
    struct Confirmation: Codable, Equatable {
        let changeID: UUID
        let active: Bool
    }
    let schemaVersion: Int
    let confirmations: [String: Confirmation]

    func confirms(_ article: SavedArticle) -> Bool {
        schemaVersion == 1 && confirmations[article.id] == Confirmation(changeID: article.changeID, active: article.active)
    }
}

@MainActor
final class SavedNewsStore: ObservableObject {
    @Published private(set) var journal = SavedNewsJournal()
    @Published private(set) var receipt: SavedNewsReceipt?
    @Published private(set) var writeFailed = false
    private(set) var readable = true
    let notionURL: URL?
    private let writer: SnapshotWriter<SavedNewsJournal>

    init(directory: URL, preview: Bool) {
        let file = directory.appendingPathComponent(preview ? "qa-saved-news.json" : "saved-news.json")
        writer = SnapshotWriter(label: "batsad.saved-news", background: !preview) { journal in
            try editEncoder().encode(journal).write(to: file, options: .atomic)
        }
        if !preview,
           let data = try? Data(contentsOf: directory.appendingPathComponent("saved-news-notion.json")),
           let config = try? JSONDecoder().decode(NotionLocation.self, from: data),
           config.schemaVersion == 1, config.url.scheme == "https",
           ["app.notion.com", "www.notion.so", "notion.so"].contains(config.url.host ?? ""),
           config.url.user == nil, config.url.password == nil {
            notionURL = config.url
        } else { notionURL = nil }
        if FileManager.default.fileExists(atPath: file.path) {
            if let data = try? Data(contentsOf: file),
               let saved = try? editDecoder().decode(SavedNewsJournal.self, from: data), saved.valid {
                journal = saved
            } else {
                readable = false
            }
        }
    }

    private struct NotionLocation: Decodable {
        let schemaVersion: Int
        let url: URL
    }

    var hasUnwrittenChanges: Bool { writer.hasWork }
    func retry() { writer.retry() }

    var articles: [SavedArticle] {
        journal.entries.values.filter(\.active).sorted { ($0.savedAt, $0.id) > ($1.savedAt, $1.id) }
    }

    func contains(_ input: URL) -> Bool {
        guard let url = SavedArticle.canonicalURL(input) else { return false }
        return journal.entries[SavedArticle.id(for: url)]?.active == true
    }

    func toggle(url: URL, title: String, source: String, section: SavedNewsSection) {
        var next = journal
        guard readable, next.toggle(url: url, title: title, source: source, section: section) else { return }
        journal = next
        writer.submit(next) { [weak self] saved in self?.writeFailed = !saved }
    }

    func accept(_ receipt: SavedNewsReceipt) {
        if receipt.schemaVersion == 1 && receipt != self.receipt { self.receipt = receipt }
    }
}

struct SavedNewsPanel: View {
    @ObservedObject var saved: SavedNewsStore
    @ObservedObject var layout: LayoutStore
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let url = saved.notionURL {
                    Link("פתיחה ב־Notion", destination: url).boardFont(BoardText.caption, weight: .semibold)
                }
                Spacer(minLength: 0)
                Button("סגירה", action: close).keyboardShortcut(.cancelAction).boardFont(BoardText.caption)
            }
            if !saved.readable || saved.writeFailed {
                Text(saved.readable ? "השמירה המקומית ממתינה לניסיון נוסף" : "לא ניתן לקרוא את הכתבות השמורות")
                    .boardFont(BoardText.caption).foregroundStyle(.orange)
            }
            if saved.articles.isEmpty {
                Text("כתבות שסומנו בכוכב יופיעו כאן").boardFont(BoardText.body).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(saved.articles) { article in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Link(destination: article.url) {
                                        Text(rtl(article.title)).boardFont(BoardText.body, weight: .semibold)
                                            .foregroundStyle(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Text(rtl("\(article.section.rawValue) · \(article.source)"))
                                        .boardFont(BoardText.caption).foregroundStyle(.secondary)
                                    if saved.receipt?.confirms(article) != true {
                                        Text(saved.notionURL == nil ? "ממתינה לחיבור ל־Notion" : "ממתינה לסנכרון עם Notion")
                                            .boardFont(BoardText.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                Button {
                                    saved.toggle(url: article.url, title: article.title, source: article.source, section: article.section)
                                } label: {
                                    Image(systemName: "star.fill").boardIconFont(13).foregroundStyle(.yellow)
                                        .frame(width: 30, height: 30).contentShape(Rectangle())
                                }.buttonStyle(.plain).help("הסרה מהשמורות")
                                    .accessibilityLabel("הסרה מהשמורות — " + article.title)
                            }.padding(9).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.padding(14)
            .frame(minWidth: 300, maxWidth: .infinity, minHeight: 220, maxHeight: .infinity, alignment: .topLeading)
            .foregroundStyle(BoardPalette.text, BoardPalette.secondaryText)
            .background { BoardMaterial().ignoresSafeArea() }
            .tint(boardAccent)
            .environment(\.boardTextSize, layout.model.boardTextSize)
            .environment(\.layoutDirection, .rightToLeft)
            .preferredColorScheme(.dark)
    }
}

func runSavedNewsTests() throws {
    let url = URL(string: "https://example.com/story?id=4#title")!
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var journal = SavedNewsJournal()
    precondition(journal.toggle(url: url, title: "כותרת", source: "מקור", section: .ai, now: date))
    let article = journal.entries.values.first!
    precondition(article.active && article.url.fragment == nil && article.url.query == "id=4")
    let old = SavedNewsReceipt(schemaVersion: 1, confirmations: [article.id: .init(changeID: article.changeID, active: true)])
    precondition(old.confirms(article))
    precondition(journal.toggle(url: article.url, title: article.title, source: article.source, section: .ai, now: date))
    let restored = try editDecoder().decode(SavedNewsJournal.self, from: editEncoder().encode(journal))
    precondition(restored.valid && restored.entries.count == 1 && restored.entries[article.id]?.active == false)
    precondition(!old.confirms(restored.entries[article.id]!))
    precondition(!journal.toggle(url: URL(string: "https://user:pass@example.com/story")!, title: "כותרת", source: "מקור", section: .ai))
    print("PASS saved news: canonical identity, toggle, persistence, and stale receipt protection")
}
