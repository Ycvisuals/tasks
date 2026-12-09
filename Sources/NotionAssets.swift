import SwiftUI

private let assetGroupCoordinates = "notion-asset-groups"

struct NotionAssets: Codable {
    struct Asset: Codable, Identifiable {
        let id: UUID
        let url: URL
        let name: String
        let status: String
        let price: String
        let transaction: String
        let nextStep: String
        let statusSource: String?
        let notesSource: String?
        let notes: String?
        let rawFields: [String: String]?
        let createdDisplay: String?

        var archived: Bool { NotionAssets.displayText(status) == "ארכיון" }
        var title: String { displayTitle(name) }

        func displayTitle(_ text: String, category: String? = nil) -> String {
            let cleaned = NotionAssets.displayText(text).replacingOccurrences(of: "\\|", with: "|")
            let parts = cleaned.components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !(NotionAssets.transactionTypes.contains(category ?? transaction) && NotionAssets.transactionTypes.contains($0)) }
            return parts.isEmpty ? "נכס ללא שם" : parts.joined(separator: " | ")
        }
        func displayStatus(_ text: String, category: String? = nil) -> String {
            let cleaned = NotionAssets.displayText(text)
            guard NotionAssets.transactionTypes.contains(category ?? transaction) else { return cleaned }
            return cleaned.replacingOccurrences(of: #"(?:^|\s+)(?:למכירה ולהשכרה|למכירה|להשכרה)\s*[;,.]?\s*$"#,
                                                with: "", options: .regularExpression)
        }

        func source(for field: NotionAssetEdit.Operation) -> String? {
            if let value = rawFields?[field.field.rawValue] { return value }
            switch field.field {
            case .notes: return notesSource
            case .status: return statusSource
            case .transaction: return transaction
            default: return nil
            }
        }

        func text(for field: NotionAssetEdit.Operation) -> String {
            switch field {
            case .title: NotionAssets.displayText(name).replacingOccurrences(of: "\\|", with: "|")
            case .transaction: transaction
            case .owner: NotionAssets.displayText(rawFields?[field.rawValue] ?? "")
            case .status, .archive: NotionAssets.displayText(status)
            case .price: NotionAssets.displayText(price)
            case .nextStep: NotionAssets.displayText(nextStep)
            case .notes: notes ?? ""
            case .publicationCount, .date, .approvedCopy, .approvedPhotos, .publicationLog, .publicationPlan, .photos:
                rawFields?[field.rawValue] ?? ""
            }
        }
    }

    let schemaVersion: Int
    let sourceURL: URL
    let observedAt: String
    let items: [Asset]
    static let transactionTypes = ["למכירה", "להשכרה", "למכירה ולהשכרה"]

    static func displayText(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\?</?(?:br|p|div)\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\\?</?(?:b|strong|i|em|u|s|span|small|mark|code)(?:\s+[^<>]*)?\s*/?>"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func titleWithHaifa(_ title: String) -> String {
        var parts = displayText(title).replacingOccurrences(of: "\\|", with: "|")
            .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = parts.first, !first.isEmpty else { return "" }
        if first.range(of: #",\s*חיפה$"#, options: .regularExpression) == nil { parts[0] += ", חיפה" }
        return parts.joined(separator: " | ")
    }

    static func displayPrice(_ raw: String) -> String {
        let english = Locale(identifier: "en_US_POSIX")
        let formatter = NumberFormatter()
        formatter.locale = english
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.maximumFractionDigits = 2
        return displayText(raw).split(whereSeparator: \.isNewline).map { line in
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let plain = value.replacingOccurrences(of: #"^₪\s*|\s*₪$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: ",", with: "")
            let millions = plain.range(of: #"\s+(?:מ[׳'’]|מיליון)$"#, options: .regularExpression)
            let digits = millions.map { String(plain[..<$0.lowerBound]) } ?? plain
            guard digits.range(of: #"^\d+(?:\.\d+)?$"#, options: .regularExpression) != nil,
                  let number = Decimal(string: digits, locale: english) else { return value }
            let amount = millions == nil ? number : number * Decimal(1_000_000)
            return formatter.string(from: NSDecimalNumber(decimal: amount)) ?? value
        }.joined(separator: " / ")
    }

    static func assetHeading(title: String, price: String) -> String {
        let amount = displayPrice(price)
        return amount.isEmpty ? title : title + " | \u{2066}" + amount + "\u{2069}"
    }

    static func validReference(_ raw: String, field: NotionAssetEdit.Operation, base: Set<String>) -> Bool {
        if field == .photos && base.contains(raw) { return true }
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, !raw.contains("\\"),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        if field == .publicationLog || field == .publicationPlan { return isNotionPage(url) }
        return url.scheme == "https" || (field != .photos && url.scheme == "http")
    }

    static func validDateRange(_ value: String) -> Bool {
        let parts = value.components(separatedBy: "\n")
        guard (1...2).contains(parts.count), Set(parts.map { $0.contains("T") }).count == 1 else { return false }
        let full = ISO8601DateFormatter()
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)
        return parts.allSatisfy { raw in
            if raw.contains("T") { return full.date(from: raw) != nil || fractional.date(from: raw) != nil }
            guard raw.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  let date = day.date(from: raw) else { return false }
            return day.string(from: date) == raw
        }
    }

    var observedDate: Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: observedAt) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: observedAt)
    }

    static func decode(_ data: Data) throws -> NotionAssets {
        let snapshot = try JSONDecoder().decode(Self.self, from: data)
        guard snapshot.schemaVersion == 1, snapshot.observedDate != nil,
              snapshot.items.count <= 5000, isNotionPage(snapshot.sourceURL),
              Set(snapshot.items.map(\.id)).count == snapshot.items.count,
              snapshot.items.allSatisfy({ isNotionPage($0.url) && pageID($0.url) == normalizedID($0.id) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return snapshot
    }

    private static func pageID(_ url: URL) -> String {
        url.lastPathComponent.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func normalizedID(_ id: UUID) -> String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func isNotionPage(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "app.notion.com" && url.port == nil
            && url.user == nil && url.password == nil && url.pathComponents.count == 3
            && url.pathComponents[1] == "p" && pageID(url).count == 32 && pageID(url).allSatisfy(\.isHexDigit)
    }
}

@MainActor func runNotionAssetTests() throws {
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw NSError(domain: "NotionAssetTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    try check(NotionAssets.titleWithHaifa("<b>Demo 43</b> | Floor 3") == "Demo 43, חיפה | Floor 3", "append city before title details")
    try check(NotionAssets.titleWithHaifa("Demo 43, חיפה") == "Demo 43, חיפה", "city is appended once")
    let formatted = NotionAssets.displayPrice("1.430 מ׳<br />₪4,500")
    try check(formatted == "1,430,000 / 4,500", "format sale and rent prices, got \(formatted)")
    try check(NotionAssets.assetHeading(title: "Demo 43, חיפה", price: "") == "Demo 43, חיפה", "omit separator for empty price")
    try check(NotionAssets.validDateRange("2026-12-06\n2026-12-07") && !NotionAssets.validDateRange("2026-02-30"),
              "date editor rejects invalid dates")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let edits = NotionAssetEditStore(directory: root, preview: false, background: false)
    let id = UUID()
    let drafts = edits.newDrafts(id: id).map { old in
        var draft = old
        if draft.target == .title { draft.text = "Demo 43" }
        if draft.target == .price { draft.text = "1.430 מ׳" }
        return draft
    }
    edits.saveCreationDraft(id: id, drafts: drafts)
    let restored = NotionAssetEditStore(directory: root, preview: false, background: false)
    try check(restored.creationDraftID == id && restored.newDrafts(id: id).first?.text == "Demo 43", "restore new asset draft")
    try check(restored.create(id: id, drafts: drafts) && restored.create(id: id, drafts: drafts), "queue a new asset")
    try check(restored.creations.count == 1 && restored.creations.first?.fields["title"] == "Demo 43, חיפה"
        && restored.creations.first?.fields["price"] == "1.430 מ׳" && restored.creationDraftID == nil, "stable creation request")
    print("PASS assets: title, price, date validation, draft recovery and idempotent local creation")
}

private struct AssetRowLocation: Equatable {
    let assetID: UUID
    let groupID: String
}

struct NotionAssetsCard: View {
    let snapshot: NotionAssets
    @ObservedObject var edits: NotionAssetEditStore
    @ObservedObject var layout: LayoutStore
    @Environment(\.boardDensity) private var density
    @State private var expanded = false
    @State private var editing: AssetRowLocation?
    @State private var movedAsset: AssetRowLocation?
    @State private var creatingID: UUID?
    @State private var dropTarget: String?
    @State private var groupFrames: [String: CGRect] = [:]
    @State private var archiveTarget: NotionAssets.Asset?
    @State private var confirmArchive = false

    private var visibleAssets: [NotionAssets.Asset] {
        snapshot.items.filter { !$0.archived && !edits.pendingArchive($0) }
    }

    private var groups: [(id: String, title: String, assets: [NotionAssets.Asset])] {
        let visible = visibleAssets.map { asset in (asset: asset, transaction: edits.value(for: asset, field: .transaction)) }
        let both = "למכירה ולהשכרה"
        return [
            ("assets:sale", "למכירה", visible.filter { ["למכירה", both].contains($0.transaction) }.map(\.asset)),
            ("assets:rent", "להשכרה", visible.filter { ["להשכרה", both].contains($0.transaction) }.map(\.asset)),
            ("assets:unclassified", "ללא סוג עסקה", visible.filter { !NotionAssets.transactionTypes.contains($0.transaction) }.map(\.asset))
        ].filter { $0.0 != "assets:unclassified" || !$0.2.isEmpty }
    }

    private func groupForEditor(_ row: AssetRowLocation) -> String? {
        let containing = groups.filter { $0.assets.contains { $0.id == row.assetID } }
        return containing.first { $0.id == row.groupID }?.id ?? containing.first?.id
    }

    private func drag(_ row: AssetRowLocation, to point: CGPoint, finished: Bool) {
        let target = groups.first { group in
            group.id != row.groupID && group.id != "assets:unclassified" && groupFrames[group.id]?.contains(point) == true
        }
        if !finished { dropTarget = target?.id; return }
        dropTarget = nil
        guard let target, editing?.assetID != row.assetID,
              let asset = visibleAssets.first(where: { $0.id == row.assetID }), edits.move(asset, to: target.title) else { return }
        if layout.model.isPaneCollapsed(target.id) { layout.update { $0.togglePane(target.id) } }
        movedAsset = AssetRowLocation(assetID: row.assetID, groupID: target.id)
    }

    private func groupSection(id: String, title: String, assets: [NotionAssets.Asset]) -> some View {
        let folded = layout.model.isPaneCollapsed(id)
        let editor = editing.flatMap { groupForEditor($0) == id ? $0.assetID : nil }
        let section = VStack(alignment: .leading, spacing: density.spacing(4, 8)) {
            SectionFoldButton(title: title, folded: folded, hint: folded ? "הצגת נכסים" : "קיפול נכסים") {
                layout.update { $0.togglePane(id) }
            }
            if !folded {
                ScrollViewReader { scroll in
                    CategoryScrollView {
                        VStack(alignment: .leading, spacing: density.spacing(4, 8)) {
                            ForEach(assets) { asset in
                                Group {
                                    if editor == asset.id {
                                        NotionAssetEditor(asset: asset, edits: edits) { editing = nil }
                                    } else {
                                        let location = AssetRowLocation(assetID: asset.id, groupID: id)
                                        let canDrag = editing?.assetID != asset.id && !edits.needsResolution(asset, field: .transaction)
                                        NotionAssetRow(asset: asset, edits: edits,
                                                       move: canDrag ? { drag(location, to: $0.location, finished: $1) } : nil,
                                                       edit: { creatingID = nil; editing = location }, archive: {
                                                           archiveTarget = asset
                                                           confirmArchive = true
                                                       }, duplicate: { _ = edits.duplicate(asset) })
                                    }
                                }.id(asset.id)
                            }
                        }
                    }
                    .onChange(of: editor) { _, assetID in
                        guard let assetID else { return }
                        DispatchQueue.main.async { scroll.scrollTo(assetID, anchor: .top) }
                    }
                    .onChange(of: movedAsset, initial: true) { _, row in
                        guard let row, row.groupID == id else { return }
                        DispatchQueue.main.async { scroll.scrollTo(row.assetID) }
                    }
                }
            }
        }
        return section
            .contentShape(Rectangle())
            .background(dropTarget == id ? boardAccent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(dropTarget == id ? boardAccent.opacity(0.75) : .clear).allowsHitTesting(false))
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: DirectDragFrames.self, value: [id: geometry.frame(in: .named(assetGroupCoordinates))])
                }
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.spacing(5, 9)) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "building.2").boardIconFont(11, weight: .medium).foregroundStyle(boardAccent)
                        Text("נכסים").boardFont(BoardText.heading, weight: .semibold)
                        Text(visibleAssets.count.formatted()).boardFont(BoardText.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 3)
                        Image(systemName: expanded ? "chevron.down" : "chevron.left").boardIconFont(9, weight: .semibold)
                            .flipsForRightToLeftLayoutDirection(false).foregroundStyle(boardAccent)
                    }.frame(minHeight: 29).contentShape(Rectangle())
                }
                .buttonStyle(.plain).boardControlFocus(category: true)
                .accessibilityLabel("נכסים, \(visibleAssets.count)")
                .accessibilityValue(expanded ? "פתוח" : "מקופל")
                .help(snapshot.observedDate.map { "עודכן מ־Notion · \(dateText($0))" } ?? "נכסים מ־Notion")
                if expanded {
                    Button {
                        editing = nil
                        creatingID = edits.creationDraftID ?? UUID()
                    } label: {
                        Image(systemName: "plus").boardIconFont(11, weight: .medium)
                            .frame(width: 27, height: 29).contentShape(Rectangle()).foregroundStyle(boardAccent)
                    }
                    .buttonStyle(.plain).boardControlFocus()
                    .help("הוספת נכס").accessibilityLabel("הוספת נכס")
                    .disabled(creatingID != nil)
                }
                Link(destination: snapshot.sourceURL) {
                    Image(systemName: "arrow.up.right.square").boardIconFont(11, weight: .medium)
                        .frame(width: 27, height: 29).contentShape(Rectangle()).foregroundStyle(boardAccent)
                }
                .buttonStyle(.plain).boardControlFocus()
                .help("פתיחת רשימת הנכסים ב־Notion").accessibilityLabel("פתיחת רשימת הנכסים ב־Notion")
            }
            if expanded {
                Divider().opacity(0.55)
                if let error = edits.error {
                    Text(error).boardFont(BoardText.caption).foregroundStyle(.orange)
                }
                if edits.writeFailed {
                    Button("שמירת הנכס ממתינה. נסה שוב") { edits.flush() }
                        .buttonStyle(.plain).boardFont(BoardText.caption).foregroundStyle(.orange).boardControlFocus()
                }
                if edits.conflictCount > 0 {
                    Text("\(edits.conflictCount) שינויי נכסים ממתינים ליישוב מול Notion").boardFont(BoardText.caption).foregroundStyle(.orange)
                } else if edits.pendingCount > 0 {
                    Text("\(edits.pendingCount) שינויי נכסים ממתינים לסנכרון").boardFont(10).foregroundStyle(.secondary)
                }
                if let creatingID {
                    NotionAssetEditor(creating: creatingID, edits: edits) {
                        self.creatingID = nil
                    }.id(creatingID)
                }
                ForEach(edits.creations) { request in
                    let title = request.fields["title"] ?? ""
                    Text(rtl(NotionAssets.assetHeading(title: title, price: request.fields["price"] ?? "")))
                        .boardFont(BoardText.body, weight: .semibold)
                    Text(request.issue == nil ? "נכס חדש ממתין ל־Notion" : "הוספת הנכס ממתינה לאימות")
                        .boardFont(BoardText.caption).foregroundStyle(request.issue == nil ? Color.secondary : Color.orange)
                }
                if visibleAssets.isEmpty {
                    Text("אין נכסים פעילים").boardFont(10).foregroundStyle(.secondary)
                }
                LazyVStack(alignment: .leading, spacing: density.spacing(5, 9)) {
                    ForEach(groups, id: \.id) { group in
                        groupSection(id: group.id, title: group.title, assets: group.assets)
                    }
                }.coordinateSpace(name: assetGroupCoordinates)
                    .onPreferenceChange(DirectDragFrames.self) { groupFrames = $0 }
                    .transformPreference(DirectDragFrames.self) { $0 = [:] }
            }
        }
        .padding(.horizontal, density.spacing(11, 14)).padding(.vertical, density.spacing(4, 7))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12)).occupiedRegion()
        .alert("להעביר לארכיון?", isPresented: $confirmArchive, presenting: archiveTarget) { asset in
            Button("העברה לארכיון") { edits.archive(asset) }
            Button("ביטול", role: .cancel) { }
        } message: { asset in
            Text("״\(asset.title)״ יוסתר מהווידג׳ט ויקבל את הסטטוס ״ארכיון״ ב־Notion בסנכרון הבא.")
        }
    }
}

private struct NotionAssetRow: View {
    private enum Tool: Hashable { case edit, archive }

    let asset: NotionAssets.Asset
    @ObservedObject var edits: NotionAssetEditStore
    let move: ((DragGesture.Value, Bool) -> Void)?
    let edit: () -> Void
    let archive: () -> Void
    let duplicate: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var hovering = false
    @FocusState private var toolFocus: Tool?

    private var canEdit: Bool { NotionAssetEdit.Operation.editable.contains { asset.source(for: $0) != nil } }

    var body: some View {
        Group {
            if let move {
                summary.contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named(assetGroupCoordinates))
                        .onChanged { move($0, false) }.onEnded { move($0, true) })
            } else { summary }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button(action: edit) { Label("עריכת נכס", systemImage: "square.and.pencil") }.disabled(!canEdit)
            Button(action: duplicate) { Label("שכפול נכס", systemImage: "plus.square.on.square") }
                .disabled(edits.duplicateRequest(for: asset) != nil)
            Button(action: archive) { Label("העברה לארכיון", systemImage: "archivebox") }.disabled(asset.statusSource == nil)
        }
        .background { HoverProbe { hovering = $0 } }
    }

    private var summary: some View {
        let category = edits.value(for: asset, field: .transaction)
        let title = asset.displayTitle(edits.value(for: asset, field: .title), category: category)
        let status = asset.displayStatus(edits.value(for: asset, field: .status), category: category)
        let heading = NotionAssets.assetHeading(title: title, price: edits.value(for: asset, field: .price))
        let step = edits.value(for: asset, field: .nextStep)
        let note = edits.value(for: asset, field: .notes)
        let toolsVisible = hovering || toolFocus != nil
        return HStack(alignment: .top, spacing: 3) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("·").boardIconFont(16, weight: .bold).accessibilityHidden(true)
                    Text(rtl(heading)).boardFont(BoardText.body, weight: .semibold).foregroundStyle(BoardPalette.accentText).lineLimit(3)
                }.foregroundStyle(boardAccent).frame(minHeight: 26, alignment: .leading).contentShape(Rectangle())
                    .gesture(TapGesture(count: 2).exclusively(before: TapGesture())
                        .onEnded { tap in
                            switch tap {
                            case .first: if canEdit { edit() }
                            case .second: openURL(asset.url)
                            }
                        })
                    .boardControlFocus()
                    .onKeyPress(.return) { openURL(asset.url); return .handled }
                    .accessibilityElement(children: .combine).accessibilityAddTraits(.isLink)
                    .accessibilityAction { openURL(asset.url) }
                    .accessibilityAction(named: Text("עריכת נכס")) { if canEdit { edit() } }
                    .help("לחיצה לפתיחה ב־Notion · לחיצה כפולה לעריכה")
                if !status.isEmpty {
                    Text(rtl(status)).boardFont(BoardText.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if !step.isEmpty {
                    Text(rtl(step)).boardFont(BoardText.caption).foregroundStyle(BoardPalette.text.opacity(0.82)).lineLimit(2)
                }
                if !note.isEmpty {
                    Text(rtl(note)).boardFont(BoardText.body).lineLimit(2).help("הערות")
                }
                if edits.hasConflict(asset) {
                    Text("נדרש יישוב שינוי מול Notion").boardFont(BoardText.caption).foregroundStyle(.orange)
                } else if edits.hasPending(asset) {
                    Text("ממתין לסנכרון").boardFont(BoardText.caption).foregroundStyle(.secondary)
                }
                if let request = edits.duplicateRequest(for: asset) {
                    Text(request.issue == nil ? "עותק בהמתנה ל־Notion" : "שכפול ממתין לבדיקה")
                        .boardFont(BoardText.caption).foregroundStyle(request.issue == nil ? Color.secondary : Color.orange)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 3) {
                Button(action: edit) {
                    Image(systemName: "square.and.pencil").boardIconFont(10)
                        .frame(width: 25, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .focusable(canEdit, interactions: .activate).focused($toolFocus, equals: .edit)
                    .disabled(!canEdit).help("עריכת נכס").accessibilityLabel("עריכת נכס — \(title)")
                Button(action: archive) {
                    Image(systemName: "archivebox").boardIconFont(10).frame(width: 25, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .focusable(asset.statusSource != nil, interactions: .activate).focused($toolFocus, equals: .archive)
                    .disabled(asset.statusSource == nil).help("העברה לארכיון").accessibilityLabel("העברה לארכיון — \(title)")
            }.opacity(toolsVisible ? 1 : 0).allowsHitTesting(toolsVisible)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NotionAssetEditor: View {
    let asset: NotionAssets.Asset?
    let newID: UUID?
    @ObservedObject var edits: NotionAssetEditStore
    let close: () -> Void
    @State private var drafts: [NotionAssetDraft]
    @State private var resolvedBases: [NotionAssetEdit.Operation: String] = [:]
    @State private var editorID = UUID()
    @FocusState private var focus: NotionAssetEdit.Operation?

    init(asset: NotionAssets.Asset, edits: NotionAssetEditStore, close: @escaping () -> Void) {
        self.asset = asset
        newID = nil
        self.edits = edits
        self.close = close
        _drafts = State(initialValue: edits.drafts(for: asset))
    }

    init(creating id: UUID, edits: NotionAssetEditStore, close: @escaping () -> Void) {
        asset = nil
        newID = id
        self.edits = edits
        self.close = close
        _drafts = State(initialValue: edits.newDrafts(id: id))
    }

    private func needsResolution(_ draft: NotionAssetDraft) -> Bool {
        guard let asset else { return false }
        let source = asset.source(for: draft.target)
        if let resolved = resolvedBases[draft.target], resolved == source { return false }
        return edits.needsResolution(asset, field: draft.target) || (draft.changed && draft.base != source)
    }

    private func editor(for binding: Binding<NotionAssetDraft>) -> some View {
        let draft = binding.wrappedValue
        let field = draft.target
        return VStack(alignment: .leading, spacing: 3) {
            Text(field.label).boardFont(BoardText.caption, weight: .semibold).foregroundStyle(.secondary)
            if field == .transaction {
                Picker(field.label, selection: binding.text) {
                    Text("ללא סוג עסקה").tag("")
                    ForEach(NotionAssets.transactionTypes, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().pickerStyle(.menu).boardFont(NSFont.systemFontSize).accessibilityLabel(field.label)
            } else if field == .notes || field == .nextStep {
                RTLTextEditor(text: binding.text, compact: true)
                    .frame(minHeight: 30).accessibilityLabel(field.label)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
            } else {
                let placeholder = field == .date ? "YYYY-MM-DD" : field.isReferenceList ? "קישור אחד בכל שורה" : field.label
                TextField(placeholder, text: binding.text, axis: .vertical)
                    .boardFont(BoardText.body).lineLimit(1...3).textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading).environment(\.layoutDirection, .rightToLeft)
                    .focused($focus, equals: field)
                    .accessibilityLabel(field.label)
            }
            if needsResolution(draft), let asset, let source = asset.source(for: field) {
                Text("השדה השתנה ב־Notion").boardFont(BoardText.caption).foregroundStyle(.orange)
                Text(rtl(asset.text(for: field))).boardFont(BoardText.caption).lineLimit(3).textSelection(.enabled)
                    .accessibilityLabel("הערך ב־Notion")
                HStack(spacing: 5) {
                    Button("גרסת Notion") {
                        if edits.useNotionValue(draft), let latest = edits.draft(for: asset, field: field) {
                            resolvedBases.removeValue(forKey: field)
                            binding.wrappedValue = latest
                        }
                    }
                    Button("הגרסה שלי") { resolvedBases[field] = source }
                }.controlSize(.small).boardFont(BoardText.caption)
            }
        }.onChange(of: draft.text) { _, _ in
            if let newID { edits.saveCreationDraft(id: newID, drafts: drafts) }
            else { edits.saveDraft(binding.wrappedValue) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            let heading = asset.map { $0.displayTitle(edits.value(for: $0, field: .title)) } ?? "נכס חדש"
            Text(rtl(heading)).boardFont(BoardText.body, weight: .semibold).foregroundStyle(BoardPalette.accentText).lineLimit(2)
            ForEach($drafts, id: \.target) { draft in editor(for: draft) }
            if let computed = asset?.createdDisplay {
                Text("נוסף בתאריך · \(computed)").boardFont(10).foregroundStyle(.secondary)
            }
            if let error = edits.error { Text(error).boardFont(BoardText.caption).foregroundStyle(.orange) }
            HStack {
                Button("ביטול") {
                    if let asset, edits.discardDrafts(for: asset) { close() }
                    if let newID, edits.discardCreationDraft(id: newID) { close() }
                }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("שמירה") {
                    if let newID {
                        if edits.create(id: newID, drafts: drafts) { close() }
                    } else if edits.saveEdits(drafts, resolvedBases: resolvedBases) { close() }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                .disabled((!drafts.contains(where: \.changed) && resolvedBases.isEmpty) || drafts.contains { $0.changed && needsResolution($0) })
            }.controlSize(.small).boardFont(BoardText.caption)
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(boardAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .onAppear { edits.setEditor(editorID, isOpen: true); focus = .title }
        .onDisappear { edits.setEditor(editorID, isOpen: false) }
    }
}
