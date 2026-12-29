import Foundation
import Darwin
import CoreServices

struct GrowthJournal{
    let home:String
    private let name="growth-v1.json"
    private let maximum=2*1024*1024
    var root:String{home+"/.dustkeeper-pet"}
    private func directory()throws->Int32{
        let dir=try ArchiveFS.fd(home)
        defer{close(dir)}
        guard try ArchiveID.descriptor(dir).owner==getuid() else{throw ArchiveIssue.unsafe}
        guard mkdirat(dir,".dustkeeper-pet",0o700)==0 || errno==EEXIST else{throw ArchiveIssue.unsafe}
        let fd=openat(dir,".dustkeeper-pet",ArchiveFS.folder)
        guard fd>=0,let d=try? ArchiveID.descriptor(fd),d.owner==getuid(),d.mode&0o022==0 else{
            if fd>=0{close(fd)}
            throw ArchiveIssue.unsafe
        }
        return fd
    }
    func read()throws->GrowthHistory{
        let d=try directory();defer{close(d)}
        guard let bytes=try AgentDocumentStore(d,name,limit:maximum).bytes else{return GrowthHistory()}
        let h=try JSONDecoder().decode(GrowthHistory.self,from:bytes)
        guard h.valid else{throw ArchiveIssue.unsafe}
        return h
    }
    func save(_ current:inout GrowthHistory)throws{
        guard current.valid else{throw ArchiveIssue.unsafe}
        let encoder=JSONEncoder()
        var bytes=try encoder.encode(current)
        while bytes.count>maximum && current.periods.count>1{
            current.periods.removeFirst(max(1,current.periods.count/6))
            bytes=try encoder.encode(current)
        }
        guard bytes.count<=maximum else{throw ArchiveIssue.unsafe}
        let d=try directory();defer{close(d)}
        try AgentDocumentStore(d,name,limit:maximum,read:false).save(bytes,in:d)
    }
}

final class GrowthMonitor{
    typealias Change=(GrowthHistory,String)->Void
    private let queue=DispatchQueue(label:"pet.disk.growth",qos:.utility)
    private let feedLocations:GrowthLocations
    private let journal:GrowthJournal
    private let publish:Change
    private var data=GrowthHistory()
    private let counter=GrowthCounter()
    private var feed:GrowthEvents?
    private var timer:DispatchSourceTimer?
    private var pending=[String:UInt32]()
    private var reading=false
    private var active=false
    private var generation=0
    private var device:Int32=0
    private var io=GrowthIO()
    private var lastHeld=0.0
    private var lastStore=0.0
    private var lastFlush=0.0
    private var handles=GrowthHandles()
    private var lost=false
    private var scheduled=false
    private var overflow=0
    private let tick:Double
    private let interval:Double
    init(locations:GrowthLocations=GrowthLocations(),storeHome:String=NSHomeDirectory(),
         interval:Double=20,writeEvery:Double=60,publish:@escaping Change){
        self.feedLocations=locations;self.journal=GrowthJournal(home:storeHome)
        self.tick=max(1,interval);self.interval=max(1,writeEvery);self.publish=publish
    }
    func start(){
        queue.async{[self] in
            guard !active else{return}
            do{
                data=try journal.read()
                let prior=data.periods.count,now=Date().timeIntervalSince1970
                data.periods.removeAll{$0.level.at<now-86400 || $0.level.at>now}
                if prior != data.periods.count && !persist(){return}
                if data.paused{publish(data,"");return}
                begin()
            }catch{data.paused=true;publish(data,"本机记录无法安全读取，已暂停。请检查文件权限或清除损坏的记录。")}
        }
    }
    func pause(_ value:Bool){
        queue.async{[self] in
            if active{halt()}
            data.paused=value
            guard persist() else{return}
            if !data.paused{begin()}else{publish(data,"")}
        }
    }
    func clear(){
        queue.async{[self] in
            halt()
            data.periods=[]
            guard persist() else{return}
            if !data.paused{begin()}else{publish(data,"")}
        }
    }
    func goal(_ pct:Int){
        queue.async{[self] in
            guard (1...95).contains(pct) else{return}
            data.targetPercent=pct;if persist(){publish(data,"")}
        }
    }
    func sample(){queue.async{[self] in if active{measure()}}}
    func sleep(){queue.async{[self] in if active{measure();halt();persist()}}}
    func wake(){queue.async{[self] in if !active && !data.paused{begin()}}}
    func shutdown(){queue.sync{if active{halt();persist()}}}
    private func halt(){
        active=false;generation+=1
        timer?.cancel();timer=nil;feed?.stop();feed=nil;pending=[:]
        scheduled=false;lastFlush=0;lastHeld=0;overflow=0;lost=false
        counter.reset();handles=GrowthHandles();io=GrowthIO()
    }
    @discardableResult private func persist()->Bool{
        do{try journal.save(&data);lastStore=Date().timeIntervalSince1970;return true}
        catch{halt();data.paused=true;publish(data,"记录未能保存，已停止观察。检查可用空间与记录文件权限。");return false}
    }
    private func begin(){
        guard !active,let dir=try? ArchiveID.read(feedLocations.home),dir.dir else{data.paused=true;publish(data,"无法读取当前磁盘。");return}
        device=dir.dev;active=true;generation+=1
        let current=generation
        let f=GrowthEvents{[weak self] path,flags,_ in
            guard let self,self.active,self.generation==current else{return}
            self.note(path,flags)
        }
        if f.start(roots:feedLocations.roots,queue:queue){feed=f}
        measure()
        guard active else{return}
        let t=DispatchSource.makeTimerSource(queue:queue)
        t.schedule(deadline:.now()+tick,repeating:tick,leeway:.milliseconds(750))
        t.setEventHandler{[weak self] in self?.measure()}
        timer=t;t.resume()
    }
    private func note(_ path:String,_ flags:UInt32){
        let loss=UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount)
        if flags&loss != 0{lost=true}
        guard flags&UInt32(kFSEventStreamEventFlagItemIsFile) != 0,path.utf8.count<2048 else{return}
        if pending.count>=4096 && pending[path]==nil{overflow=min(99000,overflow+1);return}
        pending[path,default:0] |= flags
        if !scheduled{
            scheduled=true
            let epoch=generation
            queue.asyncAfter(deadline:.now()+min(4,tick/2)){[weak self] in
                guard let self,self.active,self.generation==epoch else{return}
                self.scheduled=false;self.flush(at:Date().timeIntervalSince1970)
            }
        }
    }
    private func flush(at now:Double){
        if lost{counter.noteLoss();pending=[:];lost=false}
        if overflow>0{counter.miss(overflow);overflow=0}
        if pending.isEmpty && now-lastFlush<tick*0.8{return}
        let started=ProcessInfo.processInfo.systemUptime
        let deadline=started+min(0.14,max(0.04,tick*0.02))
        var batch=pending;pending=[:]
        for path in counter.stillOpen{if batch[path]==nil{batch[path]=0}}
        var changes=[(String,UInt32,GrowthFile?)](),need=false
        var seen=0
        for (path,flags) in batch{
            if seen%32==0 && ProcessInfo.processInfo.systemUptime>deadline{counter.miss(batch.count-seen);break}
            seen+=1
            guard let zone=feedLocations.zone(path) else{continue}
            let file=GrowthFile.sample(path,zone,device:device)
            if file==nil && flags&UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)==0{counter.miss();continue}
            if (file?.amount ?? 0)>=524288 || (file==nil && flags != 0){need=true}
            changes.append((path,flags,file))
        }
        if (need && now-lastHeld>=min(3.5,tick)) || now-lastHeld>=max(60,tick){
            handles=GrowthHandles.current(device:device);lastHeld=now
        }
        if now-lastHeld>3.5{
            var recent=GrowthHandles();recent.incomplete=true
            if now-lastHeld<=tick{recent.unlinked=handles.unlinked;recent.heldUnlinked=handles.heldUnlinked}
            counter.setHandles(recent)
        }else{counter.setHandles(handles)}
        for (path,flags,file) in changes{
            let created=flags&UInt32(kFSEventStreamEventFlagItemCreated) != 0
            let removed=flags&UInt32(kFSEventStreamEventFlagItemRemoved) != 0
            let renamed=flags&UInt32(kFSEventStreamEventFlagItemRenamed) != 0
            if removed && created && file==nil{counter.miss();continue}
            counter.accept(path,file,removed:removed,renamed:renamed,created:created,at:now)
        }
        lastFlush=now
    }
    private func measure(){
        guard active,!reading else{return}
        reading=true;defer{reading=false}
        let now=Date().timeIntervalSince1970
        if let p=counter.last,now-p.at<0.4 && now>=p.at{return}
        flush(at:now)
        guard let level=GrowthLevel.read(home:feedLocations.home)else{lost=true;publish(data,"系统没有返回磁盘余量，这段时间不作推算。");return}
        var p=counter.finish(level,feed:feed != nil,descriptorSample:now-lastHeld<=max(tick,10))
        let next=GrowthIO.current()
        if !p.gap{p.writes=next.since(io)}
        io=next
        data.append(p)
        if now-lastStore>=interval || p.gap || abs(p.used ?? 0)>=128<<20{persist()}
        if active{publish(data,feed==nil ? "没有收到文件事件，仅记录磁盘和交换空间。":"")}
    }
}

// A manual, read-only lookback. The event log is an index of changed paths,
// never a record of the previous byte counts. Discard paths after this pass.
struct GrowthLookback {
    struct Finding:Identifiable{
        let zone:GrowthZone
        var bytes:Int64=0
        var files=0
        var id:GrowthZone{zone}
    }
    var entries=[GrowthZone:Finding]()
    var modified=0,unresolved=0
    var incomplete=false
    var rows:[Finding]{entries.values.sorted{a,b in
        if a.bytes==b.bytes{return a.zone.name<b.zone.name}
        return a.bytes>b.bytes
    }}
    var total:Int64{entries.values.reduce(0){$0+$1.bytes}}
    mutating func account(_ file:GrowthFile,from:Double,to:Double){
        let born=Double(file.key.born)/1e9,change=Double(file.changed)/1e9
        guard born>=from && born<=to && change<=to else{
            if born<from || (born<=to && change>to){modified+=1}
            return
        }
        guard file.amount>0,file.amount<=1<<44 else{unresolved+=1;return}
        let z=file.zone
        entries[z,default:Finding(zone:z)].files+=1
        entries[z]?.bytes+=file.amount
    }
    static func scan(from:Date,to:Date,stop:ArchiveStop,locations:GrowthLocations=GrowthLocations())throws->Self{
        let a=from.timeIntervalSince1970,b=to.timeIntervalSince1970
        guard a.isFinite,b.isFinite,b>a,b-a<=86400,a>=Date().timeIntervalSince1970-172800,b<=Date().timeIntervalSince1970+1,
              let home=try? ArchiveID.read(locations.home),home.dir else{throw ArchiveIssue.changed}
        let start=FSEventsGetLastEventIdForDeviceBeforeTime(home.dev,a)
        let last=FSEventsGetLastEventIdForDeviceBeforeTime(home.dev,b)
        guard start>0,last>=start,start<UInt64.max else{throw ArchiveIssue("系统没有这段记录。")}
        let q=DispatchQueue(label:"pet.disk.lookback",qos:.utility)
        var result=Self(),seen=Set<String>(),ids=Set<GrowthKey>(),events=0,opened=0
        let deadline=ProcessInfo.processInfo.systemUptime+45
        for root in locations.roots where FileManager.default.fileExists(atPath:root){
        try stop.check()
        if ProcessInfo.processInfo.systemUptime>deadline || events>650000 || seen.count>180000{result.incomplete=true;break}
        let done=DispatchSemaphore(value:0)
        var ended=false
        let checkpoint=events,begin=ProcessInfo.processInfo.systemUptime
        let stream=GrowthEvents{raw,flags,event in
            if ended{return}
            func finish(){ended=true;done.signal()}
            if flags&7 != 0{result.incomplete=true}
            if flags&UInt32(kFSEventStreamEventFlagHistoryDone) != 0 || event>last{finish();return}
            events+=1
            if events>650000 || seen.count>180000 || events%128==0 && (ProcessInfo.processInfo.systemUptime>deadline || (try? stop.check())==nil){
                result.incomplete=true;finish();return
            }
            guard flags&UInt32(kFSEventStreamEventFlagItemIsFile) != 0 else{return}
            var path=raw.hasPrefix("/") ? raw:"/"+raw
            let prefix="/System/Volumes/Data/"
            if path.hasPrefix(prefix){path="/"+path.dropFirst(prefix.count)}
            guard path.utf8.count<2048,!seen.contains(path),let z=locations.zone(path) else{return}
            seen.insert(path)
            guard let file=GrowthFile.sample(path,z,device:home.dev) else{result.unresolved+=1;return}
            if ids.insert(file.key).inserted{result.account(file,from:a,to:b)}
        }
        guard stream.start(roots:[root],queue:q,device:home.dev,since:start) else{result.incomplete=true;continue}
        opened+=1
        while done.wait(timeout:.now()+0.2) == .timedOut{
            if (try? stop.check())==nil || ProcessInfo.processInfo.systemUptime>deadline{break}
            if ProcessInfo.processInfo.systemUptime-begin>4 && q.sync(execute:{events==checkpoint}){break}
        }
        q.sync{
            if !ended{result.incomplete=true;ended=true}
            stream.stop()
        }
        }
        if opened==0{throw ArchiveIssue("读不到这一段系统记录。")}
        try stop.check()
        return result
    }
}

