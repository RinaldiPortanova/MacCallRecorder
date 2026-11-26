import Foundation
import Synchronization

/// Lock-free single-producer / single-consumer buffer of mono Float32 samples.
/// An audio thread writes, the file-writer thread reads. The producer never waits: if the
/// writer falls behind by more than the capacity, the newest samples are dropped and counted
/// (instead of the old ExtAudioFileWriteAsync behaviour, where one overflow made every later
/// write fail for the rest of the recording).
final class MonoRingBuffer {
    let capacity: Int                       // in samples
    private let data: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)    // total samples ever written (producer)
    private let consumed = Atomic<Int>(0)   // total samples ever read or skipped (consumer)

    init(capacityFrames: Int) {
        capacity = capacityFrames
        data = .allocate(capacity: capacityFrames)
    }

    deinit { data.deallocate() }

    /// Producer side. Returns the number of samples that did not fit.
    func write(_ source: UnsafePointer<Float>, frames: Int) -> Int {
        let w = written.load(ordering: .relaxed)
        let r = consumed.load(ordering: .acquiring)
        let n = min(frames, capacity - (w - r))
        guard n > 0 else { return frames }
        let start = w % capacity
        let first = min(n, capacity - start)
        (data + start).update(from: source, count: first)
        if n > first { data.update(from: source + first, count: n - first) }
        written.store(w + n, ordering: .releasing)
        return frames - n
    }

    /// Producer side: total samples written so far (used to time-stamp the stream).
    var totalWritten: Int { written.load(ordering: .relaxed) }

    /// Consumer side: samples waiting.
    var available: Int { written.load(ordering: .acquiring) - consumed.load(ordering: .relaxed) }

    /// Consumer side: total samples read or skipped so far.
    var totalConsumed: Int { consumed.load(ordering: .relaxed) }

    /// Consumer side: copies up to `frames` samples into `dest`. Returns how many.
    @discardableResult
    func read(into dest: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let r = consumed.load(ordering: .relaxed)
        let n = min(written.load(ordering: .acquiring) - r, frames)
        guard n > 0 else { return 0 }
        let start = r % capacity
        let first = min(n, capacity - start)
        dest.update(from: data + start, count: first)
        if n > first { (dest + first).update(from: data, count: n - first) }
        consumed.store(r + n, ordering: .releasing)
        return n
    }

    /// Consumer side: discards up to `frames` samples. Returns how many.
    @discardableResult
    func skip(_ frames: Int) -> Int {
        let r = consumed.load(ordering: .relaxed)
        let n = min(written.load(ordering: .acquiring) - r, frames)
        guard n > 0 else { return 0 }
        consumed.store(r + n, ordering: .releasing)
        return n
    }
}

/// Where a stream stands in real time: after `frames` samples had been written, the last one
/// belonged to host time `endHost`. Published by the producer in one atomic step, so the writer
/// can tell the real time of any sample and keep two streams with different clocks aligned.
final class StreamClock {
    private let state = Atomic<WordPair>(WordPair(first: 0, second: 0))

    func publish(frames: Int, endHost: UInt64) {
        state.store(WordPair(first: UInt(frames), second: UInt(endHost)), ordering: .releasing)
    }

    /// nil until the stream has delivered its first samples.
    func load() -> (frames: Int, endHost: UInt64)? {
        let p = state.load(ordering: .acquiring)
        return p.second == 0 ? nil : (Int(p.first), UInt64(p.second))
    }
}

/// Host time (mach_absolute_time ticks) conversions.
enum HostTime {
    static let ticksPerSecond: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return 1_000_000_000 * Double(tb.denom) / Double(tb.numer)
    }()
}
