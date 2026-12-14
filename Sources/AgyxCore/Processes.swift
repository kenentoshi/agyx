import Darwin
import Foundation

/// Whether a process can be reached with a signal.
public enum Liveness: Sendable, Equatable {
    /// It exists and this user may signal it.
    case alive
    /// No such process (ESRCH): whatever recorded it is gone.
    case gone
    /// It may exist, but cannot be signalled (EPERM, or another errno).
    case unreachable(errno: Int32)
}

/// A file a process holds open.
public struct OpenFile: Sendable, Equatable {
    public var fd: Int32
    public var path: String
    /// Opened for writing (FWRITE).
    public var writable: Bool

    public init(fd: Int32, path: String, writable: Bool) {
        self.fd = fd
        self.path = path
        self.writable = writable
    }
}

/// What agyx asks of other processes; tests swap in a fake so they never look at,
/// or signal, a real process.
public protocol ProcessProbe: Sendable {
    func liveness(of pid: Int32) -> Liveness
    /// When the process started, if it can be read.
    func startTime(of pid: Int32) -> Date?
    /// The files the process holds open; nil when they cannot be read (no permission,
    /// or the process is gone).
    func openFiles(of pid: Int32) -> [OpenFile]?
    func send(_ signal: Int32, to pid: Int32) throws
}

/// The real processes, through kill(2) and libproc.
public struct SystemProcesses: ProcessProbe {
    public init() {}

    public func liveness(of pid: Int32) -> Liveness {
        guard pid > 0 else { return .gone }
        if kill(pid, 0) == 0 { return .alive }
        let e = errno
        return e == ESRCH ? .gone : .unreachable(errno: e)
    }

    public func startTime(of pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    public func openFiles(of pid: Int32) -> [OpenFile]? {
        guard pid > 0 else { return nil }
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for descriptors opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 32)
        let filled = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return nil }
        var out: [OpenFile] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size else { continue }
            let path = withUnsafeBytes(of: vnode.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            out.append(OpenFile(fd: fd.proc_fd, path: path, writable: vnode.pfi.fi_openflags & UInt32(FWRITE) != 0))
        }
        return out
    }

    public func send(_ signal: Int32, to pid: Int32) throws {
        guard pid > 0, kill(pid, signal) == 0 else {
            throw AgyxError.failed("could not signal pid \(pid): \(String(cString: strerror(errno)))")
        }
    }
}
