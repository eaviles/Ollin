import Foundation

/// The CPU time this thread has used, in seconds.
///
/// What a test that bounds the cost of its own work reads, never the wall
/// clock. A wall clock reports what else the machine was doing as though it
/// were the cost of the work: beside a full parallel run a thread is set aside
/// for seconds at a time, and a check that takes under a second alone has read
/// thirty-one. CPU time does not move while the scheduler is looking
/// elsewhere, so the number means the same thing on an idle desk and in the
/// middle of a sharded run.
///
/// Read it twice on one thread with nothing awaited between the two reads: a
/// test that suspends may come back on another thread, whose count is its
/// own. Work the code under test hands to other threads is not counted.
package func threadCPUSeconds() -> Double {
    var now = timespec()
    guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) == 0 else { return 0 }
    return Double(now.tv_sec) + Double(now.tv_nsec) / 1_000_000_000
}
