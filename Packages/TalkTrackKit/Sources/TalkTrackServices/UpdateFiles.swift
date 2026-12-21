import CryptoKit
import Foundation
import Security

/// Code signatures of the running copy and of a downloaded update.
public enum CodeSignature {
    /// The Developer ID team of a published build; nil for development and
    /// ad-hoc builds and other applications.
    public static func releaseTeam(of app: URL) -> String? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              // Who signed it is enough here; macOS has verified the running code itself.
              (try? check(app, team: team, identifier: UpdateInstaller.bundleIdentifier,
                          flags: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)) != nil else { return nil }
        return team
    }

    /// Throws unless the file is intact and signed with the Developer ID of the team.
    static func check(_ url: URL, team: String, identifier: String? = nil, notarized: Bool = false,
                      flags: UInt32 = kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate) throws {
        // The values become part of the requirement's text.
        guard !team.isEmpty, (team + (identifier ?? "")).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }) else {
            throw UpdateInstallError.untrusted
        }
        // Issued by the Developer ID authority, for a Developer ID Application certificate.
        var text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        if let identifier { text += " and identifier \"\(identifier)\"" }
        if notarized { text += " and notarized" }
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess else {
            throw UpdateInstallError.untrusted
        }
    }
}

/// `hdiutil` is part of macOS; there is no other public way to open a disk image.
enum DiskImage {
    static let appName = "TalkTrack.app"

    static func copyApp(from image: URL, to folder: URL) async throws -> URL {
        let mount = folder.appendingPathComponent("image", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard await hdiutil(["attach", image.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path]) else {
            throw UpdateInstallError.unreadableImage
        }
        let copy = folder.appendingPathComponent(appName, isDirectory: true)
        let result = Result { try FileManager.default.copyItem(at: mount.appendingPathComponent(appName, isDirectory: true), to: copy) }
        if await !hdiutil(["detach", mount.path]) { _ = await hdiutil(["detach", mount.path, "-force"]) }
        try result.get()
        return copy
    }

    private static func hdiutil(_ arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
            }
        }
    }
}

/// The download of a release's disk image, with progress.
enum UpdateDownload {
    static func run(_ url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let loader = Loader(destination: destination, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: loader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("TalkTrack", forHTTPHeaderField: "User-Agent")
        // Created before the wait: an invalidated session refuses new tasks with an exception.
        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                loader.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class Loader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, any Error>?
        private var moved: Result<Void, any Error>?

        init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
            self.destination = destination; self.progress = progress
        }

        func start(_ task: URLSessionDownloadTask, continuation: CheckedContinuation<Void, any Error>) {
            lock.withLock { self.continuation = continuation }
            task.resume()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                        totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
            if expected > 0 { progress(Double(written) / Double(expected)) }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            // The temporary file is deleted when this method returns.
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            let result: Result<Void, any Error> = status == 200
                ? Result { try FileManager.default.moveItem(at: location, to: destination) }
                : .failure(UpdateInstallError.server(status))
            lock.withLock { moved = result }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, moved) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, Result<Void, any Error>?) in
                defer { self.continuation = nil }
                return (self.continuation, self.moved)
            }
            if let error { continuation?.resume(throwing: error) }
            else { continuation?.resume(with: moved ?? .failure(UpdateInstallError.damaged)) }
        }
    }
}
