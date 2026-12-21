import Foundation
import Observation

/// Downloads a new version of TalkTrack, checks it and puts it in place of the
/// running app. The installed copy changes only in `replace()`, in one step; a
/// failure before or during it leaves that copy as it was.
@MainActor @Observable public final class UpdateInstaller {
    public enum State: Equatable, Sendable {
        case idle, downloading(Double), checking, ready(String), failed(String)
    }

    /// The steps that touch the network, disk images and signatures.
    public struct Tools: Sendable {
        /// Downloads into a file, reporting the share done.
        public var fetch: @Sendable (_ url: URL, _ destination: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
            = { try await UpdateDownload.run($0, to: $1, progress: $2) }
        /// Accepts only a disk image signed by the team and notarized by Apple.
        public var checkImage: @Sendable (_ image: URL, _ team: String) throws -> Void
            = { try CodeSignature.check($0, team: $1, notarized: true) }
        /// Copies the app out of the disk image into the folder.
        public var unpack: @Sendable (_ image: URL, _ folder: URL) async throws -> URL
            = { try await DiskImage.copyApp(from: $0, to: $1) }
        /// Accepts only this application signed by the team.
        public var checkApp: @Sendable (_ app: URL, _ team: String) throws -> Void
            = { try CodeSignature.check($0, team: $1, identifier: UpdateInstaller.bundleIdentifier) }

        public init() {}
    }

    public nonisolated static let bundleIdentifier = "local.talktrack.app"

    /// The copy that will be replaced.
    public let app: URL
    public let currentVersion: String
    public private(set) var state = State.idle

    /// Developer ID team of the running copy, which must also have signed the
    /// new version. Development and ad-hoc builds have none and never replace themselves.
    @ObservationIgnored private let team: String?
    @ObservationIgnored private let tools: Tools
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The temporary folder of the update, on the disk of the app.
    @ObservationIgnored private var folder: URL?
    /// The checked new app inside `folder`.
    @ObservationIgnored private var staged: URL?

    public init(app: URL, currentVersion: String, team: String?, tools: Tools = Tools()) {
        self.app = app; self.currentVersion = currentVersion; self.team = team; self.tools = tools
    }

    /// Whether this copy can replace itself: a published build in a folder where
    /// it may be changed. Otherwise the user installs the update from the disk image.
    public func canInstall(_ update: AvailableUpdate) -> Bool {
        team != nil && update.sha256 != nil && update.downloadURL?.scheme == "https"
            && !app.path.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: app.path)
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    public var isWorking: Bool {
        switch state {
        case .downloading, .checking: true
        case .idle, .ready, .failed: false
        }
    }

    /// Downloads and checks the update; `finished` is called when it is ready or
    /// has failed, not when it was stopped.
    public func prepare(_ update: AvailableUpdate, finished: @escaping @MainActor () -> Void = {}) {
        guard !isWorking, canInstall(update), let team, let url = update.downloadURL, let sha256 = update.sha256 else { return }
        discard()
        state = .downloading(0)
        let tools = tools, app = app, current = currentVersion
        task = Task {
            do {
                // On the disk of the app, so the new copy takes its place in one step.
                let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
                self.folder = folder
                let image = folder.appendingPathComponent("TalkTrack.dmg")
                try await tools.fetch(url, image) { share in
                    Task { @MainActor in if case .downloading = self.state { self.state = .downloading(share) } }
                }
                try Task.checkCancellation()
                state = .checking
                let new = try await Self.unpackChecked(image, sha256: sha256, version: update.version, newerThan: current,
                                                       team: team, in: folder, tools: tools)
                try Task.checkCancellation()
                staged = new
                (state, task) = (.ready(update.version), nil)
                finished()
            } catch {
                removeFiles()
                let stopped = Task.isCancelled
                (state, task) = (stopped ? .idle : .failed(Self.text(error)), nil)
                if !stopped { finished() }
            }
        }
    }

    public func cancel() { task?.cancel() }

    /// Forgets the prepared copy and any temporary files.
    public func discard() {
        removeFiles()
        if case .ready = state { state = .idle }
    }

    /// Puts the prepared copy in place of the running one. Call it only when
    /// everything is saved and the app is about to exit.
    public func replace() throws {
        guard let staged else { throw UpdateInstallError.notPrepared }
        do {
            try Self.exchange(app, with: staged)
        } catch {
            discard()
            state = .failed(Self.text(error))
            throw error
        }
        discard() // Now the folder holds the previous version.
    }

    private func removeFiles() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        (folder, staged) = (nil, nil)
    }

    private static func text(_ error: any Error) -> String { "Could not update: \(error.localizedDescription)" }

    @concurrent private nonisolated static func unpackChecked(_ image: URL, sha256: String, version: String, newerThan current: String,
                                                              team: String, in folder: URL, tools: Tools) async throws -> URL {
        guard try UpdateDownload.sha256(of: image) == sha256.lowercased() else { throw UpdateInstallError.damaged }
        try tools.checkImage(image, team)
        let app = try await tools.unpack(image, folder)
        // The copy that will be installed is checked, not the one in the image.
        try tools.checkApp(app, team)
        let info = info(of: app)
        guard let found = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init),
              let expected = AppVersion(version), let running = AppVersion(current),
              found == expected, found > running else { throw UpdateInstallError.wrongVersion }
        if let minimum = info?["LSMinimumSystemVersion"] as? String, let needed = AppVersion(minimum), needed > .system {
            throw UpdateInstallError.needsNewerSystem(minimum)
        }
        return app
    }

    /// Read from the file: `Bundle` remembers what it saw at a path.
    private nonisolated static func info(of app: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    nonisolated static func version(of app: URL) -> String? { info(of: app)?["CFBundleShortVersionString"] as? String }

    /// Swaps the two in one step, so there is always an app in place.
    private nonisolated static func exchange(_ app: URL, with new: URL) throws {
        if renamex_np(app.path, new.path, UInt32(RENAME_SWAP)) == 0 { return }
        let code = errno
        // Disks without the swap: Foundation keeps the original until the new copy is there.
        guard code == ENOTSUP || code == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        _ = try FileManager.default.replaceItemAt(app, withItemAt: new)
    }
}

extension AppVersion {
    /// The running macOS.
    static var system: AppVersion {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return AppVersion("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")!
    }
}

public enum UpdateInstallError: Error, LocalizedError, Equatable {
    case notPrepared, damaged, untrusted, wrongVersion, unreadableImage
    case needsNewerSystem(String), server(Int)

    public var errorDescription: String? {
        switch self {
        case .notPrepared: "The new version is not downloaded yet."
        case .damaged: "The downloaded file is incomplete or damaged."
        case .untrusted: "The downloaded file is not signed by the developer of TalkTrack or not notarized by Apple."
        case .wrongVersion: "The downloaded file holds another version."
        case .unreadableImage: "The disk image could not be opened."
        case .needsNewerSystem(let version): "The new version needs macOS \(version) or later."
        case .server(let code): "GitHub answered with status \(code)."
        }
    }
}
