import AppKit
import SwiftUI

/// Inline editor. The save closure and baseline are frozen when editing begins.
/// Parent closures must capture value-type row/revision/hash values, not read a
/// mutable store for their base values when the closure eventually executes.
struct InlineEditableText: View {
    let text: String
    var size: CGFloat = 10.5
    var weight: Font.Weight = .regular
    var lineLimit: Int? = nil
    var pending: Bool = false
    var conflict: Bool = false
    var editable: Bool = true
    var isVisible: Bool = true
    var doubleClick: (() -> Void)? = nil
    var startEditing: Bool = false
    var onCancel: (() -> Void)? = nil
    let save: (String) -> Bool

    @Environment(\.boardScale) private var scale
    @State private var initialConflict = false
    @State private var initialized = false
    @State private var editing = false
    @State private var draft = ""
    @State private var baseline = ""
    @State private var sessionSave: ((String) -> Bool)?
    @State private var saveFailed = false

    private var sourceChanged: Bool { editing && text != baseline }
    private var nativeWeight: NSFont.Weight {
        if weight == .bold || weight == .heavy || weight == .black { return .bold }
        if weight == .semibold { return .semibold }
        if weight == .medium { return .medium }
        if weight == .light || weight == .thin || weight == .ultraLight { return .light }
        return .regular
    }

    var body: some View {
        Group {
            if editing {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        InlineRTLTextField(text: $draft, size: size * scale, weight: nativeWeight, isVisible: isVisible,
                                           submit: commit, cancel: discard)
                            .frame(minHeight: max(23, size * scale + 11))
                            .accessibilityLabel("עריכת טקסט")
                        Button(action: commit) {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain).help("שמירה (Enter)").accessibilityLabel("שמירה")
                        Button(action: discard) {
                            Image(systemName: "xmark").font(.system(size: 10))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("ביטול (Esc)").accessibilityLabel("ביטול")
                    }
                    if saveFailed {
                        Text("לא ניתן לשמור. הטקסט נשאר כאן לתיקון או לניסיון נוסף.")
                            .font(.system(size: 9)).foregroundStyle(.orange)
                    } else if sourceChanged {
                        Text("המקור עודכן בזמן העריכה. הטיוטה שלך נשמרה.")
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(displayText)
                        .font(.system(size: size * scale, weight: weight))
                        .lineLimit(lineLimit)
                        .minimumScaleFactor(lineLimit == 1 ? 0.85:1)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if conflict {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 9)).foregroundStyle(.orange)
                            .accessibilityLabel("שינוי דורש בדיקה")
                            .allowsHitTesting(false)
                    } else if pending {
                        Image(systemName: "clock")
                            .font(.system(size: 8)).foregroundStyle(.secondary)
                            .accessibilityLabel("ממתין לסנכרון")
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityLabel("עריכה: " + text)
                .accessibilityIdentifier("עריכה: " + text)
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture(count: 1))
                    .onEnded { result in
                        switch result {
                        case .first:
                            doubleClick?()
                        case .second: beginEditing()
                        }
                    })
                .accessibilityAction(named: Text("עריכה")) { beginEditing() }
                .help(editable ? "לחיצה לעריכה; לחיצה כפולה לפעולה הראשית" : "")
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .multilineTextAlignment(.leading)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if startEditing { beginEditing() }
        }
        .onChange(of: editable) { _, allowed in if !allowed && editing { discard() } }
        .onChange(of: draft) { _, _ in saveFailed = false }
    }

    private var displayText: String {
        // Directional embeddings belong to display only, never the stored draft.
        text.components(separatedBy: "\n").map { "\u{202B}" + $0 + "\u{202C}" }.joined(separator: "\n")
    }
    private func beginEditing() {
        guard editable, !editing else { return }
        baseline = text
        initialConflict = conflict
        draft = text
        sessionSave = save
        saveFailed = false
        editing = true
    }
    private func commit() {
        guard editing else { return }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            saveFailed = true
            return
        }
        if draft == baseline && !initialConflict { finishEditing(); return }
        guard let callback = sessionSave, callback(draft) else {
            saveFailed = true
            return
        }
        finishEditing()
    }
    private func discard() {
        finishEditing()
        onCancel?()
    }
    private func finishEditing() {
        editing = false
        sessionSave = nil
        saveFailed = false
        draft = ""
        baseline = ""
    }
}

/// AppKit field supplies actual right-to-left writing direction and physical
/// right alignment, including mixed Hebrew/Latin text, without injecting marks.
private struct InlineRTLTextField: NSViewRepresentable {
    @Binding var text: String
    let size: CGFloat
    let weight: NSFont.Weight
    let isVisible: Bool
    let submit: () -> Void
    let cancel: () -> Void

    final class Field: NSTextField {
        var allowsEditingFocus = true
        private var requestedInitialFocus = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !requestedInitialFocus else { return }
            requestedInitialFocus = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.allowsEditingFocus, let window = self.window else { return }
                window.makeFirstResponder(self)
                self.selectText(nil)
                self.configureEditor()
            }
        }
        override func becomeFirstResponder() -> Bool {
            guard allowsEditingFocus else { return false }
            let accepted = super.becomeFirstResponder()
            if accepted { configureEditor() }
            return accepted
        }
        func configureEditor() {
            guard let editor = currentEditor() as? NSTextView else { return }
            editor.baseWritingDirection = .rightToLeft
            editor.alignment = .right
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineRTLTextField
        init(_ parent: InlineRTLTextField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard parent.isVisible, let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard parent.isVisible else { return true }
            if selector == #selector(NSResponder.insertNewline(_:)) {
                // Let the input method finish composition before treating Return
                // as a save command (important for multilingual keyboard input).
                if textView.hasMarkedText() { return false }
                if let field = control as? NSTextField { parent.text = field.stringValue }
                parent.submit()
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                if textView.hasMarkedText() { return false }
                parent.cancel()
                return true
            }
            return false
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.stringValue = text
        field.font = .systemFont(ofSize: size, weight: weight)
        field.alignment = .right
        field.baseWritingDirection = .rightToLeft
        field.allowsEditingFocus = isVisible
        field.isEditable = isVisible
        field.isSelectable = isVisible
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.focusRingType = .exterior
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.allowsEditingFocus = isVisible
        if !isVisible, field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
        field.isEditable = isVisible
        field.isSelectable = isVisible
        if field.stringValue != text { field.stringValue = text }
        field.font = .systemFont(ofSize: size, weight: weight)
    }
}
