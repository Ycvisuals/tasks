import SwiftUI

struct NewsCategory: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    var keyword: String? = nil

    static let ai = NewsCategory(id: "ai", title: "חדשות AI")
    static let world = NewsCategory(id: "world", title: "חדשות ישראל והעולם")
    static let defaults = [ai, world]
}

enum NewCategory: String, Identifiable {
    case news, tasks

    var id: String { rawValue }
    var title: String { self == .news ? "כרטיסיית חדשות חדשה" : "רשימת משימות חדשה" }
}

struct CategoryNameForm: View {
    let kind: NewCategory
    let save: (String, String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var keyword = ""
    @State private var failure: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(kind.title).font(.headline)
            TextField("שם", text: $name)
                .accessibilityLabel("שם").focused($nameFocused)
            if kind == .news {
                TextField("מילת חיפוש בחדשות הקיימות", text: $keyword)
                    .accessibilityLabel("מילת חיפוש בחדשות הקיימות")
            }
            if let failure { Text(failure).foregroundStyle(.secondary) }
            HStack {
                Button("צור", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (kind == .news && keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                Button("ביטול") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 320)
        .environment(\.layoutDirection, .rightToLeft)
        .multilineTextAlignment(.leading)
        .onAppear { nameFocused = true }
    }

    private func submit() {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        failure = save(cleanedName, cleanedKeyword)
        if failure == nil { dismiss() }
    }
}
