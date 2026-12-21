import AppKit
import SwiftUI
import TalkTrackServices

/// Installing a new version from inside TalkTrack: download and check it, ask to
/// restart, save everything, swap the app and open it again.
extension AppModel {
    /// Why TalkTrack cannot restart now; nil when it can.
    var updateBlocker: String? {
        if isCapturing { return "Finish the recording to restart and update." }
        if case .moving = libraryMove { return "Wait until the library has moved to restart and update." }
        if workspace?.importStatus != nil { return "Wait until the import finishes to restart and update." }
        return nil
    }

    /// Announces a new version with its choices.
    func offerUpdate(_ update: AvailableUpdate) {
        let installs = installer.canInstall(update)
        let alert = NSAlert()
        alert.messageText = "TalkTrack \(update.version) is available"
        alert.informativeText = "You have version \(updates.currentVersion). " + (installs
            ? "TalkTrack can download and install it, and asks before restarting. Meetings, models and settings are kept."
            : "Download the new TalkTrack.dmg and drag TalkTrack to Applications to replace this copy. Meetings, models and settings are kept.")
        alert.addButton(withTitle: installs ? "Install Update" : "Download")
        alert.addButton(withTitle: "Release Notes")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn: install(update)
        case .alertSecondButtonReturn: NSWorkspace.shared.open(update.pageURL)
        default: break
        }
    }

    /// Downloads the update and offers to restart. A copy that cannot replace
    /// itself opens the download in the browser.
    func install(_ update: AvailableUpdate) {
        if installer.state == .ready(update.version) { return offerRestart() }
        guard installer.canInstall(update) else {
            NSWorkspace.shared.open(update.downloadURL ?? update.pageURL)
            return
        }
        installer.prepare(update) { [weak self] in
            // A modal run inside the installer's main-actor task would block the main queue.
            AppUpdate.onRunLoop { self?.updatePrepared(update) }
        }
    }

    private func updatePrepared(_ update: AvailableUpdate) {
        // Never over a recording or a dictation: the menu bar and Settings offer it afterwards.
        guard !isCapturing, (dictation?.activity ?? .idle) == .idle else { return }
        switch installer.state {
        case .ready: if updateBlocker == nil { offerRestart() }
        case .failed(let message): showUpdateFailure(message, update: update)
        default: break
        }
    }

    private func offerRestart() {
        guard case .ready(let version) = installer.state else { return }
        NSApp.activate()
        let alert = NSAlert()
        if let updateBlocker {
            alert.messageText = "TalkTrack \(version) is ready to install"
            alert.informativeText = updateBlocker
            alert.runModal()
            return
        }
        alert.messageText = "TalkTrack \(version) is ready to install"
        alert.informativeText = "TalkTrack will close and open again. Meetings, models and settings are kept. An unfinished transcription continues after the restart; a summary or translation in progress has to be started again."
        alert.addButton(withTitle: "Restart and Update")
        alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        restartsForUpdate = true
        AppUpdate.onRunLoop { NSApp.terminate(nil) }
    }

    private func showUpdateFailure(_ message: String, update: AvailableUpdate) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "TalkTrack was not updated"
        alert.informativeText = message + "\n\nThis copy is unchanged. You can try again or install the update by hand."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Release Page")
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(update.pageURL) }
    }

    /// The last step of a confirmed restart, after `prepareToQuit()`: nothing
    /// writes any more. Returns when this copy may exit. When the swap fails, the
    /// unchanged copy opens again.
    func replaceAndReopen() async {
        do { try installer.replace() } catch {
            await AppUpdate.show("TalkTrack was not updated", error.localizedDescription + "\n\nTalkTrack is unchanged and opens again.")
        }
        if let problem = await AppUpdate.reopen(installer.app) {
            await AppUpdate.show("TalkTrack could not be opened again", "\(problem)\n\nOpen it from its folder: \(installer.app.path)")
        }
    }
}

@MainActor enum AppUpdate {
    private static var newCopyReady: (any DispatchSourceSignal)?

    /// Runs `action` from the run loop, outside the main queue. While the app
    /// waits to quit or an alert is open, the run loop turns in the modal mode.
    nonisolated static func onRunLoop(_ action: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common, .modalPanel]) { MainActor.assumeIsolated(action) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    fileprivate static func show(_ title: String, _ text: String) async {
        await withCheckedContinuation { continuation in
            onRunLoop {
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = text
                alert.runModal()
                continuation.resume()
            }
        }
    }

    /// Opens the app at `url` as a new copy that waits until this one has quit
    /// (`OnlyCopy`). Returns what went wrong, or nil once the new copy runs. macOS
    /// reports the launch only when that copy is ready, which is after this one
    /// has quit, so the new copy sends a signal. At most 15 seconds, so Quit never hangs.
    fileprivate static func reopen(_ url: URL) async -> String? {
        let (results, continuation) = AsyncStream.makeStream(of: String?.self)
        signal(OnlyCopy.readySignal, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: OnlyCopy.readySignal, queue: .global())
        source.setEventHandler { @Sendable in continuation.yield(nil) }
        source.resume()
        newCopyReady = source
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [SingleCopy.replacesArgument, "\(ProcessInfo.processInfo.processIdentifier)"]
        #if DEBUG && TALKTRACK_DEVTOOLS
        // The update check runs in a temporary home, which the new copy must keep.
        configuration.environment = ProcessInfo.processInfo.environment.filter { $0.key == "CFFIXED_USER_HOME" }
        #endif
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { @Sendable _, error in
            continuation.yield(error?.localizedDescription)
        }
        let deadline = Task { try await Task.sleep(for: .seconds(15)); continuation.yield(nil) }
        defer { deadline.cancel() }
        for await result in results { return result }
        return nil
    }
}

/// Runs before the app itself starts, so a second copy never opens the library,
/// preferences or a window.
@MainActor enum OnlyCopy {
    /// Sent by the new version to the copy that installed it.
    nonisolated static let readySignal = SIGUSR1

    /// `false`: another copy is working and is now in front.
    static func claim() -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG && TALKTRACK_DEVTOOLS
        // Scripted checks run with options and libraries of their own.
        if arguments.dropFirst().contains(where: { $0.hasPrefix("--") && $0 != SingleCopy.replacesArgument }) { return true }
        #endif
        guard let identifier = Bundle.main.bundleIdentifier else { return true }
        func running(_ copy: NSRunningApplication) -> SingleCopy.Running { .init(pid: copy.processIdentifier, launched: copy.launchDate) }
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
        func copy(_ pid: pid_t) -> NSRunningApplication? { copies.first { $0.processIdentifier == pid } }

        switch SingleCopy.decide(own: running(.current), others: copies.map(running), arguments: arguments) {
        case .start:
            return true
        case .waitFor(let pid):
            // It has saved everything and agreed to quit before it opened this copy.
            kill(pid, readySignal)
            if !waitForExit(of: pid, seconds: 15) { copy(pid)?.forceTerminate() }
            return waitForExit(of: pid, seconds: 5)
        case .giveWay(let pid):
            show(copy(pid))
            return false
        }
    }

    private static func waitForExit(of pid: pid_t, seconds: Double) -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while kill(pid, 0) == 0 {
            if Date() > end { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    /// Opening a running app shows its main window.
    private static func show(_ copy: NSRunningApplication?) {
        guard let copy, let url = copy.bundleURL else { return }
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { @Sendable _, _ in done.signal() }
        if done.wait(timeout: .now() + 3) == .timedOut { copy.activate() }
    }
}

/// Installs the update and shows how far it is (Settings ▸ General ▸ Updates).
struct UpdateButton: View {
    let model: AppModel
    let update: AvailableUpdate

    var body: some View {
        switch model.installer.state {
        case .downloading(let share):
            HStack(spacing: 6) {
                ProgressView(value: share).frame(width: 80)
                    .accessibilityLabel("Downloading TalkTrack \(update.version)")
                Text(share.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit().foregroundStyle(.secondary)
                Button("Cancel") { model.installer.cancel() }
            }
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking…").foregroundStyle(.secondary) }
        case .ready(update.version):
            Button("Restart and Update…") { model.install(update) }
                .disabled(model.updateBlocker != nil)
                .help(model.updateBlocker ?? "Install TalkTrack \(update.version) and open it again")
        case .idle, .failed, .ready:
            Button(model.installer.canInstall(update) ? "Install Update" : "Download") { model.install(update) }
        }
    }
}

/// The update's row in the menu-bar menu.
struct UpdateMenuItem: View {
    let model: AppModel
    let update: AvailableUpdate

    var body: some View {
        switch model.installer.state {
        case .downloading(let share):
            Text("Downloading TalkTrack \(update.version): \(share.formatted(.percent.precision(.fractionLength(0))))")
            Button("Cancel Download") { model.installer.cancel() }
        case .checking:
            Text("Checking TalkTrack \(update.version)…")
        case .ready(update.version):
            Button("Restart to Update to TalkTrack \(update.version)…") { model.install(update) }
                .disabled(model.updateBlocker != nil)
        case .idle, .failed, .ready:
            Button("Update Available: TalkTrack \(update.version)…") { AppUpdate.onRunLoop { model.offerUpdate(update) } }
        }
    }
}
