import Darwin
import Foundation

// All identities, descriptors and responses are synthetic. These checks never
// enumerate host processes, open a file, contact a socket or start a daemon.
func checkLegacySurvey() {
    typealias Survey = LegacySurvey
    let empty = Survey.Report()
    check(!empty.processesComplete && !empty.filesComplete && !empty.listenersComplete &&
          !empty.dockerComplete && empty.containers.isEmpty, "missing evidence cannot establish idle or absent")
    var f = vinfo_stat()
    f.vst_dev = 10
    f.vst_ino = 42
    f.vst_uid = 501
    f.vst_mode = S_IFREG | 0o600
    f.vst_size = 1_048_576
    f.vst_blocks = 0
    var scan = Survey.Descriptors()
    scan.file(f, uid: 502)
    f.vst_nlink = 1
    scan.file(f, uid: 501)
    f.vst_nlink = 0
    f.vst_mode = S_IFDIR
    scan.file(f, uid: 501)
    f.vst_mode = S_IFREG
    f.vst_size -= 1
    scan.file(f, uid: 501)
    f.vst_size = -1
    scan.file(f, uid: 501)
    check(scan.files.isEmpty, "ignore foreign, linked, non-regular, small and invalid entries")
    f.vst_size = 1_048_576
    scan.file(f, uid: 501)
    scan.file(f, uid: 501)
    f.vst_dev = 11
    scan.file(f, uid: 501)
    var ledger = Survey.Files()
    for (file, bytes) in scan.files {
        ledger.record(file, bytes: bytes, pid: 81)
        ledger.record(file, bytes: bytes, pid: 77)
    }
    let rows = ledger.rows
    check(ledger.consistent && rows.count == 2 && rows.map(\.device) == [11, 10] &&
          rows.allSatisfy { $0.pids == [77, 81] && $0.bytes == 1_048_576 && $0.inode == 42 },
          "logical size, inclusive MiB, separate devices and one entry across inherited/duplicated handles")
    ledger.record(.init(device: 11, inode: 42), bytes: 2_097_152, pid: 81)
    check(!ledger.consistent && ledger.rows.count == 2 && ledger.rows.first?.bytes == 2_097_152,
          "a changing length is partial, never double counted")
    f.vst_ino = 0
    scan.file(f, uid: 501)
    check(!scan.filesComplete, "missing inode does not merge unrelated data")

    var socket = socket_info()
    socket.soi_kind = Int32(SOCKINFO_UN)
    scan.tcp(socket)
    check(scan.ports.isEmpty && scan.connections == 0, "ignore unrelated protocols")
    socket.soi_kind = Int32(SOCKINFO_TCP)
    socket.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN
    socket.soi_proto.pri_tcp.tcpsi_ini.insi_lport = Int32(UInt16(51235).bigEndian)
    scan.tcp(socket)
    socket.soi_qlen = 2
    socket.soi_incqlen = 1
    scan.tcp(socket)
    socket.soi_proto.pri_tcp.tcpsi_state = TSI_S_ESTABLISHED
    scan.tcp(socket)
    check(scan.ports == [51235] && scan.connections == 4 && scan.listenersComplete,
          "network-order ports, duplicate listeners, queued activity and established connections")
    socket.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN
    socket.soi_proto.pri_tcp.tcpsi_ini.insi_lport = 0
    scan.tcp(socket)
    check(!scan.listenersComplete && !scan.ports.contains(0), "an invalid port is an unknown observation")

    let node = Survey.Identity(pid: 98, parent: 92, start: 120, name: "node")
    let shell = Survey.Identity(pid: 92, parent: 84, start: 110, name: "zsh")
    let codex = Survey.Identity(pid: 84, parent: 1, start: 109, name: "Codex")
    let tree: [Int32: Survey.Identity] = [92: shell, 84: codex]
    check(Survey.ancestor(node) { tree[$0] } == ("Codex", true), "AI clue across verified shell parent")
    let reused = Survey.Identity(pid: 92, parent: 1, start: 121, name: "Codex")
    check(Survey.ancestor(node) { _ in reused } == ("", false), "PID reuse cannot imply ancestry")
    let lookalike = Survey.Identity(pid: 92, parent: 1, start: 119, name: "not-codex")
    check(Survey.ancestor(node) { _ in lookalike } == ("", true), "no substring attribution")
    check(Survey.ancestor(node) { _ in nil } == ("", false), "missing parent cannot imply orphan")
    check(Survey.safeLabel("清理器") == "清理器" && Survey.safeLabel("x\u{202e}y").isEmpty &&
          Survey.safeLabel("/private/project").isEmpty && Survey.safeLabel(".hidden").isEmpty,
          "only safe leaf labels survive")

    let standard = Survey.LocalEngine.standardPath
    check(standard("/fixture/.docker/run/docker.sock", "/fixture") && standard("/var/run/docker.sock", "/fixture") &&
          !standard("tcp://runtime:2375", "/fixture") && !standard("/fixture/../other/docker.sock", "/fixture"),
          "ignore remote and custom Docker endpoints")
    var worker = proc_taskinfo()
    worker.pti_threadnum = 2
    worker.pti_resident_size = 10_000_000
    var advanced = worker
    advanced.pti_total_user += 1
    check(!Survey.LocalEngine.progressing(worker, worker) && Survey.LocalEngine.progressing(worker, advanced) &&
          !Survey.LocalEngine.progressing(advanced, worker), "skip stopped or reset virtual machine before connect")
    func reply(_ body: String, code: String = "200 OK", headers: String? = nil) -> Data {
        let length = headers ?? "Content-Length: \(body.utf8.count)"
        return Data("HTTP/1.1 \(code)\r\nContent-Type: application/json\r\n\(length)\r\n\r\n\(body)".utf8)
    }
    let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
    let c = String(repeating: "c", count: 64)
    let json = """
    [{"Id":"\(a)","Names":["/api-1"],"State":"running","Mounts":[{"Source":"/private/input"}],
      "Ports":[{"IP":"fake"}],"Command":"PRIVATE","Labels":{"protected":"do not expose"}},
     {"Id":"\(b)","Names":["/../../input"],"State":"exited"},
     {"Id":"\(c)","State":"paused"}]
    """
    let local = Survey.containers(reply(json)) ?? []
    check(local.map(\.state) == ["运行中", "已停止", "待核实"] && local.map(\.name) == ["api-1", "本机容器", "本机容器"] &&
          local.first?.id == "aaaaaaaaaaaa" && local.first?.scope == "1 个挂载 · 1 个端口" &&
          !String(describing: local).contains("PRIVATE") && !String(describing: local).contains("/private"),
          "reduce local Docker summaries, discard sensitive metadata and unknown states")
    let chunked = "Transfer-Encoding: chunked"
    check(Survey.containers(reply("1\r\n[\r\n1\r\n]\r\n0\r\n\r\n", headers: chunked))?.isEmpty == true,
          "an explicit empty, complete chunked list")
    for bad in [reply("[]", code: "302 Found"), reply("[]", headers: "Content-Length: 3"),
                reply("[]", headers: "Content-Length: 2\r\n" + chunked),
                reply("2\r\n[]\r\n", headers: chunked), reply("ffffffffffff\r\n", headers: chunked),
                reply("[{\"Id\":\"invalid\"}]"), reply("[{\"Id\":\"\(a)\"},{\"Id\":\"\(a)\"}]"),
                reply(String(repeating: " ", count: 2_097_152) + "[]")] {
        check(Survey.containers(bad) == nil, "refuse incomplete, oversized, ambiguous or redirected Docker data")
    }
}
