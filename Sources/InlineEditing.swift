import AppKit
import SwiftUI

/// Freeze the row and its source version when editing begins, including across a restart.
struct InlineEditableText: View {
    let text: String
    var size: CGFloat = BoardText.body
    var weight: Font.Weight = .regular
    var lineLimit: Int? = nil
    var pending: Bool = false
    var conflict: Bool = false
    var editable: Bool = true
    var isVisible: Bool = true
    var doubleClick: (() -> Void)? = nil
    var singleClick: (() -> Void)? = nil
    var startEditing: Bool = false
    var onFinish: (() -> Void)? = nil
    var onCreateChild: (() -> Void)? = nil
    var onCreateSibling: (() -> Void)? = nil
    var onIndent: (() -> Bool)? = nil
    var onOutdent: (() -> Bool)? = nil
    var draftIndentTarget: String? = nil
    var draftOutdent: TaskDraftPosition? = nil
    var onDraftPlaced: ((TaskDraftPosition) -> Void)? = nil
    var onPrevious: ((Bool) -> Void)? = nil
    var editRequest: UUID? = nil
    var onSave: ((EditDraft) -> Void)? = nil
    var makeCheckable: ((String, String) -> Bool)? = nil
    var focusID: TaskFocusID? = nil
    var onSpace: (() -> Void)? = nil
    var onBranchKey: ((Bool) -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var columnID = "tasks"
    let context: EditDraft

    @Environment(\.boardScale) private var scale
    @Environment(\.boardTextSize) private var textSize
    @Environment(\.taskKeyboard) private var keyboard
    @EnvironmentObject private var drafts: DraftStore
    @EnvironmentObject private var edits: LocalEditStore
    @FocusState private var rowFocused: Bool
    @State private var initialConflict = false
    @State private var initialized = false
    @State private var editing = false
    @State private var draft = ""
    @State private var baseline = ""
    @State private var session: LocalDraft?
    @State private var sessionConvert: ((String, String) -> Bool)?
    @State private var saveFailed = false
    @State private var refocusAfterEditing = false

    private var sourceChanged: Bool { editing && text != baseline }
    private var clickHelp: String {
        guard editable else { return "" }
        if singleClick != nil { return "לחיצה לקיפול או לפתיחה; לחיצה כפולה לשינוי שם" }
        if doubleClick != nil { return "לחיצה לעריכה; לחיצה כפולה לפעולה הראשית" }
        return onIndent == nil ? "לחיצה כפולה לעריכה":"לחיצה כפולה לעריכה · Tab לתת־משימה"
    }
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
                        let value = Binding(get: { draft }, set: updateDraft)
                        if context.target == "pageTask" {
                            RTLTextEditor(text: value, compact: true, size: size * scale, weight: nativeWeight,
                                          isVisible: isVisible, submit: submitTask, cancel: discard,
                                          indent: indent, outdent: outdent, backspaceAtStart: backspaceAtStart)
                                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(boardAccent.opacity(0.55)).allowsHitTesting(false))
                                .help("Enter למשימה הבאה · Shift+Enter לשורה חדשה · Esc לביטול" +
                                      (onIndent != nil || draftIndentTarget != nil ? " · Tab לתת־משימה":""))
                                .accessibilityLabel("עריכת טקסט")
                        } else {
                            let pointSize = size * scale * textSize.scale
                            InlineRTLTextField(text: value, size: pointSize, weight: nativeWeight, isVisible: isVisible,
                                               submit: { commit() }, cancel: discard)
                                .frame(minHeight: max(23, pointSize + 11))
                                .help("Enter לשמירה · Esc לביטול").accessibilityLabel("עריכת טקסט")
                        }
                        if sessionConvert != nil {
                            Button(action: convertToTask) {
                                Image(systemName:"circle").font(.system(size:11,weight:.semibold)).frame(width:22,height:22)
                            }.buttonStyle(.plain).help("הפיכה למשימה עם סימון").accessibilityLabel("הוספת עיגול סימון")
                        }
                    }
                    if saveFailed {
                        Text("לא ניתן לשמור. הטקסט נשאר כאן לתיקון או לניסיון נוסף.")
                            .boardFont(BoardText.caption).foregroundStyle(.orange)
                    } else if sourceChanged {
                        Text("המקור עודכן בזמן העריכה. הטיוטה שלך נשמרה.")
                            .boardFont(BoardText.caption).foregroundStyle(.secondary)
                    }
                }
                .background(OutsideEditorClick(enabled:isVisible,action:clickAway))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(rtl(text))
                        .boardFont(size, weight: weight)
                        .lineLimit(lineLimit)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if conflict {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 9)).foregroundStyle(.orange)
                            .accessibilityLabel("שינוי דורש בדיקה")
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .taskKeyboardTarget(focusID, enabled: isVisible && (focusID != nil || (editable && singleClick == nil && doubleClick == nil)), fallback: $rowFocused)
                .onKeyPress(phases:.down) { handleKey($0) }
                .onAppear {
                    guard refocusAfterEditing, let focusID, let keyboard else { return }
                    refocusAfterEditing = false
                    DispatchQueue.main.async { keyboard.focus.wrappedValue = focusID }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("עריכה: " + text)
                .accessibilityIdentifier("עריכה: " + text)
                .accessibilityValue(pending && !conflict ? "ממתין לסנכרון":"")
                .simultaneousGesture(TapGesture().onEnded { focusRow() })
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture(count: 1))
                    .onEnded { result in
                        switch result {
                        case .first:
                            if let doubleClick { doubleClick() }
                            else { beginEditing() }
                        case .second:
                            if let singleClick { singleClick() }
                            else if doubleClick != nil { beginEditing() }
                            else { focusRow() }
                        }
                    })
                .accessibilityAction(named: Text("עריכה")) { beginEditing() }
                .accessibilityAction {
                    if let singleClick { singleClick() }
                    else if doubleClick != nil { beginEditing() }
                    else { focusRow() }
                }
                .help(clickHelp)
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .multilineTextAlignment(.leading)
        .onAppear {
            if initialized {
                if let session { _ = drafts.activate(session) }
                return
            }
            initialized = true
            if startEditing { beginEditing() }
        }
        .onChange(of: editRequest) { _, request in if request != nil { beginEditing() } }
        .onDisappear { if let session { drafts.release(session, discard: false) } }
        .onChange(of: editable) { _, allowed in if !allowed && editing { finishEditing(discardDraft: false) } }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard isVisible else { return .ignored }
        if press.key == .return, press.taskModifiers == .shift, let onCreateChild {
            onCreateChild()
            return .handled
        }
        if press.key == .tab, press.taskModifiers == .shift { return outdent() ? .handled : .ignored }
        if press.taskModifiers == .command, isBackspace(press), let onDelete { onDelete(); return .handled }
        guard press.taskModifiers.isEmpty else { return .ignored }
        if isBackspace(press) {
            if outdent() { return .handled }
            guard let onPrevious else { return .ignored }
            onPrevious(false)
            return .handled
        }
        if press.characters == "\u{f728}", let onDelete { onDelete(); return .handled }
        switch press.key {
        case .tab:
            return indent() ? .handled:.ignored
        case .return:
            guard editable else { return .ignored }
            beginEditing()
        case .space:
            guard let action = onSpace ?? singleClick else { return .ignored }
            action()
        case .leftArrow, .rightArrow:
            guard let onBranchKey else { return .ignored }
            onBranchKey(press.key == .leftArrow)
        case .deleteForward:
            guard let onDelete else { return .ignored }
            onDelete()
        default:
            return .ignored
        }
        return .handled
    }

    private func isBackspace(_ press: KeyPress) -> Bool {
        press.key != .deleteForward && (press.key == .delete || press.characters == "\u{8}" || press.characters == "\u{7f}")
    }

    private func focusRow() {
        guard isVisible, editable else { return }
        if let focusID, let keyboard { keyboard.focus.wrappedValue = focusID }
        else if singleClick == nil && doubleClick == nil { rowFocused = true }
    }

    private func beginEditing() {
        guard editable, !editing, let saved = drafts.begin(context, columnID: columnID) else { return }
        session = saved
        baseline = saved.context.row.text
        initialConflict = saved.context.baseText != nil
        draft = saved.text
        sessionConvert = makeCheckable
        saveFailed = false
        editing = true
    }
    private func updateDraft(_ text: String) {
        guard text != draft else { return }
        draft = text
        saveFailed = false
        if let session { drafts.update(session, text: text) }
    }
    private func indent() -> Bool {
        if session?.context.isNew == true {
            guard let parent = draftIndentTarget else { return false }
            return placeDraft(TaskDraftPosition(parentID: parent, afterID: nil))
        }
        return onIndent?() ?? false
    }

    private func outdent() -> Bool {
        if session?.context.isNew == true {
            guard let draftOutdent else { return false }
            return placeDraft(draftOutdent)
        }
        return onOutdent?() ?? false
    }

    private func placeDraft(_ placement: TaskDraftPosition) -> Bool {
        guard let current = session, let onDraftPlaced, current.context.position != placement else { return false }
        var context = current.context
        context.parentID = placement.parentID
        context.afterID = placement.afterID
        context.beforeID = placement.beforeID
        let next = LocalDraft(id: current.id, columnID: current.columnID, context: context, text: draft)
        drafts.update(next, text: draft)
        session = next
        onDraftPlaced(placement)
        return true
    }

    private func backspaceAtStart() -> Bool {
        if outdent() { return true }
        guard let onPrevious else { return false }
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft != baseline || initialConflict {
            guard saveSession() else { saveFailed = true; return true }
        }
        finishEditing(restoreFocus: false)
        onPrevious(true)
        return true
    }

    private func saveSession() -> Bool {
        guard let session else { return false }
        let saved = edits.saveDraft(session.context, columnID: session.columnID, text: draft, editID: session.id)
        if saved {
            drafts.finishSubmitted(session, journal: edits)
            onSave?(session.context)
        }
        return saved
    }
    private func commit(restoreFocus: Bool = true) {
        guard editing else { return }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            saveFailed = true
            return
        }
        if draft == baseline && !initialConflict { finishEditing(restoreFocus:restoreFocus); return }
        guard saveSession() else {
            saveFailed = true
            return
        }
        finishEditing(restoreFocus:restoreFocus)
    }
    private func submitTask() {
        guard editing else { return }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let session else { return }
            if !session.context.isNew {
                guard edits.deleteClearedTask(session.context, editID: session.id) else { saveFailed = true; return }
                drafts.finishSubmitted(session, journal: edits)
            }
            finishEditing()
            return
        }
        guard let onCreateSibling else { commit(); return }
        if draft != baseline || initialConflict {
            guard saveSession() else { saveFailed=true;return }
        }
        finishEditing(restoreFocus:false)
        onCreateSibling()
    }
    private func clickAway() {
        guard editing, isVisible else { return }
        if draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || draft==baseline {
            finishEditing(restoreFocus:false)
            return
        }
        commit(restoreFocus:false)
    }
    private func convertToTask() {
        guard editing,let callback=sessionConvert,let session else { return }
        guard !draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,callback(draft,session.id) else { saveFailed=true; return }
        drafts.finishSubmitted(session, journal: edits)
        finishEditing()
    }
    private func discard() {
        finishEditing()
    }
    private func finishEditing(discardDraft: Bool = true, restoreFocus: Bool = true) {
        if let session { drafts.release(session, discard: discardDraft) }
        refocusAfterEditing = restoreFocus && discardDraft && focusID != nil
        editing = false
        session = nil
        sessionConvert = nil
        saveFailed = false
        draft = ""
        baseline = ""
        onFinish?()
    }
}

/// Observe an outside click without consuming it, so the clicked control still works.
private struct OutsideEditorClick:NSViewRepresentable {
    let enabled:Bool
    let action:()->Void
    final class Region:NSView {
        var enabled=false
        var action:(()->Void)?
        private var token:Any?
        override func hitTest(_ point:NSPoint)->NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token); self.token=nil }
            guard let window else { return }
            token=NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown]) { [weak self, weak window] event in
                guard let self,let window,self.enabled,event.window===window,
                      !self.bounds.contains(self.convert(event.locationInWindow,from:nil)),
                      (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                DispatchQueue.main.async { [weak self] in if self?.enabled == true { self?.action?() } }
                return event
            }
        }
        func stop() { if let token { NSEvent.removeMonitor(token);self.token=nil } }
    }
    func makeNSView(context:Context)->Region { Region() }
    func updateNSView(_ view:Region,context:Context) { view.enabled=enabled;view.action=action }
    static func dismantleNSView(_ view:Region,coordinator:()) { view.stop() }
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

    private var font: NSFont { .systemFont(ofSize: size, weight: weight) }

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
            editor.useBoardWritingDirection()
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
            if selector == #selector(NSResponder.insertNewline(_:)) || selector == NSSelectorFromString("insertNewlineIgnoringFieldEditor:") {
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
        field.font = font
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
        field.textColor = BoardPalette.textColor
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
        let editor = field.currentEditor() as? NSTextView
        if field.font != font && editor?.hasMarkedText() != true {
            field.font = font
            editor?.font = font
        }
    }
}
