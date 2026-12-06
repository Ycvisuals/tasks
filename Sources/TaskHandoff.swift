import AppKit
import SwiftUI
import Darwin

struct TaskHandoffRequest:Codable {
    let schemaVersion:Int
    let id:UUID
    let listID:String
    let taskID:String
    let text:String
    let revision:Int
    let createdAt:Date

    static func validatedText(_ text:String)->String? {
        let clean=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty,clean.utf8.count<=8000,clean.count<=2000,
            !clean.unicodeScalars.contains(where:{ ($0.value < 32 && $0.value != 10) || $0.value == 127 }) else { return nil }
        return clean
    }

    static func codexURL(text:String)->URL? {
        guard let value=validatedText(text) else { return nil }
        var components=URLComponents()
        components.scheme="codex";components.host="threads";components.path="/new"
        let prompt="עזור לי לקדם את המשימה הבאה. התחל בצעד מעשי, בבירור או בטיוטה. אל תשלח הודעות, תבצע רכישות או תבצע שינויים חיצוניים או בלתי הפיכים בלי אישור.\n\nהמשימה: "+value
        components.queryItems=[URLQueryItem(name:"prompt",value:prompt)]
        return components.url
    }

    func enqueue(in directory:URL)throws {
        let fm=FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,
                               attributes:[.posixPermissions:0o700])
        let attrs=try fm.attributesOfItem(atPath:directory.path)
        guard (attrs[.type] as? FileAttributeType) == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value==geteuid(),
              ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777)&0o077==0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let url=directory.appendingPathComponent(id.uuidString.lowercased()+".json")
        try editEncoder().encode(self).write(to:url,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
}

struct TaskHandoffButton:View {
    let task:PageTask
    let listID:String
    let revision:Int
    let visible:Bool
    @State private var status:String?
    @State private var showStatus=false
    var body:some View {
        Menu {
            Button("Dot") { openDot() }
            Button("Codex") { openCodex() }
        } label: {
            Image(systemName:"bubble.left").boardFont(10).foregroundStyle(.secondary)
                .frame(width:21,height:21).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
         .help("עזרה עם המשימה").accessibilityLabel("עזרה עם המשימה")
         .disabled(isRendering || task.missingSource || task.conflict || task.completed)
         .boardControlFocus(visible && !isRendering && !task.missingSource && !task.conflict && !task.completed)
         .opacity(visible ? 1:0).allowsHitTesting(visible).accessibilityHidden(!visible)
         .alert(status ?? "לא ניתן לפתוח שיחה",isPresented:$showStatus) { Button("אישור",role:.cancel) {} }
    }
    private func openCodex() {
        guard let url=TaskHandoffRequest.codexURL(text:task.text),NSWorkspace.shared.open(url) else {
            status="לא הצלחתי לפתוח את Codex";showStatus=true;return
        }
    }
    private func openDot() {
        guard let text=TaskHandoffRequest.validatedText(task.text),UUID(uuidString:task.id) != nil,UUID(uuidString:listID) != nil else {
            status="לא ניתן להעביר את המשימה";showStatus=true;return
        }
        let request=TaskHandoffRequest(schemaVersion:1,id:UUID(),listID:listID,taskID:task.id,text:text,revision:revision,createdAt:Date())
        do {
            try request.enqueue(in:root.appendingPathComponent("dot-handoffs",isDirectory:true))
            if let dots=URL(string:"codex://dots") { _=NSWorkspace.shared.open(dots) }
            status="המשימה הועברה ל־Dot. התשובה תופיע בצ׳אט עם Dot אחרי הסנכרון.";showStatus=true
        } catch {
            status="המשימה לא הועברה. נסה שוב.";showStatus=true
        }
    }
}

func runTaskHandoffTests() throws {
    let temp=FileManager.default.temporaryDirectory.appendingPathComponent("dot-handoff-test-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:temp) }
    let subject="בדיקה & # + %? 60 דקות"
    let url=TaskHandoffRequest.codexURL(text:subject)!
    let parts=URLComponents(url:url,resolvingAgainstBaseURL:false)!
    precondition(parts.scheme=="codex" && parts.host=="threads" && parts.path=="/new")
    precondition(parts.queryItems?.count==1 && parts.queryItems?.first?.value?.hasSuffix("המשימה: "+subject)==true)
    precondition(TaskHandoffRequest.codexURL(text:"")==nil && TaskHandoffRequest.codexURL(text:"\u{7}")==nil)
    let req=TaskHandoffRequest(schemaVersion:1,id:UUID(),listID:UUID().uuidString,taskID:UUID().uuidString,text:subject,revision:11,createdAt:Date())
    try req.enqueue(in:temp)
    let files=try FileManager.default.contentsOfDirectory(atPath:temp.path)
    precondition(files==[req.id.uuidString.lowercased()+".json"])
    let copied=try editDecoder().decode(TaskHandoffRequest.self,from:Data(contentsOf:temp.appendingPathComponent(files[0])))
    precondition(copied.text==subject && copied.revision==11)
    print("PASS task handoff: scoped prompt, safe URL encoding and private queue")
}
