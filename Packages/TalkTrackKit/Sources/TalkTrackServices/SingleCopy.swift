import Foundation

/// Only one copy of TalkTrack may work: two would write to the same library,
/// models and preferences. Decides what a copy that has just been started does
/// about the ones already running.
public enum SingleCopy {
    public struct Running: Equatable, Sendable {
        public let pid: pid_t
        public let launched: Date?
        public init(pid: pid_t, launched: Date?) { self.pid = pid; self.launched = launched }
    }

    public enum Decision: Equatable, Sendable {
        case start
        /// The copy that installed this version is on its way out.
        case waitFor(pid_t)
        /// Show that copy and quit.
        case giveWay(to: pid_t)
    }

    /// The argument, followed by a process id, with which an update opens the new version.
    public static let replacesArgument = "--replaces"

    public static func decide(own: Running, others: [Running], arguments: [String]) -> Decision {
        let others = others.filter { $0.pid != own.pid }
        let replaced = arguments.firstIndex(of: replacesArgument).flatMap { index in
            arguments.indices.contains(index + 1) ? pid_t(arguments[index + 1]) : nil
        }
        // Only a running copy of this app may be named there.
        if let replaced, others.contains(where: { $0.pid == replaced }) { return .waitFor(replaced) }
        // Of two copies started together exactly one stays.
        guard let first = others.filter({ isEarlier($0, own) }).min(by: isEarlier) else { return .start }
        return .giveWay(to: first.pid)
    }

    private static func isEarlier(_ one: Running, _ other: Running) -> Bool {
        let a = one.launched ?? .distantPast, b = other.launched ?? .distantFuture
        return a == b ? one.pid < other.pid : a < b
    }
}
