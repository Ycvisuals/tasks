import SwiftUI

let focusTaskSearch = Notification.Name("dotProgress.focusTaskSearch")
let addTaskShortcut = Notification.Name("dotProgress.addTaskShortcut")
let addTaskSibling = Notification.Name("dotProgress.addTaskSibling")

struct TaskDraftPosition: Equatable {
    let parentID: String?
    let afterID: String?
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
    case more(String)
    case completed(String)
    case search

    var listID: String? {
        switch self {
        case .list(let id), .more(let id), .completed(let id): return id
        case .row(let pin), .pinnedRow(let pin): return pin.listID
        case .pins, .search: return nil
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
                .overlay {
                    if navigation.focus.wrappedValue == id && enabled {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(mint, lineWidth: 1.5)
                            .allowsHitTesting(false).accessibilityHidden(true)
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
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focusable(enabled, interactions:[.edit,.activate]).focused($focused).focusEffectDisabled()
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(mint, lineWidth: 1.5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

extension View {
    func taskKeyboardTarget(_ id: TaskFocusID?, enabled: Bool = true, fallback: FocusState<Bool>.Binding? = nil) -> some View {
        modifier(TaskKeyboardTarget(id: id, enabled: enabled, fallback: fallback))
    }
    func boardControlFocus(_ enabled: Bool = true) -> some View {
        modifier(BoardControlFocus(enabled: enabled))
    }
}
