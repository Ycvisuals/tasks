import SwiftUI

let focusTaskSearch = Notification.Name("dotProgress.focusTaskSearch")
let addTaskShortcut = Notification.Name("dotProgress.addTaskShortcut")
let addTaskSibling = Notification.Name("dotProgress.addTaskSibling")

struct TaskDraftPosition: Equatable {
    let parentID: String?
    var afterID: String? = nil
    var beforeID: String? = nil

    func insertionIndex(in rows: [PageTask], tree: PageTaskTree) -> Int? {
        if let beforeID {
            return rows.firstIndex { $0.id == beforeID && $0.parentID == parentID && !$0.missingSource }
        }
        if let afterID {
            guard let anchor = tree.byID[afterID], anchor.parentID == parentID, !anchor.missingSource else { return nil }
            return tree.endOfBranch(afterID, in: rows)
        }
        if let parentID {
            guard let parent = tree.byID[parentID], !parent.missingSource else { return nil }
            return tree.endOfBranch(parentID, in: rows)
        }
        return rows.count
    }
}

struct TaskAddRequest: Equatable {
    let listID: String
    var afterID: String? = nil
    let id = UUID()
}

extension KeyPress {
    // AppKit marks the dedicated arrow and Delete keys as function or keypad keys.
    var taskModifiers: EventModifiers { modifiers.intersection([.command, .shift, .control, .option]) }
}

enum TaskFocusID: Hashable {
    case pins
    case list(String)
    case row(TaskPin)
    case pinnedRow(TaskPin)
    case completed(String)
    case search

    var listID: String? {
        switch self {
        case .list(let id), .completed(let id): return id
        case .row(let pin), .pinnedRow(let pin): return pin.listID
        case .pins, .search: return nil
        }
    }
    var isCategoryHeading: Bool {
        switch self {
        case .list, .pins: return true
        default: return false
        }
    }
}

struct TaskFocusOrder: PreferenceKey {
    static let defaultValue: [TaskFocusID] = []
    static func reduce(value: inout [TaskFocusID], nextValue: () -> [TaskFocusID]) {
        value.append(contentsOf: nextValue())
    }
}

@MainActor struct TaskKeyboardNavigation {
    let focus: FocusState<TaskFocusID?>.Binding
    let lastFocused: TaskFocusID?
    let move: (TaskFocusID, Int) -> Void
    let editingSearch: Bool
}

private struct TaskKeyboardKey: EnvironmentKey {
    static let defaultValue: TaskKeyboardNavigation? = nil
}

extension EnvironmentValues {
    var taskKeyboard: TaskKeyboardNavigation? {
        get { self[TaskKeyboardKey.self] }
        set { self[TaskKeyboardKey.self] = newValue }
    }
}

private struct TaskKeyboardTarget: ViewModifier {
    let id: TaskFocusID?
    let enabled: Bool
    let fallback: FocusState<Bool>.Binding?
    @Environment(\.taskKeyboard) private var navigation

    @ViewBuilder func body(content: Content) -> some View {
        if let id, let navigation {
            content.focusable(enabled)
                .focused(navigation.focus, equals: id)
                .focusEffectDisabled()
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard enabled, press.taskModifiers.isEmpty else { return .ignored }
                    navigation.move(id, press.key == .upArrow ? -1 : 1)
                    return .handled
                }
                .preference(key: TaskFocusOrder.self, value: enabled ? [id] : [])
                .onKeyPress(.escape) {
                    guard navigation.editingSearch else { return .ignored }
                    navigation.focus.wrappedValue = .search
                    return .handled
                }
                .overlay(alignment: .bottomLeading) {
                    if navigation.focus.wrappedValue == id && enabled {
                        FocusMark(category: id.isCategoryHeading)
                    }
                }
        } else if let fallback {
            content.focusable(enabled).focused(fallback)
        } else {
            content
        }
    }
}

private struct BoardControlFocus: ViewModifier {
    var enabled: Bool
    let category: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focusable(enabled, interactions:[.edit,.activate]).focused($focused).focusEffectDisabled()
            .overlay(alignment: .bottomLeading) {
                if focused {
                    FocusMark(category: category)
                }
            }
    }
}

private struct FocusMark: View {
    let category: Bool

    var body: some View {
        Group {
            if category {
                Capsule().fill(BoardPalette.secondaryText).frame(width: 22, height: 1.5)
            } else {
                RoundedRectangle(cornerRadius: 5).strokeBorder(boardAccent, lineWidth: 1.5)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

extension View {
    func taskKeyboardTarget(_ id: TaskFocusID?, enabled: Bool = true, fallback: FocusState<Bool>.Binding? = nil) -> some View {
        modifier(TaskKeyboardTarget(id: id, enabled: enabled, fallback: fallback))
    }
    func boardControlFocus(_ enabled: Bool = true, category: Bool = false) -> some View {
        modifier(BoardControlFocus(enabled: enabled, category: category))
    }
}
