// MainThreadWatchdog.swift
// Notices when the main thread stops answering and writes where it is stuck to the log.
//
// A frozen app leaves nothing behind: macOS writes no crash report for a force quit, and
// while driving nobody can run `sample` from another app. So the app watches itself. A
// thread of its own asks the main thread, once a second, to answer. When an answer is
// more than a few seconds late it logs that, and logs the main thread's call stack, read
// without running any code on the stuck thread. The stack names the call it is waiting in.

#if os(macOS)
import Foundation
import Darwin

/// Reads the call stack of one thread of this process, without running code on it.
///
/// The thread is suspended just long enough to read its registers and walk its frame
/// pointers, then resumed. Nothing is allocated while it is suspended: the stopped
/// thread might hold the allocator's lock. Turning addresses into names happens after.
enum ThreadStackSampler {
    /// The most frames read from one thread.
    static let maxFrames = 128

    /// A thread to read: its Mach port and the bounds of its stack.
    struct Target {
        let machThread: mach_port_t
        let stackLow: UInt
        let stackHigh: UInt
    }

    /// The target for `thread` (a pthread of this process), or nil when its stack can't be found.
    static func target(for thread: pthread_t) -> Target? {
        let port = pthread_mach_thread_np(thread)
        guard port != mach_port_t(MACH_PORT_NULL),
              let top = pthread_get_stackaddr_np(thread) as UnsafeMutableRawPointer? else { return nil }
        let high = UInt(bitPattern: top)
        let size = UInt(pthread_get_stacksize_np(thread))
        guard size > 0, size < high else { return nil }
        return Target(machThread: port, stackLow: high - size, stackHigh: high)
    }

    /// Return addresses of the target's stack, innermost first. Empty when it can't be read
    /// (the thread is gone, or this is not an Apple-silicon process).
    static func capture(_ target: Target) -> [UInt] {
        #if arch(arm64)
        // Allocate before suspending: see the type's comment.
        let capacity = maxFrames
        let frames = UnsafeMutablePointer<UInt>.allocate(capacity: capacity)
        defer { frames.deallocate() }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        var found = 0

        // ---- the thread is stopped from here to thread_resume: no allocation, no locks, no logging ----
        guard thread_suspend(target.machThread) == KERN_SUCCESS else { return [] }
        let status = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { raw in
                thread_get_state(target.machThread, thread_state_flavor_t(ARM_THREAD_STATE64), raw, &count)
            }
        }
        if status == KERN_SUCCESS {
            found = walk(pc: UInt(state.__pc), lr: UInt(state.__lr), fp: UInt(state.__fp),
                         into: frames, capacity: capacity, low: target.stackLow, high: target.stackHigh)
        }
        thread_resume(target.machThread)
        // ---- running again ----

        return Array(UnsafeBufferPointer(start: frames, count: found))
        #else
        return []
        #endif
    }

    /// Fill `frames` from the registers of a stopped thread: where it is (`pc`), where its
    /// current function returns to (`lr`, which a function that has not yet set up its frame
    /// still holds), then the return address in each saved frame up the chain at `fp`.
    private static func walk(pc: UInt, lr: UInt, fp: UInt,
                             into frames: UnsafeMutablePointer<UInt>, capacity: Int,
                             low: UInt, high: UInt) -> Int {
        // Return addresses of system code carry pointer-authentication bits above bit 47.
        let addressMask: UInt = 0x0000_7FFF_FFFF_FFFF
        var count = 0
        frames[count] = pc & addressMask
        count += 1
        let linkRegister = lr & addressMask
        if linkRegister != 0 {
            frames[count] = linkRegister
            count += 1
        }
        var frame = fp
        var first = true
        while count < capacity {
            // A frame record is two words: the caller's frame pointer, then the return address.
            guard frame != 0, frame & 0xF == 0, frame >= low, frame <= high - 16,
                  let record = UnsafePointer<UInt>(bitPattern: frame) else { break }
            let next = record[0]
            let returnAddress = record[1] & addressMask
            if returnAddress == 0 { break }
            // The first record repeats `lr` when the stopped function had its frame set up.
            if !(first && returnAddress == linkRegister) {
                frames[count] = returnAddress
                count += 1
            }
            first = false
            if next <= frame { break }  // the chain climbs toward the stack's top; anything else is garbage
            frame = next
        }
        return count
    }

    /// `0x… Image`symbol + offset` for an address, or just the address when no symbol covers it.
    /// Swift symbol names stay mangled; `swift demangle` reads them.
    static func describe(_ address: UInt) -> String {
        let hex = "0x" + String(address, radix: 16)
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0 else { return hex }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        if let name = info.dli_sname, let start = info.dli_saddr {
            return "\(hex) \(image)`\(String(cString: name)) + \(address - UInt(bitPattern: start))"
        }
        if let base = info.dli_fbase {
            return "\(hex) \(image) + \(address - UInt(bitPattern: base))"
        }
        return hex
    }
}

/// Logs when the main thread has not answered for a few seconds, with the main thread's stack.
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()

    struct Timing {
        /// How often the main thread is asked to answer.
        var pollInterval: TimeInterval = 1
        /// How late an answer must be before the main thread counts as unresponsive.
        var hangThreshold: TimeInterval = 3
        /// How often the report repeats while the main thread stays unresponsive.
        var repeatInterval: TimeInterval = 10
    }

    private let timing: Timing
    private let log: (String) -> Void
    private let ping: (@escaping () -> Void) -> Void
    private let clock: () -> TimeInterval
    private let injectedCaptureStack: (() -> [String])?
    private let queue = DispatchQueue(label: "dev.910labs.MainThreadWatchdog", qos: .userInitiated)

    // Everything below is touched only on `queue`.
    private var timer: DispatchSourceTimer?
    private var captureStack: (() -> [String])?
    private var outstandingSince: TimeInterval?
    private var pingToken = 0
    private var reportingHang = false
    private var lastReportAt: TimeInterval?

    /// - Parameters:
    ///   - log: where reports go. Defaults to the app log, category "Watchdog".
    ///   - ping: asks the main thread to run the closure it is given. Defaults to `DispatchQueue.main.async`.
    ///   - clock: seconds of awake time, so a sleeping Mac is not a hang. Defaults to `systemUptime`.
    ///   - captureStack: lines describing the main thread's stack. Defaults to reading it with
    ///     `ThreadStackSampler`, which needs `start()` to be called on the main thread.
    init(timing: Timing = Timing(),
         log: @escaping (String) -> Void = { LogManager.shared.log($0, category: "Watchdog") },
         ping: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         captureStack: (() -> [String])? = nil) {
        self.timing = timing
        self.log = log
        self.ping = ping
        self.clock = clock
        self.injectedCaptureStack = captureStack
    }

    /// Start watching. Call on the main thread (the stack to report is the calling thread's).
    /// Calling it again does nothing.
    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        let capture = injectedCaptureStack ?? Self.mainThreadStackReader()
        queue.async {
            guard self.timer == nil else { return }
            self.captureStack = capture
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.timing.pollInterval, repeating: self.timing.pollInterval)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Stop watching. A late answer to the last ask is ignored.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            outstandingSince = nil
            pingToken += 1
            reportingHang = false
            lastReportAt = nil
        }
    }

    /// Reads the calling thread's stack on demand, as lines for the log.
    private static func mainThreadStackReader() -> () -> [String] {
        guard let target = ThreadStackSampler.target(for: pthread_self()) else {
            return { [] }
        }
        return { ThreadStackSampler.capture(target).enumerated().map { "  \($0.offset)  \(ThreadStackSampler.describe($0.element))" } }
    }

    private func tick() {
        let now = clock()
        guard let sent = outstandingSince else {
            sendPing(at: now)
            return
        }
        let waited = now - sent
        if waited >= timing.hangThreshold { report(waited: waited, now: now) }
    }

    private func sendPing(at now: TimeInterval) {
        outstandingSince = now
        pingToken += 1
        let token = pingToken
        ping { [weak self] in
            // Runs on the main thread: hop off it at once, and never wait for the watchdog.
            self?.queue.async { self?.acknowledge(token: token) }
        }
    }

    private func acknowledge(token: Int) {
        guard token == pingToken, let sent = outstandingSince else { return }
        if reportingHang {
            log("main thread responsive again after \(Self.seconds(clock() - sent))")
            reportingHang = false
            lastReportAt = nil
        }
        outstandingSince = nil
    }

    private func report(waited: TimeInterval, now: TimeInterval) {
        if let last = lastReportAt, now - last < timing.repeatInterval { return }
        let first = !reportingHang
        reportingHang = true
        lastReportAt = now
        log(first ? "main thread unresponsive for \(Self.seconds(waited)) — capturing its stack"
                  : "main thread still unresponsive after \(Self.seconds(waited)) — capturing its stack")
        let lines = captureStack?() ?? []
        if lines.isEmpty {
            log("main thread stack could not be read")
            return
        }
        log("main thread stack (\(lines.count) frames, innermost first; Swift names are mangled, `swift demangle` reads them):")
        for line in lines { log(line) }
    }

    private static func seconds(_ interval: TimeInterval) -> String {
        String(format: "%.1fs", interval)
    }
}
#endif
