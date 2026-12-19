import Darwin
import Foundation

/// What the launch sweep (`TemporaryAudioSweep`) needs to know about processes: when this one started, and whether another
/// copy of the same executable is running (a `Parley transcribe` CLI run owns decoded scratch files older than a GUI
/// launch). Reads only; never signals or opens another process.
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

    /// Whether a process other than this one is running the same executable file. Unreadable reads as true: the
    /// caller then leaves what it would have removed for the next launch.
    public static func otherInstanceOfThisExecutableRunning() -> Bool {
        guard let own = path(of: getpid()) else { return true }
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return true }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return true }
        let me = getpid()
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where pid > 0 && pid != me {
            if path(of: pid) == own { return true }
        }
        return false
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
