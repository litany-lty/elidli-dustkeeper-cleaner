import Foundation
import Darwin


struct GrowthKey:Hashable {
    let device:Int32
    let inode:UInt64
    let born:Int64
}
struct GrowthFile{
    let key:GrowthKey
    let amount:Int64
    let logical:Int64
    let changed:Int64
    let zone:GrowthZone
    static func sample(_ path:String,_ zone:GrowthZone,device:Int32)->Self? {
        // Never follow a changed ancestor or read the file's content.
        let fd=open(path,O_EVTONLY|O_NOFOLLOW_ANY|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return nil}
        defer{close(fd)}
        guard let st=try? ArchiveID.descriptor(fd),st.dev==device,st.regular,
              st.links==1,st.owner==getuid(),st.flags & 0x40000000==0,st.birth>0,st.size>=0,
              let b=ArchiveFS.exclusive(path,st),b>=0,b<1<<55,
              let end=try? ArchiveID.descriptor(fd),end.sameNode(st),end.links==1,end.size==st.size,end.changed==st.changed else{return nil}
        return Self(key:GrowthKey(device:device,inode:st.ino,born:st.birth),amount:b,logical:st.size,changed:st.changed,zone:zone)
    }
}
struct GrowthWriter:Equatable {
    let name:String
    let pid:Int32
    let birth:UInt64
    let fd:Int32
    let offset:Int64
    func matches(_ other:Self)->Bool{pid==other.pid && birth==other.birth && fd==other.fd && name==other.name}
}
struct GrowthHandles {
    var writers=[UInt64:GrowthWriter]()
    var shared=Set<UInt64>()
    var unlinked:Int64=0
    var busy=Set<UInt64>(),heldUnlinked=Set<UInt64>()
    var incomplete=false
    fileprivate static func identity(_ pid:pid_t)->(UInt64,String)?{
        var p=proc_bsdinfo()
        let n=Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard pid>1,proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&p,n)==n,p.pbi_pid==UInt32(pid),
              p.pbi_uid==getuid(),p.pbi_ruid==getuid(),p.pbi_svuid==getuid(),
              p.pbi_status != 5,p.pbi_start_tvsec>0 else{return nil}
        let name=withUnsafeBytes(of:&p.pbi_name){buf in String(decoding:buf.prefix(while:{$0 != 0}),as:UTF8.self)}
        return (p.pbi_start_tvsec*1_000_000+p.pbi_start_tvusec,GrowthLocations.display(name,default:"其他应用"))
    }
    // File descriptors and kernel identity only. No command line, environment
    // variables, network traffic or process memory.
    static func current(device:Int32,limit:Double=0.28,only:Set<Int32>?=nil)->Self{
        var v=Self()
        let end=ProcessInfo.processInfo.systemUptime+limit
        var ids=[pid_t](repeating:0,count:4096)
        let n=ids.withUnsafeMutableBytes{Int(proc_listpids(UInt32(PROC_UID_ONLY),getuid(),$0.baseAddress,Int32($0.count)))}
        guard n>0,n%4==0,n<=ids.count*4 else{v.incomplete=true;return v}
        v.incomplete=n==ids.count*4
        var fds=[proc_fdinfo](repeating:proc_fdinfo(),count:4096)
        var orphan=Set<UInt64>(),remaining=100000
        let stride=MemoryLayout<proc_fdinfo>.stride
        for pid in ids.prefix(n/4) where pid>1 && (only?.contains(pid) ?? true) {
            if remaining<=0 || ProcessInfo.processInfo.systemUptime>end{v.incomplete=true;break}
            guard let owner=identity(pid) else{v.incomplete=true;continue}
            let count=fds.withUnsafeMutableBytes{Int(proc_pidinfo(pid,PROC_PIDLISTFDS,0,$0.baseAddress,Int32($0.count)))}
            guard count>=0,count%stride==0,count<=fds.count*stride else{v.incomplete=true;continue}
            if count==0 || count==fds.count*stride{v.incomplete=true}
            var byProcess=[(UInt64,GrowthWriter)]()
            for f in fds.prefix(count/stride) where f.proc_fdtype==PROX_FDTYPE_VNODE {
                remaining-=1
                if remaining<=0 || (remaining%128==0 && ProcessInfo.processInfo.systemUptime>end){v.incomplete=true;break}
                var vn=vnode_fdinfo()
                let size=Int32(MemoryLayout<vnode_fdinfo>.stride)
                guard proc_pidfdinfo(pid,f.proc_fd,PROC_PIDFDVNODEINFO,&vn,size)==size else{v.incomplete=true;continue}
                let x=vn.pvi.vi_stat
                guard x.vst_dev==device,x.vst_uid==getuid(),x.vst_ino>0,x.vst_mode&S_IFMT==S_IFREG else{continue}
                if x.vst_nlink==0{
                    v.heldUnlinked.insert(x.vst_ino)
                    if orphan.insert(x.vst_ino).inserted && x.vst_blocks>0 && x.vst_blocks<1<<43 {v.unlinked+=x.vst_blocks*512}
                    continue
                }
                guard x.vst_nlink==1 else{continue}
                v.busy.insert(x.vst_ino)
                guard vn.pfi.fi_openflags & 2 != 0 else{continue}
                let item=GrowthWriter(name:owner.1,pid:pid,birth:owner.0,fd:f.proc_fd,offset:vn.pfi.fi_offset)
                byProcess.append((x.vst_ino,item))
            }
            guard !byProcess.isEmpty else{continue}
            guard let now=identity(pid),now.0==owner.0,now.1==owner.1 else{v.incomplete=true;continue}
            for (key,item) in byProcess{
                if let prior=v.writers[key],!prior.matches(item){v.shared.insert(key)}
                v.writers[key]=item
            }
        }
        for key in v.shared{v.writers[key]=nil}
        return v
    }
}

// Kernel I/O counters describe traffic, not reclaimed or newly allocated space.
// Never persist process identifiers. Only compare the same user and launch.
struct GrowthWrite:Codable,Equatable,Identifiable{
    let name:String
    let bytes:Int64
    var id:String{name}
    static func top(_ items:[GrowthWrite],limit:Int=6)->[GrowthWrite]{
        var m=[String:Int64]()
        for record in items where record.bytes>0{
            let previous=m[record.name,default:0]
            m[record.name]=previous+min(Int64.max-previous,record.bytes)
        }
        var all=[GrowthWrite]()
        for (k,v) in m{all.append(GrowthWrite(name:k,bytes:v))}
        all.sort{a,b in if a.bytes==b.bytes{return a.name<b.name};return a.bytes>b.bytes}
        return Array(all.prefix(limit))
    }
}
struct GrowthIO {
    struct Meter{
        let name:String
        let launched:UInt64
        let written:UInt64
    }
    var samples=[Int32:Meter]()
    static func current()->GrowthIO{
        var result=GrowthIO()
        var ids=[pid_t](repeating:0,count:4096)
        let n=ids.withUnsafeMutableBytes{Int(proc_listpids(UInt32(PROC_UID_ONLY),getuid(),$0.baseAddress,Int32($0.count)))}
        guard n>0,n<=ids.count*4,n%4==0 else{return result}
        for pid in ids.prefix(n/4) where pid>1 {
            guard let owner=GrowthHandles.identity(pid) else{continue}
            var info=rusage_info_v2()
            let code=withUnsafeMutablePointer(to:&info){$0.withMemoryRebound(to:rusage_info_t?.self,capacity:1){proc_pid_rusage(pid,RUSAGE_INFO_V2,$0)}}
            if code==0 && info.ri_proc_start_abstime>0,let end=GrowthHandles.identity(pid),end==owner{
                result.samples[pid]=Meter(name:owner.1,launched:info.ri_proc_start_abstime,written:info.ri_diskio_byteswritten)
            }
        }
        return result
    }
    func since(_ previous:GrowthIO)->[GrowthWrite]{
        var changes=[GrowthWrite]()
        for (pid,m) in samples {
            guard let old=previous.samples[pid],old.name==m.name,m.launched==old.launched,
                  m.written>old.written,m.written-old.written<1<<48 else{continue}
            changes.append(GrowthWrite(name:m.name,bytes:Int64(m.written-old.written)))
        }
        return GrowthWrite.top(changes.filter{$0.bytes>=65536})
    }
}

