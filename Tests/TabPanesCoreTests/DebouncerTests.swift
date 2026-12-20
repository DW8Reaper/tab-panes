import Foundation
import Testing
@testable import TabPanesCore

/// Waits on the main actor, which is where the debouncers' tasks run.
@MainActor
private func wait(_ seconds: TimeInterval) async {
    try? await Task.sleep(for: .seconds(seconds))
}

@Suite("Debouncer") @MainActor
struct DebouncerTests {
    @Test func aBurstFiresOnceWithTheLastAction() async {
        let debouncer = Debouncer()
        var fired: [Int] = []
        for value in 1...3 { debouncer.schedule(after: 0.02) { fired.append(value) } }
        #expect(debouncer.isPending)
        await wait(0.15)
        #expect(fired == [3])
        #expect(!debouncer.isPending)
    }

    @Test func cancelPreventsTheAction() async {
        let debouncer = Debouncer()
        var fired = false
        debouncer.schedule(after: 0.02) { fired = true }
        debouncer.cancel()
        await wait(0.1)
        #expect(!fired)
        #expect(!debouncer.isPending)
    }

    @Test func anActionMayRescheduleItself() async {
        let debouncer = Debouncer()
        var passes = 0
        func pass() {
            passes += 1
            if passes < 3 { debouncer.schedule(after: 0.01, pass) }
        }
        debouncer.schedule(after: 0.01, pass)
        await wait(0.3)
        #expect(passes == 3)
    }

    @Test func nothingFiresOnceTheOwnerIsGone() async {
        var fired = false
        var debouncer: Debouncer? = Debouncer()
        debouncer?.schedule(after: 0.02) { fired = true }
        debouncer = nil
        await wait(0.1)
        #expect(!fired)
    }

    @Test func keysAreIndependent() async {
        let debouncer = KeyedDebouncer<String>()
        var fired: [String] = []
        debouncer.schedule("a", after: 0.02) { fired.append("a") }
        debouncer.schedule("b", after: 0.02) { fired.append("b") }
        debouncer.cancel(where: { $0 == "a" })
        #expect(!debouncer.isPending("a"))
        #expect(debouncer.isPending("b"))
        await wait(0.15)
        #expect(fired == ["b"])
    }
}

@Suite("RepeatingTask") @MainActor
struct RepeatingTaskTests {
    @Test func ticksUntilTheTickSaysStop() async {
        let poll = RepeatingTask()
        var ticks = 0
        poll.start(every: 0.01) {
            ticks += 1
            return ticks < 3
        }
        await wait(0.3)
        #expect(ticks == 3)
        #expect(!poll.isRunning)
    }

    @Test func stopEndsIt() async {
        let poll = RepeatingTask()
        var ticks = 0
        poll.start(every: 0.01) { ticks += 1; return true }
        await wait(0.05)
        poll.stop()
        let atStop = ticks
        await wait(0.1)
        #expect(ticks == atStop)
        #expect(!poll.isRunning)
    }
}
