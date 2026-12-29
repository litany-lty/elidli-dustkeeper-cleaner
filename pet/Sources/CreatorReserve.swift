import SwiftUI

// A reserve is a warning threshold, not an automation grant. It never
// changes the pressure level used by the emergency deletion policy.
struct CreationRunway {
    let floor: Int64
    let minutes: Int?
    let remaining: Int64

    var warning: String {
        if remaining < floor {
            return "还剩 \(Fmt.bytes(remaining))，离预留 \(Fmt.bytes(floor)) 还差 \(Fmt.bytes(floor-remaining))。"
        }
        if let minutes {
            return "照最近的写入速度，约 \(minutes) 分钟后可用空间会降到 \(Fmt.bytes(floor))。"
        }
        return "已满足预留目标，当前可用 \(Fmt.bytes(remaining))。"
    }
}

extension AppModel {
    static var reserveChoices:[Int] { [0,5,10,20,30,50,100] }
    static var savedReserve:Int {
        let amount=UserDefaults.standard.integer(forKey:"creatorReserveGB")
        return reserveChoices.contains(amount) ? amount : 0
    }
    var reserveBytes: Int64 { Int64(reserveGB)*1_000_000_000 }
    func setReserve(_ value:Int) {
        guard Self.reserveChoices.contains(value) else {return}
        reserveGB=value
        UserDefaults.standard.set(value,forKey:"creatorReserveGB")
        diskPulse.resetReserveNotice()
        onChange?()
    }
}

extension CarePlan {
    func availableNow(_ current:DiskReading?) -> Int64 {
        guard let current,current.date >= report.scanned_at else {return free_bytes}
        return current.free
    }
}

struct CreatorReserveLine:View {
    @ObservedObject var model:AppModel
    let plan:CarePlan
    var body:some View {
        let target=model.reserveBytes
        let available=plan.availableNow(model.diskPulse.current)
        let gap=max(0,target-available)
        let ahead=model.diskPulse.current.map{$0.date >= plan.report.scanned_at} == true ? model.diskPulse.runway(floor:target) : nil
        HStack(spacing:12) {
            Image(systemName:"externaldrive.badge.timemachine").font(.system(size:19))
                .foregroundStyle(gap>0 ? Color.orange:Color.secondary)
            VStack(alignment:.leading,spacing:2) {
                Text("为下次生成预留空间").fontWeight(.medium)
                Text(subtitle(gap:gap,ahead:ahead)).reviewExplanation()
            }
            Spacer(minLength:4)
            if gap>0 {
                Button("看缺口") {
                    model.care.previewOnly()
                    model.care.request.question=nil
                    if abs(available-plan.free_bytes)>64*1024*1024 {
                        model.startCare(CareRequest(goal:.floor(target),readOnly:true),refresh:true)
                    } else { model.care.select(.floor(target)) }
                }.buttonStyle(.link)
            }
            Menu(model.reserveGB==0 ? "设置提醒":"低于 \(model.reserveGB) GB") {
                ForEach(AppModel.reserveChoices,id:\.self) { n in
                    Button(n==0 ? "关闭预留提醒":"预留 \(n) GB") {model.setReserve(n)}
                }
            }.fixedSize().help("只提醒，不会分配空间或授权删除")
        }.disabled(!model.canAct)
    }

    func subtitle(gap:Int64,ahead:CreationRunway?)->String {
        if gap>0 {return "还差 \(Fmt.bytes(gap))。只提醒，未经确认不按此目标清理。"}
        if model.reserveGB==0 {return "选一个余量，写入过快或低于预留值时提醒你。"}
        if let ahead,ahead.minutes != nil {return ahead.warning}
        return "现有可用空间达到预留值。只提醒，不会锁定空间。"
    }
}

// The last foreground cleanup is a local reference point only. No filenames,
// paths, reply text or item ids are retained. A later change is for the whole
// volume. It cannot tell us which application caused it.
struct SpaceCheckpoint: Codable {
    let at:Date
    let processed:Int64
    let before:Int64
    let after:Int64
    static let key="lastMeasuredCacheCleanup"
    static let lifetime:TimeInterval=7*86400

    func valid(at now:Date) -> Bool {
        now >= at && now.timeIntervalSince(at) < Self.lifetime &&
        processed>0 && before>=0 && after>=0
    }
    func change(_ reading:DiskReading?,at now:Date) -> String? {
        guard valid(at:now),let sample=reading,sample.date.timeIntervalSince(at)>=60,
              sample.date<=now,now.timeIntervalSince(sample.date)<120,
              sample.free>=0,sample.total>=sample.free,sample.total>=max(before,after) else {return nil}
        let delta=sample.free-after
        if delta == 0 {return "此后可用空间未变"}
        return "此后全盘可用空间"+(delta>0 ? "又增加 " : "减少 ")+Fmt.bytes(abs(delta))
    }
    static func load() -> Self? {
        guard let data=UserDefaults.standard.data(forKey:key) else {return nil}
        guard let mark=try? JSONDecoder().decode(Self.self,from:data),mark.valid(at:Date()) else {
            UserDefaults.standard.removeObject(forKey:key)
            return nil
        }
        return mark
    }
}

extension AppModel {
    func rememberSpace(_ result:CareResult,start:DiskReading?=nil) {
        guard let after=result.after_bytes,result.deleted_bytes>0 else {return}
        resources.trace(.user,amount:result.deleted_bytes,before:result.before_bytes,after:after,start:start)
        let point=SpaceCheckpoint(at:Date(),processed:result.deleted_bytes,before:result.before_bytes,after:after)
        guard point.valid(at:Date()),let data=try? JSONEncoder().encode(point) else {return}
        spaceCheckpoint=point
        UserDefaults.standard.set(data,forKey:SpaceCheckpoint.key)
    }
}

struct SpaceCheckpointView:View {
    let point:SpaceCheckpoint
    let latest:DiskReading?
    var body:some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text("上次手动处理 "+Fmt.bytes(point.processed)+Fmt.diskChange(point.after-point.before))
                    .fontWeight(.medium).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Text(Fmt.when(point.at)).foregroundStyle(.secondary)
            }
            if let change=point.change(latest,at:Date()) {
                Text(change+"，也包含其他应用的读写影响。").foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.font(.callout).monospacedDigit()
    }
}
