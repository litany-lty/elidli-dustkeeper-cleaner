import Foundation
import Darwin

/// A small, local record. Read and publish against the same directory,
/// generation and byte limit. Callers retain their own schema and lock.
struct AgentDocumentStore {
    let parent:ArchiveID?
    let name:String
    let limit:Int
    let identity:ArchiveID?
    let bytes:Data?

    init(_ dir:Int32,_ name:String,limit:Int,restricted:Bool=true,read:Bool=true,ownerOnly:Bool=false)throws {
        guard !name.contains("/"),name != ".",name != "..",!name.isEmpty else{throw ArchiveIssue.unsafe}
        self.name=name
        self.limit=limit
        if dir<0 {parent=nil;identity=nil;bytes=nil;return}
        parent=try ArchiveID.descriptor(dir)
        guard parent?.owner==getuid(),parent?.dir==true else{throw ArchiveIssue.unsafe}
        do{identity=try ArchiveID.at(dir,name)}
        catch {guard errno==ENOENT else{throw error};identity=nil}
        guard let id=identity else{bytes=nil;return}
        guard id.owner==getuid(),id.links==1,id.regular,id.flags & 0x40000000==0,(0...limit).contains(Int(id.size)),
              !ownerOnly || (id.size>0 && id.mode&0o7777==0o600),
              !restricted || id.mode&0o077==0 else{throw ArchiveIssue.unsafe}
        guard read else{bytes=nil;return}
        let fd=openat(dir,name,O_RDONLY|O_NOFOLLOW_ANY|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else{throw ArchiveIssue.unsafe}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? f.close()}
        guard try ArchiveID.descriptor(fd)==id,let data=try f.read(upToCount:Int(id.size)+1),
              data.count==id.size,try ArchiveID.descriptor(fd)==id,try ArchiveID.at(dir,name)==id else{throw ArchiveIssue.changed}
        bytes=data
    }
    // Foundation presents the system's two temporary roots as /var or /tmp.
    // Keep O_NOFOLLOW_ANY for every component below those root aliases.
    private static func directory(_ url:URL)->URL{
        let root=url.deletingLastPathComponent()
        guard let key=root.pathComponents.dropFirst().first,["var","tmp"].contains(key),
              (try? FileManager.default.destinationOfSymbolicLink(atPath:"/"+key))=="private/"+key else{return root}
        return URL(fileURLWithPath:"/private"+root.path,isDirectory:true)
    }
    init(_ url:URL,limit:Int)throws{
        let fd=open(Self.directory(url).path,ArchiveFS.folder)
        guard fd>=0 || errno==ENOENT else{throw ArchiveIssue.unsafe}
        defer{if fd>=0{close(fd)}}
        try self.init(fd,url.lastPathComponent,limit:limit,restricted:false)
    }
    func save(_ data:Data,to file:URL)throws{
        let path=Self.directory(file)
        if parent==nil {
            let root=try ArchiveFS.fd(path.deletingLastPathComponent().path)
            defer{close(root)}
            guard try ArchiveID.descriptor(root).owner==getuid(),mkdirat(root,path.lastPathComponent,0o700)==0 else{throw ArchiveIssue.changed}
        }
        let fd=try ArchiveFS.fd(path.path)
        defer{close(fd)}
        guard file.lastPathComponent==name else{throw ArchiveIssue.unsafe}
        try save(data,in:fd)
    }
    func save(_ data:Data,in dir:Int32,verify:((Data)throws->Bool)?=nil)throws {
        let d=try ArchiveID.descriptor(dir)
        guard data.count<=limit,d.dir,d.owner==getuid(),parent?.sameNode(d) != false else{throw ArchiveIssue.changed}
        let tmp=".pending-"+UUID().uuidString
        let fd=openat(dir,tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else{throw ArchiveIssue.unsafe}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{
            if let stored=try? ArchiveID.descriptor(fd),(try? ArchiveID.at(dir,tmp))==stored {_=unlinkat(dir,tmp,0)}
            try? f.close()
        }
        try f.write(contentsOf:data)
        try f.synchronize()
        let stored=try ArchiveID.descriptor(fd)
        if let verify {
            guard stored.mode&0o7777==0o600,
                  let readBack=try Self(dir,tmp,limit:limit).bytes,readBack==data,try verify(readBack) else{throw ArchiveIssue.changed}
        }
        guard stored.regular,stored.owner==getuid(),stored.links==1,stored.mode&0o077==0,stored.size==data.count,
              try ArchiveID.at(dir,tmp)==stored,(try? ArchiveID.at(dir,name))==identity,
              renameatx_np(dir,tmp,dir,name,identity==nil ? UInt32(RENAME_EXCL):0)==0,
              stored.moved(try ArchiveID.at(dir,name)) else{throw ArchiveIssue.changed}
        _=fsync(dir)
    }
}
