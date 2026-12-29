import Foundation
import Darwin

extension MemoryReading {
    static func current(disk:DiskReading?)->MemoryReading {
        var pressure:Int32=0,n=MemoryLayout<Int32>.size
        let known=sysctlbyname("kern.memorystatus_vm_pressure_level",&pressure,&n,nil,0)==0
        var vm=vm_statistics64_data_t(),size=vm_size_t(0)
        let host=mach_host_self()
        defer {mach_port_deallocate(mach_task_self_,host)}
        let words=MemoryLayout<vm_statistics64_data_t>.size/MemoryLayout<integer_t>.stride
        var count=mach_msg_type_number_t(words)
        let ok=host_page_size(host,&size)==KERN_SUCCESS && withUnsafeMutablePointer(to:&vm){ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:words){
                host_statistics64(host,HOST_VM_INFO64,$0,&count)
            }
        }==KERN_SUCCESS && count==words
        let page=UInt64(size)
        return MemoryReading(date:disk?.date ?? Date(),memory:Int64(clamping:ProcessInfo.processInfo.physicalMemory),
            compressed:ok ? Int64(vm.compressor_page_count)*Int64(size) : -1,
            swapUsed:disk?.swap,swapCapacity:disk?.swapAllocated,pressure:known ? pressure:nil,pageSize:page,
            swapIns:ok ? vm.swapins:nil,swapOuts:ok ? vm.swapouts:nil,uptime:ProcessInfo.processInfo.systemUptime,
            wired:ok ? Int64(vm.wire_count)*Int64(size):nil,
            anonymous:ok ? Int64(vm.internal_page_count)*Int64(size):nil,
            purgeable:ok ? Int64(vm.purgeable_count)*Int64(size):nil)
    }
}

struct ServiceScan {
    var tasks=[ServiceEvidence]()
    var partial=false
    var inspected=0
    var omitted=0
    var seen=Set<Int32>()
}

// Only read the fixed-format lifecycle markers from a verified open daemon log.
// Discard the bytes immediately. A missing, rotated or truncated trace is unknown.
enum BuildWitness {
    static func finishedAt(_ bytes:Data,base:UInt64)->UInt64? {
        guard bytes.last==10 else{return nil}
        let prefix=Data("[org.gradle.launcher.daemon.server.".utf8)
        // Examine the final complete lifecycle in reverse. A new command,
        // out-of-order marker or missing start invalidates an older finish.
        let stages=[
            "DaemonRegistryUpdater] Marking the daemon as idle",
            "DaemonStateCoordinator] Command execution: finished",
            "exec.ExecuteBuild] The daemon has finished executing",
            "DaemonRegistryUpdater] Marking the daemon as busy",
            "DaemonStateCoordinator] Command execution: started",
            "DefaultIncomingConnectionHandler] Received command"
        ]
        var cursor=bytes.endIndex,expected=0,marker:UInt64?
        while cursor>bytes.startIndex,let hit=bytes.range(of:prefix,options:.backwards,in:bytes.startIndex..<cursor) {
            cursor=hit.lowerBound
            let head=max(bytes.startIndex,cursor-64)
            let before=bytes[head..<cursor]
            let line=before.lastIndex(of:10).map{$0+1} ?? head
            let intro=String(decoding:bytes[line..<cursor],as:UTF8.self)
            let end=min(bytes.endIndex,hit.upperBound+100)
            let message=String(decoding:bytes[hit.upperBound..<end],as:UTF8.self)
            if expected<=2 && (message.hasPrefix("exec.ExecuteBuild] The daemon has started") || message.hasPrefix("exec.StartBuildOrRespondWithBusy] Daemon is about to start")){return nil}
            guard let stage=stages.firstIndex(where:{message.hasPrefix($0)}) else{continue}
            guard (line>bytes.startIndex || base==0),
                  intro.range(of:#"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}(?:[+-]\d{4}|Z) \[(?:INFO|DEBUG)\] $"#,options:.regularExpression) != nil,
                  stage==expected else{return nil}
            if stage==0 {
                let n=UInt64(cursor-bytes.startIndex)
                guard n<=UInt64.max-base else{return nil}
                marker=base+n
            }
            expected+=1
            if expected==stages.count{return marker}
        }
        return nil
    }
    static func marker(_ path:String,pid:pid_t,started:UInt64)->UInt64? {
        let url=URL(fileURLWithPath:path)
        let version=url.deletingLastPathComponent().lastPathComponent
        let root=NSHomeDirectory()+"/.gradle/daemon"
        guard version.range(of:#"^[0-9]+(?:[.][0-9]+){1,3}(?:-[a-z0-9-]+)?$"#,options:.regularExpression) != nil,
              path==root+"/\(version)/daemon-\(pid).out.log",
              url.resolvingSymlinksInPath().path==path else{return nil}
        let fd=Darwin.open(path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else{return nil}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? file.close()}
        var st=stat(),after=stat()
        guard fstat(fd,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_mode&0o022==0,st.st_uid==getuid(),st.st_nlink==1,
              st.st_size>0,st.st_birthtimespec.tv_sec>=Int(started/1_000_000)-2 else{return nil}
        let base=UInt64(max(st.st_size-1_048_576,0))
        guard (try? file.seek(toOffset:base)) != nil,let data=try? file.read(upToCount:1_048_576),
              data.count==st.st_size-Int64(base),fstat(fd,&after)==0,after.st_size==st.st_size,
              after.st_ctimespec.tv_sec==st.st_ctimespec.tv_sec,after.st_ctimespec.tv_nsec==st.st_ctimespec.tv_nsec else{return nil}
        return finishedAt(data,base:base)
    }
}

enum ResourceProbe {
    static let timeFactor:Double={
        var info=mach_timebase_info_data_t()
        guard mach_timebase_info(&info)==KERN_SUCCESS,info.denom>0 else{return .infinity}
        return Double(info.numer)/Double(info.denom)/1e9
    }()
    static func read<T>(_ pid:pid_t,_ kind:Int32,_ result:inout T)->Bool {
        let size=Int32(MemoryLayout<T>.stride)
        return withUnsafeMutableBytes(of:&result){buf in proc_pidinfo(pid,kind,0,buf.baseAddress,size)==size}
    }
    static func text<T>(_ value:inout T)->String {
        withUnsafeBytes(of:&value){buf in
            guard let n=buf.firstIndex(of:0) else{return ""}
            return String(bytes:buf.prefix(n),encoding:.utf8) ?? ""
        }
    }
    private static func path(_ pid:pid_t)->String {
        var buf=[CChar](repeating:0,count:4096)
        let n=proc_pidpath(pid,&buf,4096)
        guard n>0,n<4096 else{return ""}
        return String(validatingUTF8:buf) ?? ""
    }
    private static func cwd(_ pid:pid_t)->String {
        var info=proc_vnodepathinfo()
        return read(pid,PROC_PIDVNODEPATHINFO,&info) ? text(&info.pvi_cdir.vip_path):""
    }
    private static func start(_ p:proc_bsdinfo)->UInt64 {p.pbi_start_tvsec*1_000_000+p.pbi_start_tvusec}
    private static func own(_ p:proc_bsdinfo)->Bool {
        let uid=getuid()
        return uid != 0 && p.pbi_uid==uid && p.pbi_ruid==uid && p.pbi_svuid==uid && p.pbi_flags & UInt32(PROC_FLAG_SYSTEM)==0
    }
    // A kernel audit token binds a single process generation. No signal is
    // ever sent by PID, name, parent group or command line.
    private static func identity(_ pid:pid_t)->audit_token_t? {
        guard pid>1,pid != getpid() else{return nil}
        var port=mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_,pid,&port)==KERN_SUCCESS else{return nil}
        defer{mach_port_deallocate(mach_task_self_,port)}
        var t=audit_token_t()
        let words=MemoryLayout<audit_token_t>.size/MemoryLayout<integer_t>.stride
        var size=mach_msg_type_number_t(words)
        let ok=withUnsafeMutablePointer(to:&t){ptr in ptr.withMemoryRebound(to:integer_t.self,capacity:words){
            task_info(port,task_flavor_t(TASK_AUDIT_TOKEN),$0,&size)
        }}
        guard ok==KERN_SUCCESS,size==words,t.val.1==getuid(),t.val.3==getuid(),t.val.5==UInt32(pid),t.val.7>0 else{return nil}
        return t
    }
    private struct Connections {
        var listeners=0,clients=0
        var javaLauncher=false,kotlin=false
        var log:String?
        var complete=true
    }
    private static func localOnly(_ socket:socket_info)->Bool {
        var addr=socket.soi_proto.pri_tcp.tcpsi_ini.insi_laddr
        let v4=UInt32(bigEndian:addr.ina_46.i46a_addr4.s_addr)
        // A dual-stack Java listener may have AF_INET6 and INI_IPV4.
        if socket.soi_family==AF_INET || socket.soi_family==AF_INET6 && socket.soi_proto.pri_tcp.tcpsi_ini.insi_vflag==INI_IPV4{return v4>>24==127}
        if socket.soi_family==AF_INET6{
            return withUnsafeBytes(of:&addr.ina_6){
                ($0.prefix(15).allSatisfy{$0==0} && $0.last==1) ||
                ($0.prefix(10).allSatisfy{$0==0} && $0[10]==255 && $0[11]==255 && v4>>24==127)
            }
        }
        return false
    }
    private static func connections(_ pid:pid_t,java:Bool)->Connections {
        var c=Connections()
        let length=proc_pidinfo(pid,PROC_PIDLISTFDS,0,nil,0)
        let stride=MemoryLayout<proc_fdinfo>.stride
        guard length>0,Int(length)<=8192*stride else{c.complete=false;return c}
        let count=Int(length)/stride+32
        var fds=[proc_fdinfo](repeating:proc_fdinfo(),count:count)
        let size=Int32(stride*count)
        let used=proc_pidinfo(pid,PROC_PIDLISTFDS,0,&fds,size)
        guard used>0,used<size,Int(used)%stride==0 else{c.complete=false;return c}
        for f in fds.prefix(Int(used)/stride){
            if f.proc_fdtype==PROX_FDTYPE_SOCKET {
                var s=socket_fdinfo()
                let n=Int32(MemoryLayout<socket_fdinfo>.stride)
                guard proc_pidfdinfo(pid,f.proc_fd,PROC_PIDFDSOCKETINFO,&s,n)==n else{c.complete=false;continue}
                let socket=s.psi
                let empty=socket.soi_qlen==0 && socket.soi_incqlen==0 && socket.soi_rcv.sbi_cc==0 && socket.soi_snd.sbi_cc==0
                if socket.soi_kind==SOCKINFO_TCP {
                    if socket.soi_proto.pri_tcp.tcpsi_state != TSI_S_LISTEN || !empty {c.clients+=1}
                    else if localOnly(socket) {c.listeners+=1}
                    else {c.complete=false}
                }else if java && empty && socket.soi_kind==SOCKINFO_UN &&
                    socket.soi_proto.pri_un.unsi_conn_so==0 && socket.soi_state & 0x30 == 0x30 {
                    // Both halves of this Unix stream have shut down.
                    continue
                }else if java && empty && socket.soi_kind==SOCKINFO_IN && socket.soi_type==SOCK_DGRAM &&
                    socket.soi_proto.pri_in.insi_fport==0 && socket.soi_state==0 {
                    // Unconnected Java datagram socket with empty queues.
                    continue
                }else{c.complete=false}
            }else if java && f.proc_fdtype==PROX_FDTYPE_VNODE {
                var v=vnode_fdinfowithpath()
                let n=Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
                guard proc_pidfdinfo(pid,f.proc_fd,PROC_PIDFDVNODEPATHINFO,&v,n)==n else{c.complete=false;continue}
                let name=text(&v.pvip.vip_path)
                if name.hasSuffix("/daemon-\(pid).out.log") {c.log=name}
                if name.contains("/lib/gradle-launcher-") || name.contains("/lib/gradle-daemon-main-") {c.javaLauncher=true}
                if name.contains("/kotlin-daemon-") && name.hasSuffix(".jar"){c.kotlin=true}
            }
        }
        return c
    }


    private static func appName(_ executable:String)->String? {
        guard let r=executable.range(of:".app/Contents/") else{return nil}
        return (String(executable[..<r.lowerBound]) as NSString).lastPathComponent
    }
    static func sample(_ pid:pid_t,all:Bool=false)->ServiceEvidence? {
        guard pid>1,pid != getpid() else{return nil}
        var p=proc_taskallinfo()
        guard read(pid,PROC_PIDTASKALLINFO,&p),own(p.pbsd),p.pbsd.pbi_pid==UInt32(pid) else{return nil}
        let parent=Int32(p.pbsd.pbi_ppid)
        let started=start(p.pbsd)
        let rss=Int64(clamping:p.ptinfo.pti_resident_size)
        var usage=rusage_info_v4()
        let valid=withUnsafeMutablePointer(to:&usage){ ptr in
            ptr.withMemoryRebound(to:rusage_info_t?.self,capacity:1){proc_pid_rusage(pid,RUSAGE_INFO_V4,$0)}
        }==0
        let footprint=valid ? Int64(clamping:usage.ri_phys_footprint):0
        let executable=path(pid),leaf=(executable as NSString).lastPathComponent
        let name=leaf.isEmpty ? text(&p.pbsd.pbi_name):leaf
        let kind=name.lowercased(),java=kind=="java"
        let model=["llama-server","ollama_llama_server","llama-server-metal"].contains(kind)
        if !all && !java && !model && max(rss,footprint)<32*1024*1024{return nil}
        let owner=appName(executable)
        var role:ServiceRole=owner==nil ? .worker:.app
        if executable.hasPrefix("/System/") || executable.hasPrefix("/usr/") || executable.isEmpty {role = .system}
        else if ["blender","xcode","studio","qemu","emulator","render","simulator","photoshop","after effects","final cut","premiere","codex","cursor","visual studio code"].contains(where:(owner ?? name).lowercased().contains){role = .editor}
        let exiting=p.pbsd.pbi_flags & UInt32(PROC_FLAG_INEXIT) != 0 || p.pbsd.pbi_status==5
        var data=Connections(),parentInfo=proc_bsdinfo(),parentName="",work="",generation:UInt32=0
        var parentStart:UInt64=0
        var complete=valid,children=0,finished:UInt64=0,managed=false,proof=""
        var busy=p.pbsd.pbi_flags & UInt32(PROC_FLAG_TRACED|PROC_FLAG_PPWAIT) != 0
        if java || model {
            work=cwd(pid)
            data=connections(pid,java:java)
            if model{role = .model}
            else if data.log != nil || data.javaLauncher {role = .gradle}
            else if data.kotlin{role = .kotlin}
            if role.service && !exiting && rss>0{
                generation=identity(pid)?.val.7 ?? 0
                let parentPath=path(parent)
                parentName=(parentPath as NSString).lastPathComponent
                if parent==1{parentName="launchd"}
                else if read(parent,PROC_PIDTBSDINFO,&parentInfo) && own(parentInfo),!parentPath.isEmpty{
                    parentStart=start(parentInfo)
                }else{complete=false}
                complete=complete && !work.isEmpty && generation>0 && !busy
                var childPids=[pid_t](repeating:0,count:256)
                // Buffer capacity is measured in bytes. The result counts PIDs.
                let childCount=childPids.withUnsafeMutableBytes { buffer in
                    proc_listchildpids(pid,buffer.baseAddress,Int32(buffer.count))
                }
                if childCount<0 || Int(childCount)>=childPids.count {
                    complete=false
                }else{
                    children=Int(childCount)
                }
                if role == .gradle,let log=data.log {
                    managed=data.javaLauncher && work==(log as NSString).deletingLastPathComponent && parent==1
                    if managed,let marker=BuildWitness.marker(log,pid:pid,started:started){
                        finished=marker
                        proof="本次构建已结束，Gradle 报告空闲"
                    }else{proof="检测到 Gradle 服务，等待明确的构建结束记录"}
                }else if role == .model {
                    let server=connections(parent,java:false)
                    let family=appName(parentPath)
                    let paired=family==owner && family != nil && family != "" &&
                        ["Ollama","LM Studio","Jan"].contains(family ?? "") &&
                        parentPath.split(separator:"/").dropLast().count>1 &&
                        parentPath.components(separatedBy:".app/Contents/").first==executable.components(separatedBy:".app/Contents/").first
                    let sibling=(parentPath as NSString).deletingLastPathComponent==(executable as NSString).deletingLastPathComponent &&
                        ["ollama","llama-swap"].contains(parentName.lowercased())
                    managed=parent>1 && parentStart>0 && (paired || sibling) && server.complete && server.listeners>0
                    if server.clients>0 && managed{busy=true}
                    proof=managed ? "已核对管理它的主服务，等待任务完成" : "模型进程与主服务分开显示"
                }else{proof="等待可验证的任务结束记录"}
                var after=proc_bsdinfo()
                guard read(pid,PROC_PIDTBSDINFO,&after),own(after),start(after)==started,
                      after.pbi_ppid==p.pbsd.pbi_ppid,path(pid)==executable,cwd(pid)==work else{return nil}
            }
        }
        let id=ServiceIdentity(pid:pid,uid:p.pbsd.pbi_uid,start:started,parent:parent,parentStart:parentStart,
            executable:executable,cwd:work,generation:generation)
        let title=role.service ? (role == .model ? name:role.rawValue) : (owner ?? (name.isEmpty ? "本机进程":name))
        let cpu=(Double(usage.ri_user_time)+Double(usage.ri_system_time))*timeFactor
        return ServiceEvidence(id:id,title:String(title.prefix(80)),role:role,
            date:Date(),uptime:ProcessInfo.processInfo.systemUptime,footprint:footprint,rss:rss,cpu:cpu,
            parentName:parentName,footprintKnown:valid,observed:complete && cpu.isFinite,exited:exiting,
            consumers:data.complete || data.clients>0 ? data.clients:nil,listeners:data.listeners,childCount:children,busy:busy,
            managed:managed,completion:finished,proof:proof)
    }

    static func scan()->ServiceScan {
        var scan=ServiceScan()
        var pids=[pid_t](repeating:0,count:16384)
        let n=Int(proc_listallpids(&pids,Int32(pids.count*MemoryLayout<pid_t>.stride)))
        guard n>0,n<pids.count else{scan.partial=true;return scan}
        let now=ProcessInfo.processInfo.systemUptime
        for pid in pids.prefix(n) where pid>1 && pid != getpid() {
            if ProcessInfo.processInfo.systemUptime-now>4{scan.partial=true;break}
            scan.seen.insert(pid)
            scan.inspected+=1
            if let item=sample(pid){scan.tasks.append(item)}else{scan.omitted+=1}
        }
        scan.tasks.sort{$0.rank>$1.rank}
        return scan
    }
    // Rebuild the identity and evidence before the single graceful request.
    // If the process was replaced the kernel also checks the audit token.
    // The only signal path is reached through a desktop confirmation.
    // Share the engine's nonblocking lock. Refuse to operate on a
    // symlink, a borrowed store, or while another session is mutating it.
    static func withMutationLock(_ store:String,action:()->Bool)->Bool{
        let directory=Darwin.open(store,O_DIRECTORY|O_NOFOLLOW|O_RDONLY|O_CLOEXEC)
        guard directory>=0 else{return false}
        defer{Darwin.close(directory)}
        var info=stat()
        guard fstat(directory,&info)==0,info.st_uid==getuid(),info.st_mode & 0o022==0 else{return false}
        let fd=Darwin.openat(directory,"lock",O_RDWR|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return false}
        defer{Darwin.close(fd)}
        guard fstat(fd,&info)==0,info.st_uid==getuid(),info.st_nlink==1,
              (info.st_mode & S_IFMT)==S_IFREG,info.st_mode & 0o022==0,
              flock(fd,LOCK_EX|LOCK_NB)==0 else{return false}
        return action()
    }
    static func requestExit(_ review:ExitReview,decision:ServiceDecision,approved:()->Bool)->Bool {
        withMutationLock(NSHomeDirectory()+"/.dustkeeper-pet"){
            guard approved() else{return false}
            return requestVerifiedExit(review,decision:decision,approved:approved)
        }
    }
    private static func requestVerifiedExit(_ review:ExitReview,decision:ServiceDecision,approved:()->Bool)->Bool {
        let id=review.selected.id
        guard review.valid(decision,at:ProcessInfo.processInfo.systemUptime),
              decision.sample.role == .gradle,
              var token=identity(id.pid),token.val.7==id.generation,
              let live=sample(id.pid,all:true),live.id==id,live.restriction==nil,
              live.role==decision.sample.role,live.observed,live.managed,!live.busy,!live.exited,live.childCount==0,
              live.rss>0,live.consumers==0,live.listeners==decision.sample.listeners,
              live.completion==decision.sample.completion,
              live.cpu>=decision.sample.cpu,live.cpu-decision.sample.cpu<=0.015,
              live.rank<=decision.sample.rank+4*1024*1024,
              review.valid(decision,at:ProcessInfo.processInfo.systemUptime),approved() else{return false}
        return proc_signal_with_audittoken(&token,SIGTERM)==0
    }
}

