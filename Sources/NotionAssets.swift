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

private struct AssetRowLocation {
    let assetID: UUID
    let groupID: String
}

struct NotionAssetsCard: View {
    let snapshot: NotionAssets
    @ObservedObject var edits: NotionAssetEditStore
    @ObservedObject var layout: LayoutStore
    @Environment(\.boardDensity) private var density
    @State private var expanded = false
    @State private var showAll = false
    @State private var editing: AssetRowLocation?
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
        showAll = true
    }

    private func groupSection(id: String, title: String, assets: [NotionAssets.Asset]) -> some View {
        let folded = layout.model.isPaneCollapsed(id)
        let editor = editing.flatMap { groupForEditor($0) == id ? $0.assetID : nil }
        let section = VStack(alignment: .leading, spacing: density.spacing(4, 8)) {
            SectionFoldButton(title: title, folded: folded, hint: folded ? "הצגת נכסים" : "קיפול נכסים") {
                layout.update { $0.togglePane(id) }
            }
            if !folded {
                ForEach(assets.enumerated().filter { showAll || $0.offset < 3 || $0.element.id == editor }.map(\.element)) { asset in
                    if editor == asset.id {
                        NotionAssetEditor(asset: asset, edits: edits) { editing = nil }
                    } else {
                        let location = AssetRowLocation(assetID: asset.id, groupID: id)
                        let canDrag = editing?.assetID != asset.id && !edits.needsResolution(asset, field: .transaction)
                        NotionAssetRow(asset: asset, edits: edits,
                                       move: canDrag ? { drag(location, to: $0.location, finished: $1) } : nil,
                                       edit: { editing = location }, archive: {
                                           archiveTarget = asset
                                           confirmArchive = true
                                       }, duplicate: {
                                           if edits.duplicate(asset) { showAll = true }
                                       })
                    }
                }
            }
        }
        return section
            .contentShape(Rectangle())
            .background(dropTarget == id ? mint.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(dropTarget == id ? mint.opacity(0.75) : .clear).allowsHitTesting(false))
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
                        Image(systemName: "building.2").boardFont(11, weight: .medium).foregroundStyle(mint)
                        Text("נכסים").boardFont(12, weight: .semibold)
                        Text(visibleAssets.count.formatted()).boardFont(10).foregroundStyle(.secondary)
                        Spacer(minLength: 3)
                        Image(systemName: expanded ? "chevron.down" : "chevron.left").boardFont(9, weight: .semibold)
                            .flipsForRightToLeftLayoutDirection(false).foregroundStyle(mint)
                    }.frame(minHeight: 29).contentShape(Rectangle())
                }
                .buttonStyle(.plain).boardControlFocus()
                .accessibilityLabel("נכסים, \(visibleAssets.count)")
                .accessibilityValue(expanded ? "פתוח" : "מקופל")
                .help(snapshot.observedDate.map { "עודכן מ־Notion · \(dateText($0))" } ?? "נכסים מ־Notion")
                Link(destination: snapshot.sourceURL) {
                    Image(systemName: "arrow.up.right.square").boardFont(11, weight: .medium)
                        .frame(width: 27, height: 29).contentShape(Rectangle()).foregroundStyle(mint)
                }
                .buttonStyle(.plain).boardControlFocus()
                .help("פתיחת רשימת הנכסים ב־Notion").accessibilityLabel("פתיחת רשימת הנכסים ב־Notion")
            }
            if expanded {
                Divider().opacity(0.55)
                if let error = edits.error {
                    Text(error).boardFont(10).foregroundStyle(.orange)
                }
                if edits.conflictCount > 0 {
                    Text("\(edits.conflictCount) שינויי נכסים ממתינים ליישוב מול Notion").boardFont(10).foregroundStyle(.orange)
                } else if edits.pendingCount > 0 {
                    Text("\(edits.pendingCount) שינויי נכסים ממתינים לסנכרון").boardFont(10).foregroundStyle(.secondary)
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
                if !showAll && groups.contains(where: { $0.assets.count > 3 && !layout.model.isPaneCollapsed($0.id) }) {
                    Button("הצגת כל \(visibleAssets.count) הנכסים") { showAll = true }
                        .buttonStyle(.plain).boardFont(10, weight: .medium).foregroundStyle(mint)
                        .frame(minHeight: 25).boardControlFocus()
                }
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
        let details = [status, edits.value(for: asset, field: .price)].filter { !$0.isEmpty }
        let step = edits.value(for: asset, field: .nextStep)
        let note = edits.value(for: asset, field: .notes)
        let toolsVisible = hovering || toolFocus != nil
        return HStack(alignment: .top, spacing: 3) {
            VStack(alignment: .leading, spacing: 3) {
                Link(destination: asset.url) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("·").boardFont(16, weight: .bold).accessibilityHidden(true)
                        Text(rtl(title)).boardFont(11, weight: .semibold).lineLimit(2)
                    }.foregroundStyle(mint).frame(minHeight: 26, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).boardControlFocus().help("פתיחת הנכס ב־Notion")
                if !details.isEmpty {
                    Text(rtl(details.joined(separator: " · "))).boardFont(9.5).foregroundStyle(.secondary).lineLimit(2)
                }
                if !step.isEmpty {
                    Text(rtl(step)).boardFont(9.5).foregroundStyle(.secondary).lineLimit(2)
                }
                if !note.isEmpty {
                    Text(rtl(note)).boardFont(10).lineLimit(2).help("הערות")
                }
                if edits.hasConflict(asset) {
                    Text("נדרש יישוב שינוי מול Notion").boardFont(9).foregroundStyle(.orange)
                } else if edits.hasPending(asset) {
                    Text("ממתין לסנכרון").boardFont(9).foregroundStyle(.secondary)
                }
                if let request = edits.duplicateRequest(for: asset) {
                    Text(request.issue == nil ? "עותק בהמתנה ל־Notion" : "שכפול ממתין לבדיקה")
                        .boardFont(9).foregroundStyle(request.issue == nil ? Color.secondary : Color.orange)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 3) {
                Button(action: edit) {
                    Image(systemName: "square.and.pencil").boardFont(10)
                        .frame(width: 25, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .focusable(canEdit, interactions: .activate).focused($toolFocus, equals: .edit)
                    .disabled(!canEdit).help("עריכת נכס").accessibilityLabel("עריכת נכס — \(title)")
                Button(action: archive) {
                    Image(systemName: "archivebox").boardFont(10).frame(width: 25, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .focusable(asset.statusSource != nil, interactions: .activate).focused($toolFocus, equals: .archive)
                    .disabled(asset.statusSource == nil).help("העברה לארכיון").accessibilityLabel("העברה לארכיון — \(title)")
            }.opacity(toolsVisible ? 1 : 0).allowsHitTesting(toolsVisible)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NotionAssetEditor: View {
    let asset: NotionAssets.Asset
    @ObservedObject var edits: NotionAssetEditStore
    let close: () -> Void
    @State private var drafts: [NotionAssetDraft]
    @State private var resolvedBases: [NotionAssetEdit.Operation: String] = [:]
    @FocusState private var focus: NotionAssetEdit.Operation?

    init(asset: NotionAssets.Asset, edits: NotionAssetEditStore, close: @escaping () -> Void) {
        self.asset = asset
        self.edits = edits
        self.close = close
        _drafts = State(initialValue: edits.drafts(for: asset))
    }

    private func needsResolution(_ draft: NotionAssetDraft) -> Bool {
        let source = asset.source(for: draft.target)
        if let resolved = resolvedBases[draft.target], resolved == source { return false }
        return edits.needsResolution(asset, field: draft.target) || (draft.changed && draft.base != source)
    }

    private func editor(for binding: Binding<NotionAssetDraft>) -> some View {
        let draft = binding.wrappedValue
        let field = draft.target
        return VStack(alignment: .leading, spacing: 3) {
            Text(field.label).boardFont(10, weight: .semibold).foregroundStyle(.secondary)
            if field == .transaction {
                Picker(field.label, selection: binding.text) {
                    Text("ללא סוג עסקה").tag("")
                    ForEach(NotionAssets.transactionTypes, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().pickerStyle(.menu).accessibilityLabel(field.label)
            } else if field == .notes || field == .nextStep {
                RTLTextEditor(text: binding.text, compact: true, size: 12)
                    .frame(minHeight: 30).accessibilityLabel(field.label)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
            } else {
                TextField(field.label, text: binding.text, axis: .vertical)
                    .font(.system(size: 12)).lineLimit(1...3).textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing).environment(\.layoutDirection, .leftToRight)
                    .focused($focus, equals: field)
                    .accessibilityLabel(field.label)
            }
            if needsResolution(draft), let source = asset.source(for: field) {
                Text("השדה השתנה ב־Notion").boardFont(10).foregroundStyle(.orange)
                Text(rtl(asset.text(for: field))).boardFont(10).lineLimit(3).textSelection(.enabled)
                    .accessibilityLabel("הערך ב־Notion")
                HStack(spacing: 5) {
                    Button("גרסת Notion") {
                        if edits.useNotionValue(draft), let latest = edits.draft(for: asset, field: field) {
                            resolvedBases.removeValue(forKey: field)
                            binding.wrappedValue = latest
                        }
                    }
                    Button("הגרסה שלי") { resolvedBases[field] = source }
                }.controlSize(.small)
            }
        }.onChange(of: draft.text) { _, _ in edits.saveDraft(binding.wrappedValue) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(rtl(asset.displayTitle(edits.value(for: asset, field: .title)))).boardFont(11, weight: .semibold)
                .foregroundStyle(mint).lineLimit(2)
            ForEach($drafts, id: \.target) { draft in editor(for: draft) }
            if let error = edits.error { Text(error).boardFont(10).foregroundStyle(.orange) }
            HStack {
                Button("ביטול") { if edits.discardDrafts(for: asset) { close() } }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button("שמירה") {
                    if edits.saveEdits(drafts, resolvedBases: resolvedBases) { close() }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                .disabled((!drafts.contains(where: \.changed) && resolvedBases.isEmpty) || drafts.contains { $0.changed && needsResolution($0) })
            }.controlSize(.small)
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(mint.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .onAppear { focus = .title }
    }
}
