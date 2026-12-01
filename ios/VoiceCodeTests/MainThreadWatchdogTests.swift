// MainThreadWatchdogTests.swift
// The main-thread watchdog: when it reports, what it reports, and that the stack it reads is real.

#if os(macOS)
import XCTest
@testable import VoiceCode

/// Collects what the watchdog logs. The watchdog logs from its own thread.
private final class LogSink {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func count(containing text: String) -> Int { lines.filter { $0.contains(text) }.count }
}

/// Holds what a test needs to hand to, or take from, the watchdog's thread.
private final class Box<T> {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

final class MainThreadWatchdogTests: XCTestCase {
    private let fast = MainThreadWatchdog.Timing(pollInterval: 0.02, hangThreshold: 0.15, repeatInterval: 0.3)

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    // MARK: - When it reports

    func testStaysQuietWhileTheMainThreadAnswers() {
        let sink = LogSink()
        let captures = Box(0)
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append,
                                          ping: { answer in answer() },
                                          captureStack: { captures.value += 1; return ["x"] })
        watchdog.start()
        Thread.sleep(forTimeInterval: 0.6)
        watchdog.stop()

        XCTAssertEqual(sink.lines, [], "an answering main thread is not a hang")
        XCTAssertEqual(captures.value, 0)
    }

    func testReportsAnUnansweredPingWithTheStack() {
        let sink = LogSink()
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append,
                                          ping: { _ in },
                                          captureStack: { ["  0  frameA", "  1  frameB"] })
        watchdog.start()
        defer { watchdog.stop() }

        XCTAssertTrue(waitUntil { sink.lines.contains { $0.contains("frameB") } }, "log was \(sink.lines)")
        let lines = sink.lines
        XCTAssertTrue(lines[0].contains("main thread unresponsive for"), "first line was: \(lines[0])")
        XCTAssertTrue(lines[1].contains("main thread stack (2 frames"), "second line was: \(lines[1])")
        XCTAssertEqual(Array(lines[2...3]), ["  0  frameA", "  1  frameB"])
    }

    func testSaysSoWhenTheStackCannotBeRead() {
        let sink = LogSink()
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append, ping: { _ in }, captureStack: { [] })
        watchdog.start()
        defer { watchdog.stop() }

        XCTAssertTrue(waitUntil { sink.count(containing: "could not be read") > 0 }, "log was \(sink.lines)")
    }

    func testRepeatsWhileTheHangLasts() {
        let sink = LogSink()
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append, ping: { _ in }, captureStack: { ["f"] })
        watchdog.start()
        defer { watchdog.stop() }

        XCTAssertTrue(waitUntil { sink.count(containing: "still unresponsive after") >= 2 }, "log was \(sink.lines)")
        XCTAssertEqual(sink.count(containing: "main thread unresponsive for"), 1, "only the first report says 'unresponsive for'")
    }

    func testReportsWhenTheMainThreadAnswersAgain() {
        let sink = LogSink()
        let pending = Box<(() -> Void)?>(nil)
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append,
                                          ping: { answer in pending.value = answer },
                                          captureStack: { ["f"] })
        watchdog.start()
        defer { watchdog.stop() }

        XCTAssertTrue(waitUntil { sink.count(containing: "unresponsive for") > 0 })
        pending.value?()
        XCTAssertTrue(waitUntil { sink.count(containing: "responsive again after") > 0 }, "log was \(sink.lines)")

        // Answered: asks again, and a prompt answer is quiet.
        let reports = sink.lines.count
        for _ in 0..<5 {
            Thread.sleep(forTimeInterval: 0.05)
            pending.value?()
        }
        XCTAssertEqual(sink.lines.count, reports, "no further reports once the main thread keeps answering")
    }

    func testAnAnswerToAnEarlierAskDoesNotCountAfterStop() {
        let sink = LogSink()
        let pending = Box<(() -> Void)?>(nil)
        let watchdog = MainThreadWatchdog(timing: fast, log: sink.append,
                                          ping: { answer in pending.value = answer },
                                          captureStack: { ["f"] })
        watchdog.start()
        XCTAssertTrue(waitUntil { sink.count(containing: "unresponsive for") > 0 })
        watchdog.stop()
        let reports = sink.lines.count

        pending.value?()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(sink.lines.count, reports, "a stopped watchdog logs nothing, not even a recovery")
    }

    func testStopEndsThePinging() {
        let pings = Box(0)
        let watchdog = MainThreadWatchdog(timing: fast, log: { _ in },
                                          ping: { answer in pings.value += 1; answer() },
                                          captureStack: { [] })
        watchdog.start()
        XCTAssertTrue(waitUntil { pings.value >= 3 })
        watchdog.stop()
        let atStop = pings.value
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(pings.value, atStop)
    }

    func testStartingTwiceRunsOneTimer() {
        let pings = Box(0)
        let watchdog = MainThreadWatchdog(timing: MainThreadWatchdog.Timing(pollInterval: 0.1, hangThreshold: 5, repeatInterval: 5),
                                          log: { _ in },
                                          ping: { answer in pings.value += 1; answer() },
                                          captureStack: { [] })
        watchdog.start()
        watchdog.start()
        Thread.sleep(forTimeInterval: 0.55)
        watchdog.stop()
        XCTAssertLessThanOrEqual(pings.value, 7, "two timers would ping about twice as often (\(pings.value) pings in 0.55s)")
    }

    // MARK: - The stack is real

    func testReadsTheStackOfABlockedThread() throws {
        let blocked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let thread = Box<pthread_t?>(nil)
        let worker = Thread {
            thread.value = pthread_self()
            blocked.signal()
            release.wait()
        }
        worker.start()
        defer { release.signal() }
        XCTAssertEqual(blocked.wait(timeout: .now() + 3), .success)
        Thread.sleep(forTimeInterval: 0.1)  // let it reach the wait

        let target = try XCTUnwrap(ThreadStackSampler.target(for: try XCTUnwrap(thread.value)))
        let described = ThreadStackSampler.capture(target).map(ThreadStackSampler.describe)

        XCTAssertGreaterThanOrEqual(described.count, 3, "stack was \(described)")
        XCTAssertTrue(described.contains { $0.localizedCaseInsensitiveContains("wait") },
                      "a thread blocked on a semaphore should show a wait frame; stack was \(described)")
        XCTAssertTrue(described.contains { $0.contains("thread_start") || $0.contains("pthread_start") },
                      "the stack should reach the thread's start; stack was \(described)")
    }

    func testTheThreadRunsAgainAfterItsStackIsRead() throws {
        let blocked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let thread = Box<pthread_t?>(nil)
        let worker = Thread {
            thread.value = pthread_self()
            blocked.signal()
            release.wait()
            finished.signal()
        }
        worker.start()
        XCTAssertEqual(blocked.wait(timeout: .now() + 3), .success)
        let target = try XCTUnwrap(ThreadStackSampler.target(for: try XCTUnwrap(thread.value)))
        for _ in 0..<5 { _ = ThreadStackSampler.capture(target) }

        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success, "a sampled thread must be resumed")
    }

    func testDescribesAnAddressWithItsImageAndSymbol() {
        let address = UInt(bitPattern: unsafeBitCast(sleep as @convention(c) (UInt32) -> UInt32, to: UnsafeRawPointer.self))
        let text = ThreadStackSampler.describe(address)
        XCTAssertTrue(text.contains("libsystem_c.dylib") || text.contains("libsystem_kernel.dylib"), text)
        XCTAssertTrue(text.contains("sleep"), text)
    }

    // MARK: - End to end

    /// The real thing: block this (the main) thread, and the watchdog's thread must log a stack
    /// that is this thread's, with this test in it.
    func testLogsTheMainThreadsOwnStackWhileItIsBlocked() {
        XCTAssertTrue(Thread.isMainThread, "this test blocks the main thread on purpose")
        let sink = LogSink()
        let watchdog = MainThreadWatchdog(timing: MainThreadWatchdog.Timing(pollInterval: 0.05, hangThreshold: 0.2, repeatInterval: 30),
                                          log: sink.append)
        watchdog.start()
        defer { watchdog.stop() }

        blockTheMainThread(for: 0.9)

        // Back on the main thread: it answers the pending ask and the watchdog says so.
        XCTAssertTrue(waitUntilRunLoop { sink.count(containing: "responsive again after") > 0 }, "log was \(sink.lines)")
        let log = sink.lines.joined(separator: "\n")
        XCTAssertTrue(log.contains("main thread unresponsive for"), log)
        XCTAssertTrue(log.contains("main thread stack ("), log)
        // Swift names are mangled and word-compressed ("blockTheMainThread" does not appear
        // as such), so check the call that blocked and that this test bundle's frames are there:
        // the helper that slept and the test method that called it.
        XCTAssertTrue(log.contains("nanosleep"), "the stack should end in the sleep that blocked the thread; log was:\n\(log)")
        let testBundleFrames = sink.lines.filter { $0.contains("VoiceCodeMacTests`") }
        XCTAssertGreaterThanOrEqual(testBundleFrames.count, 2,
                                    "the stack should include the helper and this test method; log was:\n\(log)")
    }

    @inline(never)
    private func blockTheMainThread(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func waitUntilRunLoop(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}
#endif
