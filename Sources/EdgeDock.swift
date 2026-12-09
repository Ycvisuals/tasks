import AppKit
import ApplicationServices
import SwiftUI

struct EdgeGeometry {
    static let buttonSize = CGSize(width: 30, height: 46)

    static func frames(visible: CGRect, expandedWidth: CGFloat?) -> (dock: CGRect, left: CGRect)? {
        guard visible.width.isFinite, visible.height.isFinite, visible.minX.isFinite, visible.minY.isFinite,
              visible.width >= 284, visible.height >= 60 else { return nil }
        guard let expandedWidth else {
            let button = CGRect(x: visible.maxX - buttonSize.width, y: visible.midY - buttonSize.height / 2,
                                width: buttonSize.width, height: buttonSize.height)
            return (button, visible)
        }
        let width = min(max(expandedWidth.isFinite ? expandedWidth : 355, 260), min(560, visible.width - 260))
        let left = CGRect(x: visible.minX, y: visible.minY, width: visible.width - width, height: visible.height)
        return (CGRect(x: left.maxX, y: visible.minY, width: width, height: visible.height), left)
    }

    static func axRect(_ rect:CGRect,primaryTop:CGFloat)->CGRect {
        CGRect(x:rect.minX,y:primaryTop-rect.maxY,width:rect.width,height:rect.height)
    }
    static let animationDuration: TimeInterval = 0.24

    static func eased(_ progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, progress))
        return t * t * (3 - 2 * t)
    }

    static func interpolate(_ start: CGRect, _ end: CGRect, progress: Double) -> CGRect {
        let eased = eased(CGFloat(progress))
        return CGRect(x: start.minX + (end.minX - start.minX) * eased,
                      y: start.minY + (end.minY - start.minY) * eased,
                      width: start.width + (end.width - start.width) * eased,
                      height: start.height + (end.height - start.height) * eased)
    }

    static func slideFrame(in bounds: CGRect, hiddenFraction: CGFloat) -> CGRect {
        bounds.offsetBy(dx: bounds.width * min(1, max(0, hiddenFraction)), dy: 0)
    }

    static func applyFrame(_ target: CGRect, from original: CGRect,
                           move: (CGPoint) -> Bool, resize: (CGSize) -> Bool) -> Bool {
        let growing = target.width > original.width || target.height > original.height
        // Some apps limit growth to the space available at the current origin.
        if growing, target.origin != original.origin, !move(target.origin) { return false }
        if target.size != original.size, !resize(target.size) { return false }
        return move(target.origin)
    }
}

@MainActor
final class DockTransition: ObservableObject {
    let panel: NSPanel
    let snapshot: NSImage?
    @Published var collapse: CGFloat
    @Published var reverseOpens: Bool

    init(frame: CGRect, snapshot: NSImage?, collapse: CGFloat, reverseOpens: Bool) {
        self.snapshot = snapshot
        self.collapse = collapse
        self.reverseOpens = reverseOpens
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
    }

    func dismiss() {
        panel.orderOut(nil)
        panel.contentView = nil
    }
}

struct DockSlideView: View {
    @ObservedObject var transition: DockTransition
    @ObservedObject var countdown: CountdownStore
    let reverse: () -> Void

    var body: some View {
        GeometryReader { viewport in
            let frame = EdgeGeometry.slideFrame(in: CGRect(origin: .zero, size: viewport.size),
                                                hiddenFraction: transition.collapse)
            ZStack {
                BoardMaterial()
                if let snapshot = transition.snapshot {
                    Image(nsImage: snapshot).resizable()
                }
            }
            .frame(width: frame.width, height: frame.height)
            .clipShape(RoundedRectangle(cornerRadius: BoardPalette.cornerRadius))
            .offset(x: frame.minX)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
            .overlay(alignment: .trailing) {
                EdgeArrowButton(timer: countdown, opens: transition.reverseOpens, action: reverse)
            }.environment(\.layoutDirection, .leftToRight)
            .ignoresSafeArea()
    }
}

func runDockTests() {
    let screen=CGRect(x:-1500,y:28,width:1470,height:920)
    let collapsed=EdgeGeometry.frames(visible:screen,expandedWidth:nil)!
    let expanded=EdgeGeometry.frames(visible:screen,expandedWidth:355)!
    precondition(collapsed.dock.size == CGSize(width: 30, height: 46))
    precondition(collapsed.dock.maxX == screen.maxX && collapsed.dock.midY == screen.midY)
    precondition(collapsed.left == screen && expanded.dock.width == 355)
    let midway = EdgeGeometry.interpolate(expanded.dock, collapsed.dock, progress: 0.5)
    precondition(abs(midway.maxX - expanded.dock.maxX) < 0.001)
    precondition(EdgeGeometry.interpolate(midway, expanded.dock, progress: 0) == midway)
    precondition(EdgeGeometry.interpolate(midway, expanded.dock, progress: 1) == expanded.dock)
    precondition(expanded.dock.maxX == screen.maxX && expanded.left.maxX == expanded.dock.minX)
    precondition(expanded.left.width + expanded.dock.width == screen.width && expanded.dock.height == screen.height)
    let viewport = CGRect(origin: .zero, size: expanded.dock.size)
    let sliding = EdgeGeometry.slideFrame(in: viewport, hiddenFraction: 0.5)
    let hidden = EdgeGeometry.slideFrame(in: viewport, hiddenFraction: 1)
    precondition(EdgeGeometry.slideFrame(in: viewport, hiddenFraction: 0) == viewport)
    precondition(sliding.size == viewport.size && sliding.minY == viewport.minY)
    precondition(sliding.intersection(viewport).width == viewport.width / 2)
    precondition(hidden.size == viewport.size && hidden.minX == viewport.maxX)
    precondition(EdgeGeometry.axRect(CGRect(x:0,y:0,width:400,height:900),primaryTop:930).minY==30)
    precondition(EdgeGeometry.frames(visible:CGRect(x:0,y:0,width:180,height:900),expandedWidth:355)==nil)
    var main = CGRect(x: screen.minX + 440, y: screen.minY + 20, width: 700, height: 600)
    func fit(_ area: CGRect) -> Bool {
        EdgeGeometry.applyFrame(area, from: main, move: { main.origin = $0; return true }, resize: {
            guard main.origin.x + $0.width <= screen.maxX else { return false }
            main.size = $0
            return true
        })
    }
    precondition(fit(expanded.left) && main == expanded.left)
    precondition(fit(collapsed.left) && main == collapsed.left)
    precondition(fit(expanded.left) && main == expanded.left)
    main = screen
    precondition(fit(expanded.left) && main == expanded.left)
    print("PASS dock geometry: horizontal slide, exact adjacency, display coordinates and invalid display guard")
}

struct EdgeArrowButton: View {
    @ObservedObject var timer: CountdownStore
    let opens: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let label = opens ? "פתיחת הווידג׳ט" : "קיפול הווידג׳ט"
        let finished = opens && timer.state.finished
        Button(action: action) {
            Image(systemName: opens ? "chevron.left" : "chevron.right")
                .flipsForRightToLeftLayoutDirection(false)
                .font(.system(size: 13, weight: .semibold))
                .scaleEffect(x: 1, y: 1.18)
                .foregroundStyle(boardAccent)
                .frame(width: EdgeGeometry.buttonSize.width, height: EdgeGeometry.buttonSize.height)
                .background {
                    BoardMaterial(material: .popover)
                        .overlay(Color(nsColor: .labelColor).opacity(hovered ? 0.10 : 0))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(BoardPalette.border, lineWidth: 0.5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(finished ? "הטיימר הסתיים. " + label : label)
        .help(label)
    }
}

// Observe the physical right edge of the board independently of its RTL layout.
struct DockEdgeHover: NSViewRepresentable {
    let changed: (Bool) -> Void

    final class Probe: NSView {
        var changed: (Bool) -> Void = { _ in }
        private var visible = false
        private var tracking: NSTrackingArea?
        private var inputMonitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self, weak window] event in
                if let self, let window, event.window === window {
                    self.track(event)
                }
                return event
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .mouseMoved],
                                          owner: self, userInfo: nil)
            self.tracking = tracking
            addTrackingArea(tracking)
        }

        override func mouseEntered(with event: NSEvent) { track(event) }
        override func mouseMoved(with event: NSEvent) { track(event) }
        override func mouseExited(with event: NSEvent) { setVisible(false) }

        private func track(_ event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let width = visible ? EdgeGeometry.buttonSize.width : 12
            let over = bounds.contains(point) && point.x >= bounds.maxX - width
            setVisible(over)
        }

        private func setVisible(_ next: Bool) {
            guard visible != next else { return }
            visible = next
            changed(next)
        }

        func stop() {
            if let inputMonitor {
                NSEvent.removeMonitor(inputMonitor)
                self.inputMonitor = nil
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }
}

/// The AX worker checks cancellation between writes to the selected window.
private final class EdgePlacementRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

@MainActor final class EdgeWindowManager {
    struct Neighbor {
        let window: AXUIElement
        let pid: pid_t
    }

    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let queries = DispatchQueue(label: "batsad.foreground-window", qos: .userInitiated)
    private let resizes = DispatchQueue(label: "batsad.neighbor-resize", qos: .userInitiated)
    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var previous: Neighbor?
    private var lastAttempt: AXUIElement?
    private var lastTarget: CGRect?
    private var activePID: pid_t?
    private var latestTrusted: Bool?
    private var provisionedBaseline = false
    private var polling = false
    private var fitRequest: EdgePlacementRequest?
    var placement: ((CGRect, CGRect) -> Void)?
    var trustChanged: ((Bool) -> Void)?
    let geometry: () -> (area: CGRect, screen: CGRect)?

    init(geometry: @escaping () -> (area: CGRect, screen: CGRect)?) { self.geometry = geometry }

    func start() {
        guard timer == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != self.ownPID else { return }
                if self.activePID != app.processIdentifier { self.fitRequest?.cancel() }
                self.withNeighbor { _ in }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.85, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        timer?.invalidate()
        timer = nil
        fitRequest?.cancel()
        fitRequest = nil
        previous = nil
        lastAttempt = nil
        lastTarget = nil
        activePID = nil
        provisionedBaseline = false
        latestTrusted = nil
    }

    func openAccessibilitySettings() -> Bool {
        guard !refreshTrust(), let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return false }
        return NSWorkspace.shared.open(url)
    }

    private func ignored(_ app:NSRunningApplication)->Bool {
        app.activationPolicy != .regular ||
        ["com.apple.systempreferences","com.apple.loginwindow","com.apple.dock","com.apple.notificationcenterui"].contains(app.bundleIdentifier ?? "")
    }
    private func refreshTrust() -> Bool {
        let trusted = AXIsProcessTrusted()
        if latestTrusted != trusted {
            latestTrusted = trusted
            if !trusted {
                fitRequest?.cancel()
                previous = nil
                activePID = nil
                lastAttempt = nil
                lastTarget = nil
                provisionedBaseline = false
            }
            trustChanged?(trusted)
        }
        return trusted
    }
    private nonisolated static func focusedWindow(in pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.12)
        guard let raw = read(app, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    func captureNeighbor() -> Neighbor? {
        guard refreshTrust(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return pid == ownPID || pid == previous?.pid ? previous : nil
    }

    func withNeighbor(_ receive: @escaping (Neighbor?) -> Void) {
        guard refreshTrust(), let app = NSWorkspace.shared.frontmostApplication else { receive(nil); return }
        let foreground = app.processIdentifier
        if foreground != ownPID && activePID != foreground {
            activePID = foreground
            previous = nil
            lastAttempt = nil
            lastTarget = nil
        }
        guard let pid = foreground == ownPID ? previous?.pid : (ignored(app) ? nil : foreground) else {
            receive(nil)
            return
        }
        queries.async { [weak self] in
            let front = EdgeWindowManager.focusedWindow(in: pid).map { Neighbor(window: $0, pid: pid) }
            DispatchQueue.main.async {
                guard let self, self.timer != nil, self.refreshTrust() else { receive(nil); return }
                let current = NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard current == pid || current == self.ownPID, self.activePID == pid else { receive(nil); return }
                if let front { self.previous = front }
                receive(front ?? (current == self.ownPID ? self.previous : nil))
            }
        }
    }

    private nonisolated static func read(_ element:AXUIElement,_ name:String)->CFTypeRef? {
        var raw:CFTypeRef?
        return AXUIElementCopyAttributeValue(element,name as CFString,&raw) == .success ? raw:nil
    }
    private nonisolated static func flag(_ element:AXUIElement,_ name:String)->Bool {
        (read(element,name) as? NSNumber)?.boolValue ?? false
    }
    private nonisolated static func rect(_ element:AXUIElement)->CGRect? {
        guard let p=read(element,kAXPositionAttribute),CFGetTypeID(p)==AXValueGetTypeID(),
              let s=read(element,kAXSizeAttribute),CFGetTypeID(s)==AXValueGetTypeID() else { return nil }
        var origin=CGPoint.zero,size=CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&origin),AXValueGetValue(s as! AXValue,.cgSize,&size),
              [origin.x,origin.y,size.width,size.height].allSatisfy({$0.isFinite}),
              size.width>0,size.height>0 else { return nil }
        return CGRect(origin:origin,size:size)
    }
    private nonisolated static func canSet(_ e:AXUIElement,_ key:String)->Bool {
        var yes=DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e,key as CFString,&yes) == .success && yes.boolValue
    }
    private nonisolated static func resize(_ e:AXUIElement,_ to:CGSize)->Bool {
        var size=to
        guard let value=AXValueCreate(.cgSize,&size) else { return false }
        return AXUIElementSetAttributeValue(e,kAXSizeAttribute as CFString,value) == .success
    }
    private nonisolated static func move(_ e:AXUIElement,_ to:CGPoint)->Bool {
        var point=to
        guard let value=AXValueCreate(.cgPoint,&point) else { return false }
        return AXUIElementSetAttributeValue(e,kAXPositionAttribute as CFString,value) == .success
    }
    private nonisolated static func closeTo(_ a:CGRect,_ b:CGRect,tolerance:CGFloat=3)->Bool {
        abs(a.minX-b.minX)<=tolerance && abs(a.minY-b.minY)<=tolerance &&
            abs(a.width-b.width)<=tolerance && abs(a.height-b.height)<=tolerance
    }
    private nonisolated static func onscreen(_ pid:pid_t,_ frame:CGRect)->Bool {
        guard let windows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else { return false }
        return windows.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value==pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue==0,
                  let data=w[kCGWindowBounds as String] as? [String:Any],
                  let bounds=CGRect(dictionaryRepresentation:data as CFDictionary) else { return false }
            return closeTo(bounds,frame,tolerance:12)
        }
    }
    private func tick() {
        guard !polling, refreshTrust(), geometry() != nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID else { return }
        polling = true
        withNeighbor { [weak self] neighbor in
            guard let self else { return }
            self.polling = false
            guard let neighbor, let spaces = self.geometry() else { return }
            if !self.provisionedBaseline {
                self.provisionedBaseline = true
                self.lastAttempt = neighbor.window
                self.lastTarget = spaces.area
                return
            }
            if let existing = self.lastAttempt, CFEqual(existing, neighbor.window), self.lastTarget == spaces.area { return }
            self.fitCaptured(neighbor, frames: spaces)
        }
    }

    func fitCaptured(_ neighbor: Neighbor?, frames: (area: CGRect, screen: CGRect)? = nil, animated: Bool = false) {
        guard let neighbor, refreshTrust(), let spaces = frames ?? geometry(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid == ownPID || pid == neighbor.pid else { return }
        fitRequest?.cancel()
        let request = EdgePlacementRequest()
        fitRequest = request
        provisionedBaseline = true
        lastAttempt = neighbor.window
        lastTarget = spaces.area
        resizes.async { [weak self] in
            let outcome = EdgeWindowManager.fit(neighbor, area: spaces.area, screen: spaces.screen, request: request, animated: animated)
            DispatchQueue.main.async {
                guard let self, self.fitRequest === request, !request.isCancelled else { return }
                self.fitRequest = nil
                if let (before, after) = outcome { self.placement?(before, after) }
            }
        }
    }

    private nonisolated static func fit(_ neighbor: Neighbor, area: CGRect, screen: CGRect, request: EdgePlacementRequest,
                                        animated: Bool) -> (CGRect, CGRect)? {
        let target = neighbor.window
        _ = AXUIElementSetMessagingTimeout(target, 0.12)
        guard !request.isCancelled, (read(target, kAXRoleAttribute) as? String) == kAXWindowRole,
              (read(target, kAXSubroleAttribute) as? String) == kAXStandardWindowSubrole,
              !flag(target, "AXFullScreen"), !flag(target, kAXMinimizedAttribute), !flag(target, "AXModal"),
              canSet(target, kAXPositionAttribute), canSet(target, kAXSizeAttribute),
              let original = rect(target), !closeTo(original, area),
              screen.contains(CGPoint(x: original.midX, y: original.midY)), onscreen(neighbor.pid, original) else { return nil }
        let moveWindow: (CGPoint) -> Bool = { !request.isCancelled && move(target, $0) }
        let resizeWindow: (CGSize) -> Bool = { !request.isCancelled && resize(target, $0) }
        var previous = original
        if animated {
            let started = ProcessInfo.processInfo.systemUptime
            for frame in 1...4 {
                let delay = EdgeGeometry.animationDuration * Double(frame) / 5
                let remaining = delay - (ProcessInfo.processInfo.systemUptime - started)
                if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
                guard !request.isCancelled else { return nil }
                let next = EdgeGeometry.interpolate(original, area, progress: Double(frame) / 5)
                if !EdgeGeometry.applyFrame(next, from: previous, move: moveWindow, resize: resizeWindow) { break }
                previous = next
            }
        }
        guard !request.isCancelled else { return nil }
        if EdgeGeometry.applyFrame(area, from: rect(target) ?? previous, move: moveWindow, resize: resizeWindow),
           let placed = rect(target), closeTo(placed, area, tolerance: 5) {
            return (original, placed)
        }
        if let changed = rect(target), !closeTo(changed, original), !request.isCancelled {
            _ = EdgeGeometry.applyFrame(original, from: changed, move: moveWindow, resize: resizeWindow)
        }
        return nil
    }
}
