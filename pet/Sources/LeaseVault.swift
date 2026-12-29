import Foundation
import Darwin

// Private bounded journal. Atomic writes, a single transaction across the
// desktop and provider, no arbitrary paths supplied through the wire format.
struct LeaseVault {
    struct Book:Codable,Equatable {
        var version=1
        var entries=[LeaseEntry]()
        func check()throws{
            guard version==1,entries.count<=256,Set(entries.map(\.id)).count==entries.count,
                  Set(entries.map(\.instance)).count==entries.count,
                  entries.allSatisfy({LeaseEntry.label($0.name) && LeaseEntry.label($0.task) &&
                    $0.instance.utf8.count==64 && $0.keyDigest.utf8.count==64 &&
                    (0...Int.max/2).contains($0.epoch) && ($0.facts?.valid ?? true) &&
                    (!$0.automatic || ($0.temporary && !$0.adopted && !$0.held))}) else{throw LeaseFailure.invalid}
        }
    }
    let home:String
    init(home:String=NSHomeDirectory()){self.home=home}
    static let fileName="leases.json"
    var exists:Bool {FileManager.default.fileExists(atPath:home+"/.dustkeeper-pet/closeout-v1/"+Self.fileName)}
    static let maxSize=768*1024
    private func valid(_ fd:Int32,directory:Bool)->Bool{
        var s=stat()
        guard fd>=0,fstat(fd,&s)==0,s.st_uid==getuid(),s.st_mode & 0o077 == 0 else{return false}
        if directory{return s.st_mode & S_IFMT == S_IFDIR}
        return s.st_mode & S_IFMT == S_IFREG && s.st_nlink==1 && s.st_size>=0 && s.st_size<=Self.maxSize
    }
    func update<T>(_ change:(inout Book)throws->T)throws->T {
        let root=open(home,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard root>=0 else{throw LeaseFailure.inaccessible}
        defer{Darwin.close(root)}
        func enter(_ fd:Int32,_ name:String)throws->Int32 {
            guard mkdirat(fd,name,mode_t(0o700))==0 || errno==EEXIST else{throw LeaseFailure.inaccessible}
            let sub=openat(fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
            guard valid(sub,directory:true) else{if sub>=0{Darwin.close(sub)};throw LeaseFailure.inaccessible}
            return sub
        }
        let app=try enter(root,".dustkeeper-pet")
        defer{Darwin.close(app)}
        let dir=try enter(app,"closeout-v1")
        defer{Darwin.close(dir)}
        let lock=openat(dir,"lock",O_RDWR|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK|O_CREAT,mode_t(0o600))
        guard lock>=0 else{throw LeaseFailure.inaccessible}
        defer{Darwin.close(lock)}
        guard valid(lock,directory:false),flock(lock,LOCK_EX|LOCK_NB)==0 else{throw LeaseFailure.inaccessible}
        let record=try AgentDocumentStore(dir,Self.fileName,limit:Self.maxSize)
        let original=try record.bytes.map{try JSONDecoder().decode(Book.self,from:$0)} ?? Book()
        try original.check()
        var current=original
        let result=try change(&current)
        if current != original {
            try current.check()
            let bytes=try JSONEncoder().encode(current)
            guard bytes.count<=Self.maxSize else{throw LeaseFailure.full}
            try record.save(bytes,in:dir)
        }
        return result
    }

    func desktop(_ id:UUID,epoch:Int,action:LeaseEntry.Action,now:LeaseClock = .now)throws->[LeaseEntry]{
        try update { book in
            guard let i=book.entries.firstIndex(where:{$0.id==id}),book.entries[i].epoch==epoch else{throw LeaseFailure.stale}
            try book.entries[i].transition(action,now:now)
            if action == .forget {book.entries.remove(at:i)}
            return book.entries
        }
    }
    func refresh(allow:Bool,stop:Bool=false,now:LeaseClock = .now)throws->[LeaseEntry]{
        try update {book in
            for i in book.entries.indices{
                if stop && (book.entries[i].automatic || book.entries[i].phase == .requested){book.entries[i].cancelGrant()}
                else {book.entries[i].housekeeping(now:now,allow:allow)}
            }
            return book.entries
        }
    }
}

enum LeaseWire {
    // Exactly one bounded JSON object on stdin per invocation. No CLI option
    // to consent, target an existing PID, run a command or mutate a file.
    private struct Input:Decodable {
        var op:String
        var id:UUID?
        var key:String?
        var instance:String
        var kind:LeaseKind?
        var name,task:String?
        var temporary,adopted:Bool?
        var facts:LeaseFacts?
        var receipt:UUID?
        var proof:LeaseProof?
        var descriptor:Int32?
    }
    static func respond(_ bytes:Data,vault:LeaseVault,now:LeaseClock = .now)throws->[String:String]{
        guard bytes.count<=8192,let raw=try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else{throw LeaseFailure.invalid}
        let q=try JSONDecoder().decode(Input.self,from:bytes)
        let allowed:[String:Set<String>]=[
            "offer":["op","instance","kind","name","task","temporary","adopted"],
            "report":["op","instance","id","key","facts"],
            "verify":["op","instance","id","key","receipt","proof"]
        ]
        var expected=allowed[q.op]
        if q.op=="offer",q.descriptor != nil {expected?.insert("descriptor")}
        guard expected==Set(raw.keys),!q.instance.isEmpty,q.instance.utf8.count<=192 else{throw LeaseFailure.invalid}
        if q.op=="offer" {
            guard let task=q.task,let name=q.name,let kind=q.kind,let adopted=q.adopted,let temp=q.temporary else{throw LeaseFailure.invalid}
            let key=UUID().uuidString+UUID().uuidString
            var e=try LeaseEntry.new(name:name,task:task,kind:kind,adopted:adopted,temporary:temp,scope:q.instance,key:key,now:now)
            if let fd=q.descriptor {
                guard kind == .storage else{throw LeaseFailure.invalid}
                e.witness=try LeaseWitness.bind(fd:fd)
            }
            return try vault.update {book in
                guard book.entries.count<256 else{throw LeaseFailure.full}
                guard !book.entries.contains(where:{$0.instance==e.instance}) else{throw LeaseFailure.stale}
                book.entries.append(e)
                return ["id":e.id.uuidString,"key":key,"state":"watching"]
            }
        }
        guard let id=q.id,let key=q.key,key.count==72 else{throw LeaseFailure.invalid}
        return try vault.update {book in
            guard let i=book.entries.firstIndex(where:{$0.id==id}),
                  book.entries[i].keyDigest==LeaseEntry.digest(key),
                  book.entries[i].instance==LeaseEntry.digest(q.instance) else{throw LeaseFailure.stale}
            if q.op=="report",let facts=q.facts {
                guard let snap=raw["facts"] as? [String:Any],
                      Set(snap.keys)==Set(["finished","users","busy","queued","writing","restarting","protected","exclusive","canReturn","canVerify","revision"]) else{throw LeaseFailure.invalid}
                do {
                    if let token=try book.entries[i].observe(facts,now:now) {
                        return ["state":"return","receipt":token.uuidString,"revision":String(facts.revision)]
                    }
                }catch LeaseFailure.stale{
                    // Persist cancellation even on a stale report.
                    return ["state":"recheck"]
                }
            } else if q.op=="verify",let proof=q.proof,let receipt=q.receipt {
                guard let snap=raw["proof"] as? [String:Any],
                      Set(snap.keys)==Set(["released","peersSafe","billingClear","restarted"]) else{throw LeaseFailure.invalid}
                try book.entries[i].verify(proof,receipt:receipt,now:now)
            }else{throw LeaseFailure.invalid}
            return ["state":book.entries[i].phase.rawValue]
        }
    }
    static func run()->Int32 {
        do{
            var data=Data()
            while data.count<=8192,let part=try FileHandle.standardInput.read(upToCount:8193-data.count),!part.isEmpty {
                data.append(part)
            }
            let answer=try respond(data,vault:LeaseVault())
            let body=try JSONSerialization.data(withJSONObject:answer,options:[.sortedKeys])
            try FileHandle.standardOutput.write(contentsOf:body+Data([10]))
            return 0
        }catch{
            FileHandle.standardError.write(Data(((error as? LeaseFailure)?.text ?? "无法核实收尾数据，已保留。").appending("\n").utf8))
            return 1
        }
    }
}

