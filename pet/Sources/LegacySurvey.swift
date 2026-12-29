import Darwin
import Foundation

/// Cold, read-only snapshot. No argument/environment inspection, file contents,
/// signal tokens, persisted paths or automatic actions. Call off the main thread.
enum LegacySurvey {
    struct ProcessInfo {
        let pid, parentPID: Int32
        let startMicros: UInt64
        let name, cwdLabel, cwdKey, aiAncestor: String
        let cpuSeconds: Double
        let footprintBytes: UInt64
        let connections, children: Int
        let ports: [Int]
        let complete: Bool
    }

    struct OpenFile {
        let device, inode, bytes: UInt64
        let pids: [Int32]
    }

    struct Container {
        let id, name, state, scope: String
        var fullID: String = ""
    }

    struct Report {
        var processes = [ProcessInfo]()
        var files = [OpenFile]()
        var containers = [Container]()
        var processesComplete = false, filesComplete = false, listenersComplete = false
        var dockerComplete = false
        var dockerStatus = "未检查 Docker"
    }

    struct Identity: Equatable {
        let pid, parent: Int32
        let start: UInt64
        let name: String
    }

    struct FileKey: Hashable {
        let device, inode: UInt64
    }

    // A file may be duplicated, inherited, sparse or still growing. This is
    // a logical length at observation time, never a promise of reclaimed space.
    struct Files {
        private var items = [FileKey: (bytes: UInt64, owners: Set<Int32>)]()
        private(set) var consistent = true

        mutating func record(_ key: FileKey, bytes: UInt64, pid: Int32) {
            if let previous = items[key]?.bytes, previous != bytes { consistent = false }
            items[key, default: (bytes, [])].owners.insert(pid)
            items[key]?.bytes = bytes
        }

        var rows: [OpenFile] {
            items.map { OpenFile(device: $0.key.device, inode: $0.key.inode,
                                 bytes: $0.value.bytes, pids: $0.value.owners.sorted()) }
                .sorted { ($0.bytes, $0.device, $0.inode) > ($1.bytes, $1.device, $1.inode) }
        }
    }

    struct Descriptors {
        var ports = Set<Int>()
        var connections = 0
        var files = [(FileKey, UInt64)]()
        var filesComplete = true, listenersComplete = true

        mutating func file(_ v: vinfo_stat, uid: uid_t) {
            guard v.vst_uid == uid, v.vst_mode & S_IFMT == S_IFREG, v.vst_nlink == 0,
                  v.vst_size >= 1_048_576 else { return }
            guard v.vst_ino != 0 else { filesComplete = false; return }
            files.append((FileKey(device: UInt64(v.vst_dev), inode: v.vst_ino), UInt64(v.vst_size)))
        }

        mutating func tcp(_ s: socket_info) {
            guard s.soi_kind == SOCKINFO_TCP else { return }
            let tcp = s.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else {
                // Handshakes and closing connections also preclude assuming idle.
                connections += 1
                return
            }
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            if port > 0 { ports.insert(port) } else { listenersComplete = false }
            connections += max(0, Int(s.soi_qlen)) + max(0, Int(s.soi_incqlen))
        }
    }

    static func safeLabel(_ value: String) -> String {
        guard !value.isEmpty, value.utf8.count <= 96, !value.hasPrefix("."),
              value.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || " ._-+()".unicodeScalars.contains($0)
              }) else { return "" }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func text<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return "" }
            return String(bytes: bytes.prefix(end), encoding: .utf8) ?? ""
        }
    }

    private static func read<T>(_ pid: pid_t, _ kind: Int32, _ value: inout T) -> Bool {
        withUnsafeMutableBytes(of: &value) {
            proc_pidinfo(pid, kind, 0, $0.baseAddress, Int32($0.count)) == $0.count
        }
    }

    private static func identity(_ pid: pid_t, uid: uid_t) -> Identity? {
        var p = proc_bsdinfo()
        guard pid > 1, read(pid, PROC_PIDTBSDINFO, &p), p.pbi_pid == UInt32(pid),
              p.pbi_uid == uid, p.pbi_ruid == uid, p.pbi_svuid == uid,
              p.pbi_flags & UInt32(PROC_FLAG_SYSTEM | PROC_FLAG_INEXIT) == 0,
              p.pbi_status != 5, p.pbi_start_tvsec > 0, p.pbi_start_tvusec < 1_000_000,
              let parent = Int32(exactly: p.pbi_ppid) else { return nil }
        let registered = text(&p.pbi_name)
        return Identity(pid: pid, parent: parent, start: p.pbi_start_tvsec * 1_000_000 + p.pbi_start_tvusec,
                        name: registered.isEmpty ? text(&p.pbi_comm) : registered)
    }

    // A name on the live parent chain is a hint only. Never infer ownership
    // from a shared working directory, a substring or an orphaned process.
    static func ancestor(_ process: Identity, lookup: (pid_t) -> Identity?) -> (String, Bool) {
        var child = process
        for _ in 0..<24 {
            if child.parent == 1 { return ("", true) }
            guard child.parent > 1, let parent = lookup(child.parent),
                  parent.pid == child.parent, parent.start <= child.start, parent.pid != child.pid
            else { return ("", false) }
            switch parent.name.lowercased() {
            case "codex", "codex app": return ("Codex", true)
            case "claude", "claude code": return ("Claude", true)
            case "cursor": return ("Cursor", true)
            case "gemini": return ("Gemini", true)
            default: child = parent
            }
        }
        return ("", false)
    }

    private static func directory(_ pid: pid_t) -> (String, String) {
        var cwd = proc_vnodepathinfo()
        guard read(pid, PROC_PIDVNODEPATHINFO, &cwd) else { return ("", "") }
        let path = text(&cwd.pvi_cdir.vip_path), stat = cwd.pvi_cdir.vip_vi.vi_stat
        guard path.hasPrefix("/"), stat.vst_ino > 0 else { return ("", "") }
        // Root, home and shared temporary folders are not project groupings.
        if path == "/" { return ("根目录", "") }
        if path == NSHomeDirectory() { return ("主目录", "") }
        if ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"].contains(path) {
            return ("临时目录", "")
        }
        let label = safeLabel((path as NSString).lastPathComponent)
        return (label.isEmpty ? "工作目录" : label, "\(stat.vst_dev)-\(stat.vst_ino)")
    }

    private static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        guard mach_timebase_info(&base) == KERN_SUCCESS, base.denom != 0 else { return .nan }
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    private static func sample(_ first: Identity, uid: uid_t, evidence: Descriptors) -> ProcessInfo? {
        let pid = first.pid
        var usage = rusage_info_v4()
        let measured = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) == 0
            }
        }
        let cpu = (Double(usage.ri_user_time) + Double(usage.ri_system_time)) * secondsPerTick
        var buffer = [pid_t](repeating: 0, count: 1024)
        let count = buffer.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        let (label, key) = directory(pid)
        let (hint, intact) = ancestor(first) { identity($0, uid: uid) }
        guard identity(pid, uid: uid) == first else { return nil }
        let name = safeLabel(first.name)
        let complete = measured && cpu.isFinite && count >= 0 && count < buffer.count && intact &&
            !name.isEmpty && !label.isEmpty && evidence.filesComplete && evidence.listenersComplete
        return ProcessInfo(pid: pid, parentPID: first.parent, startMicros: first.start,
                           name: name.isEmpty ? "本机进程" : name, cwdLabel: label, cwdKey: key, aiAncestor: hint,
                           cpuSeconds: measured && cpu.isFinite ? cpu : 0,
                           footprintBytes: measured ? usage.ri_phys_footprint : 0,
                           connections: evidence.connections, children: max(0, Int(count)),
                           ports: evidence.ports.sorted(), complete: complete)
    }

    static func collect(includeDocker: Bool = false, interested: Set<Int32> = []) -> Report {
        var report = Report()
        if includeDocker { report.dockerStatus = "未确认本机 Docker 已在运行" }
        let uid = getuid()
        guard uid > 0, geteuid() == uid else { return report }
        let deadline = DispatchTime.now() + .seconds(3)
        var pids = [pid_t](repeating: 0, count: 4096)
        let used = Int(pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count))
        })
        let stride = MemoryLayout<pid_t>.stride
        guard used > 0, used % stride == 0, used <= pids.count * stride else { return report }
        var covered = used < pids.count * stride
        var files = Files(), docker = LocalEngine()
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 8192)
        var remaining = 131_072, metadataOK = true, filesOK = true, listenersOK = true
        let width = MemoryLayout<proc_fdinfo>.stride
        for pid in pids.prefix(used / stride) where pid > 1 && pid != getpid() {
            guard remaining > 0, DispatchTime.now() < deadline else { covered = false; break }
            guard let first = identity(pid, uid: uid) else { covered = false; continue }
            let backend = includeDocker && docker.recognize(first)
            let bytes = Int(fds.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            })
            guard bytes > 0, bytes % width == 0, bytes <= width * fds.count else {
                covered = false
                continue
            }
            var evidence = Descriptors()
            if bytes == width * fds.count || bytes / width > remaining {
                evidence.filesComplete = false
                evidence.listenersComplete = false
            }
            for fd in fds.prefix(min(remaining, bytes / width)) {
                if remaining % 64 == 0 && DispatchTime.now() >= deadline {
                    covered = false
                    evidence.filesComplete = false
                    evidence.listenersComplete = false
                    break
                }
                remaining -= 1
                if fd.proc_fdtype == PROX_FDTYPE_SOCKET {
                    var socket = socket_fdinfo()
                    let n = Int32(MemoryLayout<socket_fdinfo>.stride)
                    guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, n) == n
                    else { evidence.listenersComplete = false; continue }
                    evidence.tcp(socket.psi)
                    if backend { docker.observe(socket.psi, owner: first) }
                } else if fd.proc_fdtype == PROX_FDTYPE_VNODE {
                    var vnode = vnode_fdinfo()
                    let n = Int32(MemoryLayout<vnode_fdinfo>.stride)
                    guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &vnode, n) == n
                    else { evidence.filesComplete = false; continue }
                    evidence.file(vnode.pvi.vi_stat, uid: uid)
                }
            }
            filesOK = filesOK && evidence.filesComplete
            listenersOK = listenersOK && evidence.listenersComplete
            guard interested.contains(pid) || !evidence.ports.isEmpty || !evidence.files.isEmpty else { continue }
            guard let item = sample(first, uid: uid, evidence: evidence) else { covered = false; continue }
            metadataOK = metadataOK && item.complete
            report.processes.append(item)
            for (key, bytes) in evidence.files { files.record(key, bytes: bytes, pid: pid) }
        }
        report.processes.sort { $0.pid < $1.pid }
        report.files = files.rows
        report.processesComplete = covered && metadataOK
        report.filesComplete = covered && filesOK && files.consistent
        report.listenersComplete = covered && listenersOK
        if includeDocker { docker.inspect(uid: uid, into: &report) }
        return report
    }
}

// Docker is opt-in. Do not consult contexts, environment, credentials, CLI,
// launch services or a remote host. A socket path alone cannot prove that
// Desktop and its VM are up. Unknown runtimes are deliberately skipped.
extension LegacySurvey {
    struct LocalEngine {
        var vm: Identity?
        var endpoint: (owner: Identity, path: String)?

        static func location(_ process: Identity) -> String? {
            let names = ["com.docker.backend", "com.docker.virtualization", "com.docker.vmm",
                         "com.docker.hyperkit", "qemu-system-aarch64", "qemu-system-x86_64"]
            guard names.contains(process.name) else { return nil }
            var buffer = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(process.pid, &buffer, UInt32(buffer.count)) > 0,
                  let path = String(validatingUTF8: buffer) else { return nil }
            for root in ["/Applications", NSHomeDirectory() + "/Applications"] {
                let bundle = root + "/Docker.app/Contents/"
                if path == bundle + "MacOS/" + process.name ||
                   path == bundle + "Resources/bin/" + process.name { return root }
            }
            return nil
        }

        mutating func recognize(_ process: Identity) -> Bool {
            guard Self.location(process) != nil else { return false }
            if process.name == "com.docker.backend" { return true }
            vm = process
            return false
        }

        static func standardPath(_ path: String, home: String) -> Bool {
            path == home + "/.docker/run/docker.sock" ||
            path == "/var/run/docker.sock" || path == "/private/var/run/docker.sock"
        }

        mutating func observe(_ socket: socket_info, owner: Identity) {
            guard socket.soi_kind == SOCKINFO_UN, socket.soi_type == SOCK_STREAM,
                  socket.soi_options & Int16(SO_ACCEPTCONN) != 0 else { return }
            var address = socket.soi_proto.pri_un.unsi_addr.ua_sun
            let path = text(&address.sun_path)
            guard Self.standardPath(path, home: NSHomeDirectory()) else { return }
            endpoint = (owner, path)
        }

        private func active(_ owner: Identity, _ uid: uid_t) -> Bool {
            guard let vm, let root = Self.location(owner), Self.location(vm) == root,
                  identity(owner.pid, uid: uid) == owner, identity(vm.pid, uid: uid) == vm else { return false }
            var backend = proc_bsdinfo(), worker = proc_bsdinfo()
            return read(owner.pid, PROC_PIDTBSDINFO, &backend) && read(vm.pid, PROC_PIDTBSDINFO, &worker) &&
                [backend, worker].allSatisfy { $0.pbi_status == SRUN || $0.pbi_status == SSLEEP }
        }

        static func progressing(_ before: proc_taskinfo, _ after: proc_taskinfo) -> Bool {
            after.pti_threadnum > 0 && after.pti_resident_size > 0 &&
                after.pti_total_user >= before.pti_total_user && after.pti_total_system >= before.pti_total_system &&
                (after.pti_total_user > before.pti_total_user || after.pti_total_system > before.pti_total_system)
        }

        func inspect(uid: uid_t, into report: inout Report) {
            // A lingering socket, worker PID or retained memory is insufficient.
            // Look for existing VM activity before any connect, never send a probe.
            var before = proc_taskinfo(), after = proc_taskinfo()
            guard let (owner, path) = endpoint, let vm, active(owner, uid),
                  read(vm.pid, PROC_PIDTASKINFO, &before) else { return }
            Thread.sleep(forTimeInterval: 0.10)
            guard read(vm.pid, PROC_PIDTASKINFO, &after), Self.progressing(before, after),
                  active(owner, uid) else { return }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_uid == uid, info.st_mode & 0o002 == 0 else { return }
            guard let wire = query(path, owner: owner, uid: uid),
                  let items = LegacySurvey.containers(wire), active(owner, uid)
            else { report.dockerStatus = "无法核实本机容器清单"; return }
            report.containers = items
            report.dockerComplete = true
            report.dockerStatus = items.isEmpty ? "本机 Docker 暂无容器" : "本机 Docker · \(items.count) 个容器"
        }

        private func query(_ path: String, owner: Identity, uid: uid_t) -> Data? {
            var address = sockaddr_un()
            let length = MemoryLayout<sockaddr_un>.stride
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
            address.sun_len = UInt8(length)
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var enabled: Int32 = 1
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { return nil }
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(length)) == 0
                }
            }
            var peer = pid_t(), size = socklen_t(MemoryLayout<pid_t>.size)
            guard connected, getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0,
                  peer == owner.pid, active(owner, uid) else { return nil }
            let request = "GET /containers/json?all=1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            let sent = request.withCString { Darwin.send(fd, $0, request.utf8.count, 0) }
            guard sent == request.utf8.count else { return nil }
            let limit = DispatchTime.now() + .milliseconds(1500)
            var response = Data(), chunk = [UInt8](repeating: 0, count: 16_384)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while DispatchTime.now() < limit && response.count <= maxResponse {
                let ready = poll(&descriptor, 1, 75)
                if ready == 0 { continue }
                if ready < 0 { return nil }
                let read = Darwin.recv(fd, &chunk, chunk.count, 0)
                if read == 0 { return response }
                guard read > 0 else { return nil }
                response.append(contentsOf: chunk.prefix(read))
            }
            return nil
        }
    }

    private static let maxResponse = 2 * 1024 * 1024

    // Docker's Go HTTP server can stream a chunked response. Reject ambiguity,
    // redirects and truncation instead of returning an empty/partial inventory.
    private static func body(_ wire: Data) -> Data? {
        let crlf = Data([13, 10])
        guard wire.count <= maxResponse, let cut = wire.range(of: Data([13, 10, 13, 10])),
              cut.lowerBound - wire.startIndex <= 16384,
              let header = String(data: wire[..<cut.lowerBound], encoding: .ascii) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        guard lines.first == "HTTP/1.1 200 OK" || lines.first == "HTTP/1.0 200 OK" else { return nil }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let split = line.firstIndex(of: ":") else { return nil }
            let key = line[..<split].lowercased()
            guard fields[key] == nil else { return nil }
            fields[key] = line[line.index(after: split)...].lowercased().trimmingCharacters(in: .whitespaces)
        }
        guard fields["content-type"]?.split(separator: ";").first == "application/json",
              fields["content-encoding"] == nil else { return nil }
        var rest = wire[cut.upperBound...]
        if let length = fields["content-length"] {
            guard fields["transfer-encoding"] == nil, Int(length) == rest.count else { return nil }
            return rest
        }
        guard fields["transfer-encoding"] == "chunked" else { return nil }
        var bytes = Data()
        for _ in 0..<4096 {
            guard let end = rest.prefix(12).range(of: crlf),
                  let hex = String(data: rest[..<end.lowerBound], encoding: .ascii),
                  let size = Int(hex, radix: 16), size >= 0 else { return nil }
            rest = rest[end.upperBound...]
            guard size <= rest.count - 2, rest.dropFirst(size).starts(with: crlf) else { return nil }
            if size == 0 { return rest.count == 2 ? bytes : nil }
            bytes.append(rest.prefix(size))
            rest = rest.dropFirst(size + 2)
        }
        return nil
    }

    static func containers(_ wire: Data) -> [Container]? {
        // Decode counts only. In particular, never retain commands, labels,
        // bind mount paths, port addresses, environment or image references.
        struct Entry: Decodable {}
        struct Summary: Decodable {
            let Id: String
            let Names: [String]?
            let State: String?
            let Mounts, Ports: [Entry]?
        }
        guard let json = body(wire), let rows = try? JSONDecoder().decode([Summary].self, from: json),
              rows.count <= 512 else { return nil }
        var ids = Set<String>(), result = [Container]()
        for row in rows {
            let id = String(row.Id.prefix(12))
            guard row.Id.utf8.count == 64, row.Id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  ids.insert(id).inserted else { return nil }
            let raw = row.Names?.first ?? ""
            let name = safeLabel(raw.hasPrefix("/") ? String(raw.dropFirst()) : raw)
            let state: String
            switch row.State {
            case "running": state = "运行中"
            case "exited", "created": state = "已停止"
            default: state = "待核实"
            }
            let scope = [row.Mounts.map { "\($0.count) 个挂载" }, row.Ports.map { "\($0.count) 个端口" }]
                .compactMap { $0 }.joined(separator: " · ")
            result.append(Container(id: id, name: name.isEmpty ? "本机容器" : name, state: state,
                                    scope: scope.isEmpty ? "资源范围待核实" : scope, fullID: row.Id))
        }
        return result
    }
}
