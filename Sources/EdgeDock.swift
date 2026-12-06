import AppKit
import ApplicationServices
import SwiftUI

struct EdgeGeometry {
    static let stripWidth:CGFloat=24
    static func frames(visible:CGRect,expandedWidth:CGFloat?)->(dock:CGRect,left:CGRect)? {
        guard visible.width.isFinite,visible.height.isFinite,visible.minX.isFinite,visible.minY.isFinite,visible.width>=284,visible.height>=60 else { return nil }
        let allowed=max(stripWidth,visible.width-260)
        let width=expandedWidth.map { min(max($0.isFinite ? $0:355,260), min(560,allowed)) } ?? stripWidth
        let left=CGRect(x:visible.minX,y:visible.minY,width:visible.width-width,height:visible.height)
        return (CGRect(x:left.maxX,y:visible.minY,width:width,height:visible.height),left)
    }
    static func axRect(_ rect:CGRect,primaryTop:CGFloat)->CGRect {
        CGRect(x:rect.minX,y:primaryTop-rect.maxY,width:rect.width,height:rect.height)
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
func runDockTests() {
    let screen=CGRect(x:-1500,y:28,width:1470,height:920)
    let collapsed=EdgeGeometry.frames(visible:screen,expandedWidth:nil)!
    let expanded=EdgeGeometry.frames(visible:screen,expandedWidth:355)!
    precondition(collapsed.dock.width==24 && expanded.dock.width==355)
    for f in [collapsed,expanded] {
        precondition(f.dock.maxX==screen.maxX && f.left.maxX==f.dock.minX)
        precondition(f.left.width+f.dock.width==screen.width && f.dock.height==screen.height)
    }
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
    print("PASS dock geometry: window growth and shrink round trip, exact adjacency, display coordinates and invalid display guard")
}

struct EdgeTab: View {
    @ObservedObject var timer:CountdownStore
    let open:()->Void
    @State private var hover=false
    var body:some View {
        Button(action:open) {
            ZStack {
                RoundedRectangle(cornerRadius:9).fill(Color(red:0.075,green:0.09,blue:0.11).opacity(0.94))
                RoundedRectangle(cornerRadius:9).strokeBorder(Color.white.opacity(hover ? 0.18:0.08),lineWidth:1)
                Capsule().fill((timer.state.finished ? Color.orange:mint).opacity(hover ? 0:0.7)).frame(width:3,height:timer.indicate ? 58:40)
                Image(systemName:"chevron.left").font(.system(size:13,weight:.semibold))
                    .foregroundStyle(mint).opacity(hover ? 1:0)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.vertical,2).padding(.leading,1)
         .onHover { hover=$0 }
         .help("לחיצה להרחבת הלוח").accessibilityLabel(timer.state.finished ? "הטיימר הסתיים. הרחבת לוח המשימות":"הרחבת לוח המשימות")
    }
}

@MainActor final class EdgeWindowManager {
    struct Neighbor {
        let window: AXUIElement
        let pid: pid_t
    }

    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private var timer:Timer?
    private var activationObserver: NSObjectProtocol?
    private var previous: Neighbor?
    private var lastAttempt:AXUIElement?
    private var lastTarget:CGRect?
    private var activePID:pid_t?
    private var latestTrusted:Bool?
    private var provisionedBaseline=false
    var placement:((CGRect,CGRect)->Void)?
    var trustChanged:((Bool)->Void)?
    let geometry:()->(area:CGRect,screen:CGRect)?
    init(geometry:@escaping ()->(area:CGRect,screen:CGRect)?) { self.geometry=geometry }

    func start() {
        guard timer==nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != self.ownPID, self.refreshTrust() else { return }
                _ = self.rememberFocusedWindow(in: app)
            }
        }
        tick()
        timer=Timer.scheduledTimer(withTimeInterval:0.85,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }
    func stop() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        timer?.invalidate();timer=nil;previous=nil;lastAttempt=nil;lastTarget=nil
        activePID=nil;provisionedBaseline=false;latestTrusted=nil
    }
    func openAccessibilitySettings() -> Bool {
        guard !refreshTrust(), let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return false
        }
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
    private func focusedWindow(in pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.18)
        guard let raw = read(app, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
    private func rememberFocusedWindow(in app: NSRunningApplication) -> Neighbor? {
        let pid = app.processIdentifier
        if activePID != pid {
            activePID = pid
            lastAttempt = nil
            lastTarget = nil
        }
        previous = nil
        if !ignored(app), let window = focusedWindow(in: pid) {
            previous = Neighbor(window: window, pid: pid)
        }
        return previous
    }
    func captureNeighbor() -> Neighbor? {
        guard refreshTrust(), let app = NSWorkspace.shared.frontmostApplication else { return nil }
        guard app.processIdentifier == ownPID else { return rememberFocusedWindow(in: app) }
        guard let previous else { return nil }
        if let focused = focusedWindow(in: previous.pid) {
            return Neighbor(window: focused, pid: previous.pid)
        }
        return previous
    }
    private func read(_ element:AXUIElement,_ name:String)->CFTypeRef? {
        var raw:CFTypeRef?
        return AXUIElementCopyAttributeValue(element,name as CFString,&raw) == .success ? raw:nil
    }
    private func flag(_ element:AXUIElement,_ name:String)->Bool {
        (read(element,name) as? NSNumber)?.boolValue ?? false
    }
    private func rect(_ element:AXUIElement)->CGRect? {
        guard let p=read(element,kAXPositionAttribute),CFGetTypeID(p)==AXValueGetTypeID(),
              let s=read(element,kAXSizeAttribute),CFGetTypeID(s)==AXValueGetTypeID() else { return nil }
        var origin=CGPoint.zero,size=CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&origin),AXValueGetValue(s as! AXValue,.cgSize,&size),
              [origin.x,origin.y,size.width,size.height].allSatisfy({$0.isFinite}),
              size.width>0,size.height>0 else { return nil }
        return CGRect(origin:origin,size:size)
    }
    private func canSet(_ e:AXUIElement,_ key:String)->Bool {
        var yes=DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e,key as CFString,&yes) == .success && yes.boolValue
    }
    private func resize(_ e:AXUIElement,_ to:CGSize)->Bool {
        var size=to
        guard let value=AXValueCreate(.cgSize,&size) else { return false }
        return AXUIElementSetAttributeValue(e,kAXSizeAttribute as CFString,value) == .success
    }
    private func move(_ e:AXUIElement,_ to:CGPoint)->Bool {
        var point=to
        guard let value=AXValueCreate(.cgPoint,&point) else { return false }
        return AXUIElementSetAttributeValue(e,kAXPositionAttribute as CFString,value) == .success
    }
    private func closeTo(_ a:CGRect,_ b:CGRect,tolerance:CGFloat=3)->Bool {
        abs(a.minX-b.minX)<=tolerance && abs(a.minY-b.minY)<=tolerance &&
            abs(a.width-b.width)<=tolerance && abs(a.height-b.height)<=tolerance
    }
    private func onscreen(_ pid:pid_t,_ frame:CGRect)->Bool {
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
        guard refreshTrust(), let spaces = geometry(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ownPID, let neighbor = rememberFocusedWindow(in: app) else { return }
        if !provisionedBaseline {
            provisionedBaseline = true
            lastAttempt = neighbor.window
            lastTarget = spaces.area
            return
        }
        if let existing = lastAttempt, CFEqual(existing, neighbor.window), lastTarget == spaces.area { return }
        fit(neighbor, area: spaces.area, screen: spaces.screen)
    }
    func fitCaptured(_ neighbor: Neighbor?) {
        guard let neighbor, refreshTrust(), let spaces = geometry(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid == ownPID || pid == neighbor.pid else { return }
        provisionedBaseline = true
        fit(neighbor, area: spaces.area, screen: spaces.screen)
    }
    private func fit(_ neighbor: Neighbor, area: CGRect, screen: CGRect) {
        let target = neighbor.window
        lastAttempt=target;lastTarget=area
        guard (read(target,kAXRoleAttribute) as? String)==kAXWindowRole,
              (read(target,kAXSubroleAttribute) as? String)==kAXStandardWindowSubrole,
              !flag(target,"AXFullScreen"),!flag(target,kAXMinimizedAttribute),!flag(target,"AXModal"),
              canSet(target,kAXPositionAttribute),canSet(target,kAXSizeAttribute),
              let original = rect(target), !closeTo(original, area),
              screen.contains(CGPoint(x: original.midX, y: original.midY)), onscreen(neighbor.pid, original) else { return }
        let moveWindow: (CGPoint) -> Bool = { self.move(target, $0) }
        let resizeWindow: (CGSize) -> Bool = { self.resize(target, $0) }
        if EdgeGeometry.applyFrame(area, from: original, move: moveWindow, resize: resizeWindow),
           let placed = rect(target), closeTo(placed, area, tolerance: 5) {
            placement?(original, placed)
        } else if let changed = rect(target), !closeTo(changed, original) {
            _ = EdgeGeometry.applyFrame(original, from: changed, move: moveWindow, resize: resizeWindow)
        }
    }
}
