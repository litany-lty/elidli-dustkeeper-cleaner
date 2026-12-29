import Foundation
import Darwin

/// Only the actual parent may offer its own unlinked scratch descriptor.
/// Never accept a caller-supplied PID or file path. Scope of this evidence is
/// the original holder, not the filesystem's reclaimable bytes or other owners.
struct LeaseWitness:Codable,Equatable {
    enum Outcome:String,Codable {case present, absent, unknown}
    let pid:Int32
    let start:UInt64
    let object:String

    static func identity(_ pid:Int32)->UInt64? {
        var p=proc_bsdinfo()
        let n=Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard pid>1,proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&p,n)==n,
              p.pbi_pid==UInt32(pid),p.pbi_uid==getuid(),p.pbi_ruid==getuid(),p.pbi_svuid==getuid(),
              p.pbi_status != 5,p.pbi_flags & UInt32(PROC_FLAG_INEXIT)==0 else{return nil}
        return p.pbi_start_tvsec*1_000_000+p.pbi_start_tvusec
    }
    private static func inode(_ pid:Int32,_ fd:Int32)->String? {
        var vnode=vnode_fdinfo()
        let n=Int32(MemoryLayout<vnode_fdinfo>.stride)
        guard proc_pidfdinfo(pid,fd,PROC_PIDFDVNODEINFO,&vnode,n)==n else{return nil}
        let s=vnode.pvi.vi_stat
        guard s.vst_mode&S_IFMT==S_IFREG,s.vst_nlink==0,s.vst_uid==getuid(),s.vst_ino>0 else{return ""}
        return LeaseEntry.digest("file/\(s.vst_dev)/\(s.vst_ino)")
    }
    static func bind(fd:Int32,owner:Int32=getppid())throws->Self{
        guard fd>=0,let started=identity(owner),let key=inode(owner,fd),!key.isEmpty,
              identity(owner)==started else{throw LeaseFailure.blocked}
        return Self(pid:owner,start:started,object:key)
    }
    func inspect()->Outcome{
        guard Self.identity(pid)==start else{return .unknown}
        var fds=[proc_fdinfo](repeating:proc_fdinfo(),count:8192)
        let stride=MemoryLayout<proc_fdinfo>.stride
        let bytes=Int(fds.withUnsafeMutableBytes{proc_pidinfo(pid,PROC_PIDLISTFDS,0,$0.baseAddress,Int32($0.count))})
        guard bytes>0,bytes%stride==0,bytes/stride<fds.count else{return .unknown}
        var complete=true
        for f in fds.prefix(bytes/stride) where f.proc_fdtype==PROX_FDTYPE_VNODE {
            guard let k=Self.inode(pid,f.proc_fd) else{complete=false;continue}
            if k==object{return .present}
        }
        return complete && Self.identity(pid)==start ? .absent:.unknown
    }
}
