import Foundation
import Testing
@testable import TalkTrackServices

struct SingleCopyTests {
    private static let morning = Date(timeIntervalSince1970: 1_000), noon = morning + 100, evening = noon + 100
    private func copy(_ pid: pid_t, _ launched: Date?) -> SingleCopy.Running { .init(pid: pid, launched: launched) }

    private func decide(_ others: [SingleCopy.Running], own: SingleCopy.Running? = nil, arguments: [String] = ["app"]) -> SingleCopy.Decision {
        let own = own ?? copy(9, Self.evening)
        return SingleCopy.decide(own: own, others: others + [own], arguments: arguments)
    }

    @Test func secondCopyGivesWay() {
        #expect(decide([]) == .start)
        #expect(decide([copy(5, Self.noon)]) == .giveWay(to: 5))
        #expect(decide([copy(5, Self.noon), copy(7, Self.morning)]) == .giveWay(to: 7))
        #expect(decide([copy(5, nil)]) == .giveWay(to: 5))
    }

    @Test func oneOfTwoStartedTogetherStays() {
        let a = copy(5, Self.noon), b = copy(6, Self.noon)
        #expect(decide([b], own: a) == .start && decide([a], own: b) == .giveWay(to: 5))
    }

    @Test func updateWaitsForThePreviousCopy() {
        #expect(decide([copy(5, Self.noon)], arguments: ["app", "--replaces", "5"]) == .waitFor(5))
        // already gone, or not a copy of this app
        #expect(decide([], arguments: ["app", "--replaces", "5"]) == .start)
        #expect(decide([copy(7, Self.noon)], arguments: ["app", "--replaces", "5"]) == .giveWay(to: 7))
        #expect(decide([copy(7, Self.noon)], arguments: ["app", "--replaces"]) == .giveWay(to: 7))
    }
}
