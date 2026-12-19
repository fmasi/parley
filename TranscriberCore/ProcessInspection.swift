import Darwin
import Foundation

/// What the launch sweep (`TemporaryAudioSweep`) needs to know about this process: when it started. (Whether another run
/// is using scratch is `ScratchLease`'s question, not a guess from executable paths.)
public enum ProcessInspection {
    /// When this process started (the kernel's own record), nil when it cannot be read.
    public static func startTime() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        guard started.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }
}
