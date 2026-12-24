import Foundation

/// The processor time this thread spends on `work`, for a test of work that
/// must stay bounded. Unlike the time on the wall it is the same on a busy
/// machine, so a bound a good way above what the work takes does not fail
/// for want of a processor.
func processorSeconds(_ work: () throws -> Void) rethrows -> TimeInterval {
    let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    try work()
    return TimeInterval(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000_000
}
