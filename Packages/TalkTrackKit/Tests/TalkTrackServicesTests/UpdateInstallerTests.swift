import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TalkTrackServices

@MainActor @Suite struct UpdateInstallerTests {
    nonisolated static let image = Data("disk image".utf8)
    nonisolated static let sha256 = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()

    nonisolated static func makeApp(_ version: String, minimumSystem: String = "15.0", at app: URL) throws {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimumSystem], format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
    }

    /// Steps without the network, disk images and signatures; the image holds `version`.
    nonisolated static func tools(holding version: String) -> UpdateInstaller.Tools {
        var tools = UpdateInstaller.Tools()
        tools.fetch = { _, file, progress in progress(0.5); try image.write(to: file) }
        tools.checkImage = { _, _ in }
        tools.unpack = { _, folder in
            let app = folder.appending(path: DiskImage.appName)
            try makeApp(version, at: app)
            return app
        }
        tools.checkApp = { _, _ in }
        return tools
    }

    static func update(_ version: String = "1.0.1", sha256: String? = sha256) -> AvailableUpdate {
        AvailableUpdate(version: version, pageURL: URL(string: "https://example.invalid")!, downloadURL: URL(string: "https://example.invalid/TalkTrack.dmg")!, sha256: sha256)
    }

    let folder: URL
    let app: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "UpdateInstallerTests-\(UUID())", directoryHint: .isDirectory)
        app = folder.appending(path: "TalkTrack.app", directoryHint: .isDirectory)
        try Self.makeApp("1.0.0", at: app)
    }

    private func prepared(_ tools: UpdateInstaller.Tools, _ update: AvailableUpdate = update()) async throws -> UpdateInstaller {
        let installer = UpdateInstaller(app: app, currentVersion: "1.0.0", team: "TEAM", tools: tools)
        installer.prepare(update)
        #expect(installer.isWorking)
        while installer.isWorking { try await Task.sleep(for: .milliseconds(5)) }
        return installer
    }

    @Test func theNewVersionTakesThePlaceOnlyWhenAsked() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let installer = try await prepared(Self.tools(holding: "1.0.1"))
        #expect(installer.state == .ready("1.0.1"))
        #expect(UpdateInstaller.version(of: app) == "1.0.0")
        try installer.replace()
        #expect(UpdateInstaller.version(of: app) == "1.0.1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["TalkTrack.app"])
        #expect(throws: UpdateInstallError.notPrepared) { try installer.replace() }
    }

    @Test func aBadDownloadLeavesTheAppAsItWas() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var badImage = Self.tools(holding: "1.0.1"), badApp = badImage, offline = badImage
        badImage.checkImage = { _, _ in throw UpdateInstallError.untrusted }
        badApp.checkApp = { _, _ in throw UpdateInstallError.untrusted }
        offline.fetch = { _, _, _ in throw URLError(.notConnectedToInternet) }
        let cases: [(UpdateInstaller.Tools, AvailableUpdate, String)] = [
            (Self.tools(holding: "1.0.1"), Self.update(sha256: "00"), "damaged"),
            (badImage, Self.update(), "not signed"),
            (badApp, Self.update(), "not signed"),
            (Self.tools(holding: "1.0.2"), Self.update(), "another version"),
            (Self.tools(holding: "1.0.0"), Self.update("1.0.0"), "another version"),
            (offline, Self.update(), "Could not update"),
        ]
        for (tools, update, reason) in cases {
            let installer = try await prepared(tools, update)
            guard case .failed(let message) = installer.state else { Issue.record("\(reason): \(installer.state)"); continue }
            #expect(message.contains(reason))
            #expect(throws: UpdateInstallError.notPrepared) { try installer.replace() }
            #expect(UpdateInstaller.version(of: app) == "1.0.0")
        }
    }

    @Test func aVersionForANewerSystemIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var tools = Self.tools(holding: "1.0.1")
        tools.unpack = { _, folder in
            let app = folder.appending(path: DiskImage.appName)
            try Self.makeApp("1.0.1", minimumSystem: "99.0", at: app)
            return app
        }
        let installer = try await prepared(tools)
        #expect(installer.state == .failed("Could not update: The new version needs macOS 99.0 or later."))
        #expect(UpdateInstaller.version(of: app) == "1.0.0")
    }

    /// The task is created before the wait, so a cancelled download never
    /// reaches an invalidated session.
    @Test func aDownloadCancelledBeforeItStartsThrows() async throws {
        let file = folder.appending(path: "download")
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await UpdateDownload.run(URL(string: "https://example.invalid/TalkTrack.dmg")!, to: file) { _ in }
        }
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aFailedReplacementKeepsTheApp() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = Mutex<URL?>(nil)
        var tools = Self.tools(holding: "1.0.1")
        tools.checkApp = { app, _ in kept.withLock { $0 = app } }
        let installer = try await prepared(tools)
        try FileManager.default.removeItem(at: #require(kept.withLock { $0 }))
        #expect(throws: (any Error).self) { try installer.replace() }
        #expect(UpdateInstaller.version(of: app) == "1.0.0")
        guard case .failed = installer.state else { Issue.record("expected failure"); return }
    }

    @Test func aStoppedDownloadCanBeStartedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var tools = Self.tools(holding: "1.0.1")
        tools.fetch = { _, _, _ in try await Task.sleep(for: .seconds(60)) }
        let installer = UpdateInstaller(app: app, currentVersion: "1.0.0", team: "TEAM", tools: tools)
        installer.prepare(Self.update())
        installer.cancel()
        while installer.isWorking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(installer.state == .idle)
    }

    @Test func localBuildsAndClosedFoldersAreUpdatedByHand() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func can(_ app: URL, team: String? = "TEAM", _ update: AvailableUpdate = Self.update()) -> Bool {
            UpdateInstaller(app: app, currentVersion: "1.0.0", team: team).canInstall(update)
        }
        #expect(can(app))
        #expect(!can(app, team: nil))
        #expect(!can(app, Self.update(sha256: nil)))
        let moved = folder.appending(path: "AppTranslocation/TalkTrack.app")
        try Self.makeApp("1.0.0", at: moved)
        #expect(!can(moved))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(!can(app))
    }

    @Test func unsignedFilesAreNotTrusted() {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(CodeSignature.releaseTeam(of: app) == nil)
        #expect(throws: UpdateInstallError.untrusted) { try CodeSignature.check(app, team: "TEAM") }
        // signed by Apple, but not by the team
        #expect(throws: UpdateInstallError.untrusted) { try CodeSignature.check(URL(filePath: "/System/Applications/Calculator.app"), team: "XG948CSUCR") }
    }

    /// A published `TalkTrack.dmg` through the real steps: `TALKTRACK_UPDATE_DMG=<file> TALKTRACK_UPDATE_TEAM=<team>`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TALKTRACK_UPDATE_DMG"] != nil))
    func aPublishedImageIsInstalled() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let environment = ProcessInfo.processInfo.environment
        let dmg = URL(filePath: try #require(environment["TALKTRACK_UPDATE_DMG"])), team = try #require(environment["TALKTRACK_UPDATE_TEAM"])
        try Self.makeApp("0.0.1", at: app)
        var tools = UpdateInstaller.Tools()
        tools.fetch = { _, file, _ in try FileManager.default.copyItem(at: dmg, to: file) }
        let version = try #require(environment["TALKTRACK_UPDATE_VERSION"]), sha256 = try UpdateDownload.sha256(of: dmg)
        for (signer, isTrusted) in [("AAAAAAAAAA", false), (team, true)] {
            let installer = UpdateInstaller(app: app, currentVersion: "0.0.1", team: signer, tools: tools)
            installer.prepare(Self.update(version, sha256: sha256))
            while installer.isWorking { try await Task.sleep(for: .milliseconds(20)) }
            #expect((installer.state == .ready(version)) == isTrusted, "\(installer.state)")
            if isTrusted { try installer.replace() }
        }
        #expect(UpdateInstaller.version(of: app) == version)
        #expect(CodeSignature.releaseTeam(of: app) == team)
    }
}
