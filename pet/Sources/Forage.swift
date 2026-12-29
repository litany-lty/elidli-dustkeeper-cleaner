import Foundation

/// Drag-and-drop binds the file and its parent before the confirmation.
struct DroppedFile:Codable,Hashable {
    let path:String
    let device,inode,parent_device,parent_inode:UInt64
    let changed_ns,modified_ns:Int64
    var tree:String?

    init(_ url:URL)throws {
        // Never standardize through aliases before opening the pinned parent.
        path=url.path
        guard url.isFileURL,(url.host ?? "").isEmpty || url.host=="localhost",path.hasPrefix("/"),
              !path.contains("//"),!path.split(separator:"/").contains(where:{$0=="." || $0==".."}),
              !path.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else{throw ArchiveIssue.unsafe}
        let fd=try ArchiveFS.fd(url.deletingLastPathComponent().path)
        defer{close(fd)}
        let parent=try ArchiveID.descriptor(fd),file=try ArchiveID.at(fd,url.lastPathComponent)
        guard file.dir || file.regular else{throw ArchiveIssue.unsafe}
        device=UInt64(UInt32(bitPattern:file.dev))
        inode=file.ino
        parent_device=UInt64(UInt32(bitPattern:parent.dev))
        parent_inode=parent.ino
        changed_ns=file.changed
        modified_ns=file.modified
        tree=file.dir ? "":nil
    }

    // Empty marks a local directory whose subtree has not been measured.
    // Only the seven root fields leave the process for the first read.
    var root:Self {
        var h=self
        h.tree=nil
        return h
    }
    static func binds(_ sealed:[Self],to chosen:[Self])->Bool {
        !chosen.isEmpty && chosen.count==sealed.count && zip(chosen,sealed).allSatisfy { old,reply in
            guard old.root==reply.root,old.path.utf8.elementsEqual(reply.path.utf8) else{return false}
            if old.tree==nil {return reply.tree==nil}
            guard let digest=reply.tree,digest.utf8.count==64 else{return false}
            return digest.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
        }
    }
    static func capture(_ urls:[URL])->[Self]? {
        guard (1...2048).contains(urls.count),let files=try? urls.map(Self.init),
              Set(files.map{ArchiveFS.key($0.path)}).count==files.count else{return nil}
        return files
    }
}

/// Runs the bundled `dustkeeper-pet` command, one call at a time.
final class ForageCLI {
    static let shared = ForageCLI()
    private let queue = DispatchQueue(label: "dustkeeper.forage")
    private let decoder = makeDecoder()

    var binary: URL {
        if let u = Bundle.main.url(forResource: "dustkeeper-pet", withExtension: nil) { return u }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/dustkeeper-pet")
    }

    // One serialized path for scans, previews and already approved local operations.
    // Picker data stays off argv. Role checks live in runSync before launching the child.
    private func submit<T:Decodable>(_ args:[String], task:InspectionTask?=nil, channel:GuardChannel?=nil,
                                     folder:String?=nil, input:(() throws->Data?)?=nil,
                                     done:@escaping(Result<T,Error>)->Void){
        queue.async {
            let result=Result{try input?()}.flatMap {
                self.runSync(args,as:T.self,task:task,channel:channel,pickedFolder:folder,focus:$0)
            }
            channel?.close()
            // Volume counters can lag behind a successful swap.
            if args.first=="goal-share",case .success=result {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.35){done(result)}
            }else{DispatchQueue.main.async{done(result)}}
        }
    }

    func run<T:Decodable>(_ args:[String],as type:T.Type,done:@escaping(Result<T,Error>)->Void){
        submit(args,done:done)
    }

    private static let inspections:Set<String>=[
        "review-space","care-plan","overview","goal-plan","goal-share",
        "care-apply","legacy-review","goal-folder","goal-usage","goal-tasks",
        "goal-project-preview","goal-project-store","goal-workspace","goal-trim","coach-plan",
        "coach-sources","coach-review","coach-twins","coach-clear-twins","goal-volume",
        "goal-picks","goal-audit","goal-clear","goal-restore-track","goal-restore-object"
    ]
    func inspect<T:Decodable>(_ command:String,budget:String,options:[String]=[],pickedFolder:String?=nil,
                              task:InspectionTask,as type:T.Type,done:@escaping(Result<T,Error>)->Void){
        precondition(Self.inspections.contains(command))
        let progress=command=="care-apply" ? [] : ["--progress"]
        let scope=pickedFolder==nil ? [] : ["--selected"]
        submit([command,"--budget",budget]+progress+options+scope,task:task,folder:pickedFolder,done:done)
    }

    func deepReview(scope:Data?,task:InspectionTask,done:@escaping(Result<DeepReview,Error>)->Void){
        let args=["goal-deep","--progress","--budget","210s"]+(scope==nil ? []:["--focus"])
        submit(args,task:task,input:{scope},done:done)
    }

    func picture(_ data:Data,_ consent:String?,target:Int64,job:InspectionTask,done:@escaping(Result<PictureReview,Error>)->Void){
        let args=consent.map{["goal-picture-share","--progress","--budget","540s","--target-bytes",String(target),"--confirm-file-id-change",$0]}
            ?? ["goal-picture-plan","--progress","--budget","300s"]
        submit(args,task:job,input:{data},done:done)
    }

    private static func selection(_ paths:[String],limit:Int)throws->Data{
        guard (1...limit).contains(paths.count),let data=try? JSONEncoder().encode(paths),
              data.count<=512*1024 else{throw CancellationError()}
        return data
    }
    func history(_ roots:[String]?,long:Bool,task:InspectionTask,done:@escaping(Result<VersionHistory,Error>)->Void){
        let args=["goal-picks","--history","--progress","--budget",long ? "180s":"75s"]+(roots==nil ? []:["--focus"])
        submit(args,task:task,input:{
            guard let roots else{return nil}
            guard roots.count<=96,roots.allSatisfy({$0.contains("/") && PersonalFile.allowed($0+"/sample.png")}) else{throw CancellationError()}
            return try Self.selection(roots,limit:96)
        },done:done)
    }
    func checkPersonal(_ parents:Set<String>,task:InspectionTask,done:@escaping(Result<PersonalList,Error>)->Void){
        submit(["goal-picks","--focus","--budget","25s"],task:task,input:{
            guard parents.count<=2048 else{throw CancellationError()}
            return try Self.selection(parents.sorted(),limit:2048)
        },done:done)
    }
    func maintainGoal(_ channel:GuardChannel,done:@escaping(Result<GuardResult,Error>)->Void){
        submit(["goal-guard"],channel:channel,done:done)
    }

    private func runSync<T: Decodable>(_ args: [String], as type: T.Type, task: InspectionTask? = nil,
                                       channel:GuardChannel?=nil,pickedFolder:String?=nil,focus:Data?=nil) -> Result<T, Error> {
        guard (args.first=="goal-guard") == (channel != nil) else{return .failure(CancellationError())}
        let picture=args.first=="goal-picture-plan" || args.first=="goal-picture-share"
        let drop=args==["feed","--snapshot","--confirm"] || args==["feed-preview"]
        guard (focus != nil)==(picture || drop || ((args.first=="goal-picks" || args.first=="goal-deep") && args.contains("--focus"))),
              !["feed","feed-preview"].contains(args.first ?? "") || drop else{return .failure(CancellationError())}
        let input = pickedFolder == nil && focus==nil ? nil : Pipe()
        if let name=pickedFolder {
            guard args.first=="coach-review",args.contains("--selected"),(1...768).contains(name.utf8.count),
                  VolumeInventory.safe(name,area:"home") else{return .failure(CancellationError())}
        }
        let p = Process()
        if let input {p.standardInput=input}
        p.executableURL = binary
        p.environment = ProcessInfo.processInfo.environment.merging(["DUSTKEEPER_INTERFACE":"desktop"]){_,v in v}
        // flags must come before any path arguments
        p.arguments = args.isEmpty ? ["--json"] : [args[0], "--json"] + args.dropFirst()
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            if let channel{try channel.start(p)}
            else if let task { try task.start(p) } else { try p.run() }
        } catch {
            return .failure(CLIError(error: "启动不了 dustkeeper-pet：\(error.localizedDescription)"))
        }
        if let input,let payload=focus ?? pickedFolder.map({Data($0.utf8)}) {
            // One bounded write; never expose a Finder selection in argv.
            let writer=input.fileHandleForWriting
            _=fcntl(writer.fileDescriptor,F_SETNOSIGPIPE,1)
            try? writer.write(contentsOf:payload)
            try? writer.close()
        }
        let reader = DispatchGroup()
        if let task {
            DispatchQueue.global(qos:.utility).async(group:reader) {
                task.read(err.fileHandleForReading)
            }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = task == nil ? err.fileHandleForReading.readDataToEndOfFile() : Data()
        reader.wait()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            if let e = try? decoder.decode(CLIError.self, from: data) { return .failure(e) }
            let msg = String(data: errData, encoding: .utf8) ?? ""
            return .failure(CLIError(error: msg.isEmpty ? "dustkeeper-pet 退出码 \(p.terminationStatus)" : msg))
        }
        do {
            return .success(try decoder.decode(T.self, from: data))
        } catch {
            return .failure(CLIError(error: "看不懂 dustkeeper-pet 的输出：\(error)"))
        }
    }

    // MARK: commands

    func status(_ done: @escaping (Result<PetStatus, Error>) -> Void) { run(["status"], as: PetStatus.self, done: done) }
    func tick(_ done: @escaping (Result<TickResult, Error>) -> Void) { run(["tick", "--budget", "30s"], as: TickResult.self, done: done) }
    func scan(_ done: @escaping (Result<ForageMenu, Error>) -> Void) { run(["scan", "--budget", "30s"], as: ForageMenu.self, done: done) }
    func menu(_ done: @escaping (Result<ForageMenu, Error>) -> Void) { run(["menu"], as: ForageMenu.self, done: done) }
    func stomach(_ done: @escaping (Result<[StomachEntry], Error>) -> Void) { run(["stomach"], as: [StomachEntry].self, done: done) }

    static func eatArguments(ids: [String], duplicates: [String: DuplicateChoice] = [:]) throws -> [String] {
        var args = ["eat", "--ids", ids.joined(separator: ",")]
        if !duplicates.isEmpty {
            guard Set(duplicates.keys).isSubset(of: ids),
                  duplicates.values.allSatisfy({ !$0.paths.isEmpty && !$0.paths.contains($0.keep_path) }) else {
                throw CLIError(error: "请重新核对保留件和要暂存的副本")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            args += ["--duplicates", String(decoding: try encoder.encode(duplicates), as: UTF8.self)]
        }
        return args
    }

    func eat(ids: [String], duplicates: [String: DuplicateChoice] = [:],
             _ done: @escaping (Result<EatResult, Error>) -> Void) {
        do {
            run(try Self.eatArguments(ids: ids, duplicates: duplicates), as: EatResult.self, done: done)
        } catch {
            done(.failure(error))
        }
    }

    private func feedRequest<T:Decodable>(_ args:[String],items:[DroppedFile],done:@escaping(Result<T,Error>)->Void){
        submit(args,input:{
            let data=try JSONEncoder().encode(items)
            guard (1...2048).contains(items.count),data.count<=2*1024*1024 else{throw CancellationError()}
            return data
        },done:done)
    }
    func prepareFeed(_ items:[DroppedFile],_ done:@escaping(Result<[DroppedFile],Error>)->Void){
        if items.allSatisfy({$0.tree==nil}) {done(.success(items));return}
        feedRequest(["feed-preview"],items:items.map(\.root),done:done)
    }
    func feed(_ items:[DroppedFile],_ done:@escaping(Result<EatResult,Error>)->Void){
        feedRequest(["feed","--snapshot","--confirm"],items:items,done:done)
    }

    func spit(_ entry: StomachEntry, batch: Bool, rename: Bool, _ done: @escaping (Result<SpitResult, Error>) -> Void) {
        var args = ["spit", "--id", entry.id]
        if batch, let id = entry.batch_id, !id.isEmpty { args = ["spit", "--batch", id] }
        if rename { args.append("--rename") }
        run(args, as: SpitResult.self, done: done)
    }

    func protectedPaths(_ done: @escaping (Result<ProtectedResult, Error>) -> Void) {
        run(["protected"], as: ProtectedResult.self, done: done)
    }

    func digestNow(ids: [String], _ done: @escaping (Result<DigestResult, Error>) -> Void) {
        guard !ids.isEmpty, ids.allSatisfy(ReviewItem.validID) else {
            done(.failure(CLIError(error: "请重新选择需要删除的项目")))
            return
        }
        run(["digest", "--ids", ids.joined(separator: ","), "--confirm"], as: DigestResult.self, done: done)
    }
}

/// ~/.dustkeeper-pet/config.json, edited in place so unknown keys survive.
enum PetConfig {
    static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/config.json")
    }
}
