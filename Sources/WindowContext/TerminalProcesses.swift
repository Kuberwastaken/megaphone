import Darwin
import Foundation

/// One row of the kernel process table, reduced to what job detection needs.
struct ProcessEntry: Sendable, Equatable {
    var pid: pid_t
    var parentPID: pid_t
    var processGroup: pid_t
    /// The foreground process group of the process's controlling tty.
    var terminalProcessGroup: pid_t
    /// The controlling tty's device number; -1 (NODEV) when there is none.
    var terminalDevice: Int32
}

/// Pure job detection over a process table.
enum TerminalProcessTable {
    /// The foreground job of every tty under `terminalPID`: processes that
    /// descend from the terminal app, sit in their tty's foreground process
    /// group (`e_pgid == e_tpgid`), and whose parent is not in that same
    /// group. The last rule keeps a CLI's own helper processes, which share
    /// its group, from counting as separate jobs. Sorted by pid.
    static func foregroundJobPIDs(in processes: [ProcessEntry], underTerminal terminalPID: pid_t) -> [pid_t] {
        let children = Dictionary(grouping: processes, by: \.parentPID)
        var descendants: [pid_t: ProcessEntry] = [:]
        var queue = children[terminalPID] ?? []
        while let next = queue.popLast() {
            guard next.pid != terminalPID, descendants[next.pid] == nil else { continue }
            descendants[next.pid] = next
            queue += children[next.pid] ?? []
        }

        return descendants.values.filter { entry in
            guard entry.terminalDevice != -1,
                  entry.terminalProcessGroup > 0,
                  entry.processGroup == entry.terminalProcessGroup else { return false }
            if let parent = descendants[entry.parentPID], parent.processGroup == entry.processGroup {
                return false
            }
            return true
        }
        .map(\.pid)
        .sorted()
    }
}

/// Parses the `KERN_PROCARGS2` buffer: a native-endian argc, the executable
/// path, NUL padding, then argc NUL-terminated arguments (the environment
/// follows and is never read).
enum ProcessArguments {
    /// `argumentCount` is argc as the kernel reports it; it exceeds
    /// `arguments.count` when argv was cut at `maxArguments` or the buffer.
    static func parse(_ bytes: [UInt8], maxArguments: Int = 64, maxArgumentLength: Int = 160) -> (executablePath: String, arguments: [String], argumentCount: Int)? {
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count > countSize else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc >= 0 else { return nil }

        var index = countSize
        func readString() -> String? {
            guard index < bytes.count else { return nil }
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
        guard let executablePath = readString(), !executablePath.isEmpty else { return nil }
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        var arguments: [String] = []
        while arguments.count < min(Int(argc), maxArguments), index < bytes.count {
            guard let argument = readString() else { break }
            arguments.append(String(argument.prefix(maxArgumentLength)))
            index += 1
        }
        return (executablePath, arguments, Int(argc))
    }
}

/// Reads the live process table. Darwin only, no Accessibility: listing
/// every process takes well under a millisecond, and per-job details are
/// only read for the handful of foreground jobs under one terminal app.
enum TerminalProcessReader {
    static func hint(forTerminalPID terminalPID: pid_t, windowTitle: String?) -> TerminalHint? {
        guard let table = processTable() else { return nil }
        let jobs = TerminalProcessTable.foregroundJobPIDs(in: table, underTerminal: terminalPID)
            .prefix(32)
            .map(job(for:))
        return TerminalHint(windowTitle: windowTitle, foregroundJobs: Array(jobs))
    }

    static func job(for pid: pid_t) -> TerminalJob {
        let parsed = processArguments(of: pid)
        let path = executablePath(of: pid) ?? parsed?.executablePath
        return TerminalJob(
            pid: pid,
            executablePath: path.map { ($0 as NSString).resolvingSymlinksInPath },
            arguments: parsed?.arguments ?? [],
            workingDirectory: workingDirectory(of: pid),
            argumentCount: parsed?.argumentCount
        )
    }

    static func processTable() -> [ProcessEntry]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // Processes can start between the two calls.
        size += size / 8
        let stride = MemoryLayout<kinfo_proc>.stride
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return buffer.prefix(size / stride).map { info in
            ProcessEntry(
                pid: info.kp_proc.p_pid,
                parentPID: info.kp_eproc.e_ppid,
                processGroup: info.kp_eproc.e_pgid,
                terminalProcessGroup: info.kp_eproc.e_tpgid,
                terminalDevice: info.kp_eproc.e_tdev
            )
        }
    }

    static func processArguments(of pid: pid_t) -> (executablePath: String, arguments: [String], argumentCount: Int)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0 else { return nil }
        return ProcessArguments.parse(Array(bytes.prefix(size)))
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}
