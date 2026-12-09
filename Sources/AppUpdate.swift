import AppKit
import Darwin

private struct UpdateOffer: Codable {
    let source: URL
    let release: ReleaseVersion
    let identity: String
}

private struct DailyUpdateCheck: Codable {
    let date: Date
    let offer: UpdateOffer?
    let failure: String?

    func covers(_ now: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Jerusalem") ?? .current
        return calendar.isDate(date, inSameDayAs: now)
    }
}

@MainActor final class AppUpdates: NSObject {
    private let directory: URL
    private let bundle: URL
    private let canRestart: () -> Bool
    private let installed: ReleaseVersion
    private let inbox: URL
    private let checkReceipt: URL
    private var lastCheck: DailyUpdateCheck?
    private var offer: UpdateOffer?
    private var checking = false
    private var installing = false
    private var status = "Checking for updates…"
    private var timer: Timer?

    init(directory: URL, canRestart: @escaping () -> Bool) throws {
        self.directory = directory
        self.canRestart = canRestart
        bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        installed = try ReleaseVersion(bundleURL: bundle)
        _ = try SignedUpdate.publicKey(in: bundle)
        inbox = directory.appendingPathComponent("current.batsad-update")
        checkReceipt = directory.appendingPathComponent("daily-check.json")
        super.init()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let bytes = try? Data(contentsOf: checkReceipt),
           let receipt = try? JSONDecoder().decode(DailyUpdateCheck.self, from: bytes) {
            lastCheck = receipt
            let available = receipt.offer.flatMap { update in
                update.source == inbox && update.release.bundleID == installed.bundleID &&
                update.release.build > installed.build ? update : nil
            }
            display(available, failure: receipt.failure.map { _ in "The last update check couldn’t finish." })
        }
        checkIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wakeForUpdateCheck(_:)),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
    }

    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Update", action: #selector(update), keyEquivalent: "")
        item.target = self
        item.isEnabled = !checking && !installing
        item.toolTip = checking ? "Checking for updates…" : status
        return item
    }

    @objc private func wakeForUpdateCheck(_ notification: Notification) { checkIfDue() }

    private func checkIfDue() {
        let now = Date()
        guard lastCheck?.covers(now) != true else { return }
        check(automaticDate: now)
    }

    @objc private func update() { check() }

    private func check(automaticDate: Date? = nil) {
        guard !checking && !installing else { return }
        checking = true
        let source = inbox
        let bundle = bundle
        let installed = installed
        Task {
            let result = await Task.detached {
                Result { () throws -> UpdateOffer? in
                    guard FileManager.default.fileExists(atPath: source.path) else { return nil }
                    let package = try SignedUpdate.read(from: source)
                    let release = try package.verify(key: SignedUpdate.publicKey(in: bundle), bundleID: installed.bundleID)
                    guard release.build > installed.build else { return nil }
                    return UpdateOffer(source: source, release: release, identity: package.identity)
                }
            }.value
            checking = false
            let update: UpdateOffer?
            let failure: String?
            switch result {
            case .success(let found):
                update = found
                failure = nil
            case .failure(let error):
                update = nil
                failure = (error as? UpdateFailure)?.localizedDescription ?? UpdateFailure.invalidPackage.localizedDescription
            }
            display(update, failure: failure)
            if let date = automaticDate {
                let receipt = DailyUpdateCheck(date: date, offer: update, failure: failure)
                lastCheck = receipt
                do {
                    try JSONEncoder().encode(receipt).write(to: checkReceipt, options: .atomic)
                } catch {
                    status += " The check time couldn’t be saved."
                }
            } else {
                showResult()
            }
        }
    }

    private func display(_ update: UpdateOffer?, failure: String?) {
        offer = update
        status = failure ?? update.map { "Batsad \($0.release.version) is available." }
            ?? "No update is available. You’re running Batsad \(installed.version)."
    }

    private func showResult() {
        let candidate = offer
        let alert = NSAlert()
        if let candidate {
            alert.messageText = "Update to Batsad \(candidate.release.version)?"
            let failed = FileManager.default.fileExists(atPath: directory.appendingPathComponent("last-install-error.txt").path)
            alert.informativeText = (failed ? "The previous installation didn’t finish. " : "")
                + "Batsad will restart to install the update."
            alert.addButton(withTitle: "Update and Restart")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = "Update Batsad"
            alert.informativeText = status
            alert.addButton(withTitle: "OK")
        }
        present(alert) { [weak self] response in
            if response == .alertFirstButtonReturn, let candidate { self?.install(candidate) }
        }
    }

    private func install(_ offer: UpdateOffer) {
        guard !installing else { return }
        guard canRestart() else {
            let alert = NSAlert()
            alert.messageText = "Finish editing before updating"
            alert.informativeText = "Save or close the editor, then choose Update again."
            alert.addButton(withTitle: "OK")
            present(alert)
            return
        }
        guard FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path),
              let executable = Bundle.main.executableURL else {
            status = UpdateFailure.installation.localizedDescription
            self.offer = nil
            showResult()
            return
        }
        let installer = Process()
        installer.executableURL = executable
        installer.arguments = ["--apply-batsad-update", String(getpid()), offer.source.path, offer.identity]
        installer.standardOutput = FileHandle.nullDevice
        installer.standardError = FileHandle.nullDevice
        do {
            try installer.run()
            installing = true
            installer.terminationHandler = { [weak self] _ in
                Task { @MainActor in self?.installing = false }
            }
            NSApp.terminate(nil)
        } catch {
            status = UpdateFailure.installation.localizedDescription
            self.offer = nil
            showResult()
        }
    }

    private func present(_ alert: NSAlert, response: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                if let window = NSApp.keyWindow, window.isVisible, window.attachedSheet == nil {
                    alert.beginSheetModal(for: window, completionHandler: response)
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    response(alert.runModal())
                }
            }
        }
    }
}

enum AppUpdateInstaller {
    @MainActor static func run(parent: pid_t, packageURL: URL, identity: String, directory: URL) async {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let errorFile = directory.appendingPathComponent("last-install-error.txt")
        do {
            let prepared = try await Task.detached {
                try PreparedUpdate(bundle: bundle, packageURL: packageURL, identity: identity)
            }.value
            try await install(prepared, after: parent)
            try? FileManager.default.removeItem(at: errorFile)
        } catch {
            let message = (error as? UpdateFailure)?.localizedDescription ?? UpdateFailure.installation.localizedDescription
            try? message.write(to: errorFile, atomically: true, encoding: .utf8)
            if (try? await waitForExit(parent)) != nil { _ = try? await launch(bundle) }
        }
    }

    @MainActor private static func waitForExit(_ pid: pid_t) async throws {
        for _ in 0..<80 {
            if kill(pid, 0) == -1 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(125))
        }
        throw UpdateFailure.appInUse
    }

    @MainActor private static func install(_ prepared: PreparedUpdate, after parent: pid_t) async throws {
        var keepBackup = false
        defer {
            if !keepBackup { try? FileManager.default.removeItem(at: prepared.staging) }
        }
        try await waitForExit(parent)
        let lock = open(prepared.bundle.deletingLastPathComponent().appendingPathComponent(".batsad-update.lock").path,
                        O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw UpdateFailure.installation }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw UpdateFailure.appInUse }
        guard try ReleaseVersion(bundleURL: prepared.bundle) == prepared.previous else { throw UpdateFailure.version }
        let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: prepared.previous.bundleID)
            .contains { $0.processIdentifier != getpid() && !$0.isTerminated }
        guard !isRunning else { throw UpdateFailure.appInUse }
        try swap(prepared.bundle, prepared.candidate)
        keepBackup = true
        do {
            let app = try await launch(prepared.bundle)
            try await Task.sleep(for: .milliseconds(500))
            guard !app.isTerminated else { throw UpdateFailure.installation }
        } catch {
            try swap(prepared.bundle, prepared.candidate)
            keepBackup = false
            throw error
        }
        try? FileManager.default.moveItem(at: prepared.candidate,
            to: prepared.staging.appendingPathComponent("Previous.bundle-backup"))
    }

    @MainActor private static func launch(_ url: URL) async throws -> NSRunningApplication {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    private static func swap(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateFailure.installation }
    }
}

private struct PreparedUpdate {
    let bundle: URL
    let staging: URL
    let candidate: URL
    let previous: ReleaseVersion

    init(bundle: URL, packageURL: URL, identity: String) throws {
        self.bundle = bundle
        previous = try ReleaseVersion(bundleURL: bundle)
        let key = try SignedUpdate.publicKey(in: bundle)
        let update = try SignedUpdate.read(from: packageURL)
        guard update.identity == identity else { throw UpdateFailure.signature }
        let release = try update.verify(key: key, bundleID: previous.bundleID)
        guard release.build > previous.build else { throw UpdateFailure.version }
        let name = previous.bundleID == "local.dot.progress.fixture" ? "Batsad Fixture.app" : "Batsad.app"
        staging = bundle.deletingLastPathComponent().appendingPathComponent(".batsad-update-" + UUID().uuidString)
        candidate = staging.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let archive = staging.appendingPathComponent("update.zip")
            try update.archive.write(to: archive, options: .withoutOverwriting)
            try runUpdateTool("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path])
            try FileManager.default.removeItem(at: archive)
            guard try ReleaseVersion(bundleURL: candidate) == release,
                  try SignedUpdate.publicKey(in: candidate).rawRepresentation == key.rawRepresentation else {
                throw UpdateFailure.invalidPackage
            }
            try runUpdateTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidate.path])
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }
}
