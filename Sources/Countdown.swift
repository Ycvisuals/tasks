import AppKit
import SwiftUI
import Combine

struct CountdownState:Codable,Equatable {
    var deadline:Date?=nil
    var paused:TimeInterval?=nil
    var finished=false
    static let maximum=23*3600+59*60+59
    static let presets=[10,30,60]
    var valid:Bool {
        guard deadline?.timeIntervalSinceReferenceDate.isFinite ?? true,
              paused.map({$0.isFinite && $0>0 && $0<=Double(Self.maximum)}) ?? true else { return false }
        return [deadline != nil,paused != nil,finished].filter{$0}.count<=1
    }
    func seconds(at now:Date)->Int {
        let interval=deadline?.timeIntervalSince(now) ?? paused ?? 0
        return interval.isFinite ? Int(ceil(min(Double(Self.maximum),max(0,interval)))):0
    }
    static func duration(hours:String,minutes:String,seconds:String)->Int? {
        func digits(_ string:String,limit:Int)->Int? {
            let clean=string.trimmingCharacters(in:.whitespacesAndNewlines)
            if clean.isEmpty { return 0 }
            guard clean.count<=2,clean.allSatisfy({$0.wholeNumberValue != nil}) else { return nil }
            let number=clean.reduce(0){$0*10+($1.wholeNumberValue ?? 0)}
            return number<=limit ? number:nil
        }
        guard let h=digits(hours,limit:23),let m=digits(minutes,limit:59),let s=digits(seconds,limit:59) else { return nil }
        let value=h*3600+m*60+s
        return value>0 ? value:nil
    }
    static func formatted(_ seconds:Int)->String {
        let s=max(0,seconds)
        return s>=3600 ? String(format:"%d:%02d:%02d",s/3600,s/60%60,s%60):String(format:"%02d:%02d",s/60,s%60)
    }
}

@MainActor final class CountdownStore:ObservableObject {
    @Published private(set) var state=CountdownState()
    @Published private(set) var remaining=0
    private let url:URL?
    private let clock:()->Date
    private let onFinish:()->Void
    private var ticker:Timer?
    init(url:URL?,clock:@escaping ()->Date = { Date() },onFinish:@escaping ()->Void = { NSSound.beep() }) {
        self.url=url;self.clock=clock;self.onFinish=onFinish
        if let url,let bytes=try? Data(contentsOf:url),
           let saved=try? JSONDecoder().decode(CountdownState.self,from:bytes),saved.valid {
            state=saved
            update(notify:false)
            if state.deadline != nil { startTicker() }
        }
    }
    var active:Bool { state.deadline != nil }
    var paused:Bool { state.paused != nil }
    var indicate:Bool { active || paused || state.finished }
    func start(_ seconds:Int) {
        guard !active,!paused,(1...CountdownState.maximum).contains(seconds) else { return }
        set(CountdownState(deadline:clock().addingTimeInterval(Double(seconds))))
        startTicker()
    }
    func pauseOrResume() {
        if let end=state.deadline {
            let left=end.timeIntervalSince(clock())
            if left<=0 { update();return }
            stopTicker()
            set(CountdownState(paused:min(Double(CountdownState.maximum),left)))
        } else if let left=state.paused {
            set(CountdownState(deadline:clock().addingTimeInterval(left)))
            startTicker()
        }
    }
    func reset() { stopTicker();set(CountdownState()) }
    private func set(_ next:CountdownState) {
        state=next;update(notify:false)
        save()
    }
    private func save() {
        if let url,let bytes=try? JSONEncoder().encode(state) {
            try? bytes.write(to:url,options:.atomic)
        }
    }
    func update(notify:Bool=true) {
        let seconds=state.seconds(at:clock())
        if remaining != seconds { remaining=seconds }
        if state.deadline != nil,seconds==0 {
            stopTicker();state=CountdownState(finished:true);save()
            if notify { onFinish() }
        }
    }
    private func startTicker() {
        stopTicker()
        let t=Timer(timeInterval:0.2,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        t.tolerance=0.04;ticker=t;RunLoop.main.add(t,forMode:.common)
    }
    private func stopTicker() { ticker?.invalidate();ticker=nil }
}

struct CountdownButton: View {
    @ObservedObject var timer: CountdownStore
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: timer.indicate ? "stopwatch.fill" : "stopwatch")
                .boardIconFont(13, weight: .medium)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .background(.white.opacity(expanded ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .foregroundStyle(boardAccent)
        .boardControlFocus()
        .help(expanded ? "קיפול הטיימר" : "פתיחת הטיימר")
        .accessibilityLabel("טיימר")
        .accessibilityValue(status)
    }

    private var status: String {
        let disclosure = expanded ? "פתוח" : "מקופל"
        if timer.state.finished { return "הטיימר הסתיים, " + disclosure }
        if timer.active || timer.paused {
            let time = CountdownState.formatted(timer.remaining)
            return (timer.paused ? "מושהה, " : "") + "זמן נותר \(time), " + disclosure
        }
        return disclosure
    }
}

struct CountdownControls: View {
    @ObservedObject var timer:CountdownStore
    @State private var hours=""
    @State private var minutes=""
    @State private var seconds=""
    private var customDuration:Int? { CountdownState.duration(hours:hours,minutes:minutes,seconds:seconds) }
    var body:some View {
        Group {
            if timer.active || timer.paused {
                HStack(spacing: 8) {
                    Text(CountdownState.formatted(timer.remaining)).boardFont(14,weight:.semibold)
                        .monospacedDigit().foregroundStyle(timer.paused ? BoardPalette.secondaryText : boardAccent)
                        .environment(\.layoutDirection,.leftToRight)
                        .accessibilityLabel("זמן נותר").accessibilityValue(CountdownState.formatted(timer.remaining))
                    Spacer(minLength: 2)
                    Button(timer.paused ? "המשך" : "השהה") { timer.pauseOrResume() }
                        .boardControlFocus()
                        .accessibilityLabel(timer.paused ? "המשך טיימר" : "השהה טיימר")
                    ToolButton(symbol:"xmark",help:"ביטול טיימר",active:false) { timer.reset() }
                }
            } else {
                durationControls
            }
        }.padding(.horizontal,9).padding(.vertical,8).frame(maxWidth:.infinity,minHeight:35,alignment:.leading)
            .buttonStyle(CountdownActionStyle())
            .background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:9)).occupiedRegion()
    }
    private var durationControls: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(timer.state.finished ? "הטיימר הסתיים" : "משך הספירה").boardFont(13,weight:.semibold)
            HStack(spacing:5) {
                ForEach(CountdownState.presets,id:\.self) { value in
                    Button("\(value) דק׳") { start(value*60) }
                        .boardControlFocus()
                        .accessibilityLabel("טיימר ל־\(value) דקות")
                }
            }
            HStack(alignment:.bottom,spacing:6) {
                durationField("שעות",value:$hours)
                durationField("דקות",value:$minutes)
                durationField("שניות",value:$seconds)
                Spacer(minLength: 0)
                Button("התחל", action: startCustomDuration)
                    .boardControlFocus(customDuration != nil)
                    .disabled(customDuration==nil)
            }
            .onSubmit(startCustomDuration)
        }
    }
    private func durationField(_ title:String,value:Binding<String>)->some View {
        VStack(alignment:.center,spacing:3) {
            Text(title).boardFont(10).foregroundStyle(.secondary)
            TextField("00",text:value).textFieldStyle(.roundedBorder).multilineTextAlignment(.center)
                .boardFont(NSFont.systemFontSize)
                .frame(width:47).accessibilityLabel(title)
        }
    }
    private func start(_ value:Int) {
        timer.start(value)
        hours = ""
        minutes = ""
        seconds = ""
    }

    private func startCustomDuration() {
        if let customDuration { start(customDuration) }
    }
}

private struct CountdownActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .boardFont(BoardText.caption, weight: .medium)
            .foregroundStyle(enabled ? BoardPalette.text : BoardPalette.secondaryText)
            .padding(.horizontal, 9)
            .frame(minHeight: 28)
            .background(.white.opacity(configuration.isPressed ? 0.18 : 0.09),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

@MainActor func runCountdownTests() {
    let target=FileManager.default.temporaryDirectory.appendingPathComponent("countdown-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:target) }
    var now=Date(timeIntervalSince1970:1000)
    var alerts=0
    let timer=CountdownStore(url:target,clock:{now},onFinish:{alerts+=1})
    precondition(!timer.indicate && timer.remaining==0)
    timer.start(60)
    now+=9.3;timer.update()
    precondition(timer.active && timer.remaining==51)
    timer.pauseOrResume()
    now+=120;timer.update()
    precondition(timer.paused && timer.remaining==51)
    let copy=CountdownStore(url:target,clock:{now},onFinish:{alerts+=1})
    precondition(copy.paused && copy.remaining==51)
    copy.pauseOrResume()
    precondition(copy.active && copy.remaining==51)
    now+=51;copy.update();copy.update()
    precondition(copy.state.finished && copy.remaining==0 && alerts==1)
    copy.reset();precondition(!copy.indicate && copy.remaining==0)
    timer.reset()
    precondition(CountdownState.duration(hours:"",minutes:"25",seconds:"")==1500)
    precondition(CountdownState.duration(hours:"1",minutes:"1",seconds:"1")==3661)
    precondition(CountdownState.duration(hours:"",minutes:"",seconds:"0")==nil)
    precondition(CountdownState.duration(hours:"",minutes:"60",seconds:"")==nil)
    precondition(CountdownState.duration(hours:"",minutes:"a",seconds:"")==nil)
    precondition(CountdownState.presets.map{$0*60}==[600,1800,3600])
    precondition(CountdownState.formatted(3600)=="1:00:00")
    precondition(CountdownState.formatted(3661)=="1:01:01")
    let expired=CountdownStore(url:target,clock:{now},onFinish:{alerts+=1})
    expired.start(2);now+=3
    let fromDisk=CountdownStore(url:target,clock:{now},onFinish:{alerts+=1})
    precondition(fromDisk.state.finished && alerts==1)
    expired.reset()
    print("PASS timer: duration input, real deadline, pause/resume, persistence, expiry with one alert, reset")
}
