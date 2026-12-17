import Darwin

/// A process ID paired with the kernel's creation timestamp; a recycled PID cannot match it.
public struct ProcessIdentity: Equatable, Hashable, Sendable {
    public let pid: pid_t
    public let startTimeSec: Int64
    public let startTimeUsec: Int32

    public init?(pid: pid_t) {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let status = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard status == 0, size == MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == pid, info.kp_proc.p_stat != SZOMB else { return nil }
        // Darwin's p_starttime macro aliases this union member and is not imported by Swift.
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0, (0..<1_000_000).contains(start.tv_usec) else { return nil }
        self.pid = pid
        self.startTimeSec = Int64(start.tv_sec)
        self.startTimeUsec = Int32(start.tv_usec)
    }

    public static func isAlive(matching identity: ProcessIdentity) -> Bool {
        ProcessIdentity(pid: identity.pid) == identity
    }
}
