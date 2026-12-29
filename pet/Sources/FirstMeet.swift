import AppKit
import SwiftUI

// The tour has no file or model access. Even the standalone presentation uses
// the real planner, with in-memory values that cannot be used by the CLI.
enum PracticeSpace {
    static func plan(at now: Date) -> CarePlan {
        let report = LocalSpaceReview(workspaces: [], scanned_at: now, stored: [], temporary: [],
            stored_bytes: 0, priority_bytes: 0, temporary_bytes: 0, limited: false, notes: [])
        let items = [
            CareChoice(impact:"local", id:"w.art",title:"应用图形缓存",path:"/sample/graphics",kind:"web_cache",reason:"",bytes:640_000_000),
            CareChoice(impact:"network", id:"w.page",title:"旧网页缓存",path:"/sample/pages",kind:"web_cache",reason:"",bytes:430_000_000),
            CareChoice(impact:"compile", id:"c.build",title:"项目编译缓存",path:"/sample/modules",kind:"swift_modules",reason:"",bytes:1_000_000_000),
            CareChoice(impact:"offline", id:"h.offline",title:"离线下载包",path:"/sample/archives",kind:"home_cache",reason:"",bytes:3_700_000_000)
        ]
        return CarePlan(report:report,choices:items,deferred:[],free_bytes:8_000_000_000,expires_at:now.addingTimeInterval(900))
    }
}

// Local drawing, light and dark appearances. The curves share one horizon.
struct Tide: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            for i in 0..<3 {
                var path = Path()
                let y = h * (0.74 + CGFloat(i)*0.065)
                path.move(to: .init(x:0,y:y))
                path.addCurve(to:.init(x:w,y:y-h*0.15),
                              control1:.init(x:w*0.46,y:y+h*(i == 1 ? 0.33:0.19)),
                              control2:.init(x:w*0.65,y:y-h*(i == 0 ? 0.55:0.35)))
                path.addLine(to:.init(x:w,y:h))
                path.addLine(to:.init(x:0,y:h))
                path.closeSubpath()
                let ink = scheme == .dark ? Color.mint : Color.white
                context.fill(path,with:.color(ink.opacity(scheme == .dark ? 0.055:0.32)))
            }
            for (u,v,r) in [(0.62,0.39,6.0),(0.69,0.17,3.0),(0.92,0.25,10.0),(0.94,0.19,3.0),(0.91,0.64,4.0)] {
                let ring = Path(ellipseIn:CGRect(x:w*u-r,y:h*v-r,width:2*r,height:2*r))
                context.stroke(ring,with:.color(.white.opacity(0.68)),lineWidth:1.4)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct PetPortrait: View {
    private static let artwork = SpriteLibrary()
    let pose: String
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let key = Self.artwork?.states[pose] == nil ? "idle" : pose
        let images = Self.artwork?.frames(for:key) ?? []
        let fps = min(8,max(1,Self.artwork?.states[key]?.fps ?? 3))
        return TimelineView(.periodic(from:.now, by: animated && !reduceMotion && images.count>1 ? 1/fps : 3600)) { clock in
            if !images.isEmpty {
                let i = animated && !reduceMotion ? Int(clock.date.timeIntervalSinceReferenceDate*fps) % images.count : 0
                Image(decorative:images[i],scale:2).resizable().interpolation(.high).scaledToFit()
            }
        }.accessibilityHidden(true)
    }
}

struct FirstMeet: View {
    var inspect: (() -> Void)? = nil
    var openGoals: (() -> Void)? = nil
    let close: () -> Void
    @State var tasting = false
    @State private var practiceOpen=false
    @State private var recoveryDemo=false
    @State private var pose="wave"
    @State private var taps=0
    @State private var greetings=GreetingSequence()
    @State private var goal:Int64=1_000_000_000
    @Environment(\.colorScheme) private var scheme
    private var accent:Color{scheme == .dark ? .mint:Color(red:0.02,green:0.34,blue:0.45)}
    private let actions=[
        ("hand.wave","挥挥手","在我头顶左右挥动鼠标。","wave"),
        ("pin","固定位置","按住 ⇧ 松手，或拖住停一会儿。","nod"),
        ("hand.tap","摸摸头","轻点、连着摸几次，或按住一会儿。","headpat"),
        ("macwindow","坐窗台","打开重力，把我放在窗口上沿。","sit"),
        ("bubble.left","说说话","双击说话，按住 ⌥ 点我打字。","talk"),
        ("rectangle.topthird.inset.filled","躲到边上","拖到两侧探头，拖到顶部抓住。","peek")
    ]
    var body:some View{
        if recoveryDemo{RecoveryPractice{recoveryDemo=false}}
        else if tasting{TastingRoom(close:{tasting=false},back:true)}
        else{
            VStack(spacing:0){
                if practiceOpen{practice}else{
                    HStack{
                        VStack(alignment:.leading,spacing:13){
                            Text("想做什么，直接告诉我").font(.system(size:25,weight:.bold))
                            Text("“上个任务留下了什么？”").font(.title3).foregroundStyle(accent)
                            if let openGoals{Button("设定磁盘和内存目标",action:openGoals).buttonStyle(.link)}
                        }
                        Spacer()
                        Button{pose=pose=="clap" ? "wave":"clap"}label:{
                            PetPortrait(pose:pose,animated:true).frame(width:178,height:178)
                        }.buttonStyle(.plain).accessibilityLabel("和鲸鱼娘击掌")
                    }.padding(.horizontal,36).background(Tide()).background(accent.opacity(0.1))
                    LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:8){
                        ForEach(actions.indices,id:\.self){i in
                            let item=actions[i]
                            Button{demonstrate(item.3)}label:{
                                ReviewLabel(Label(item.1,systemImage:item.0).font(.headline).foregroundStyle(accent),
                                    Text(item.2).foregroundStyle(.secondary), spacing: 5).frame(maxWidth:.infinity,minHeight:62,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).help("演示"+item.1)
                        }
                    }.padding(.horizontal,32).padding(.top,15)
                }
                Spacer(minLength:0)
                Divider()
                HStack(spacing:18){
                    Button(practiceOpen ? "回到指南":"空间演示"){practiceOpen.toggle()}.buttonStyle(.link)
                    Button("练习恢复"){recoveryDemo=true}.buttonStyle(.link)
                    Button("食物图鉴"){tasting=true}.buttonStyle(.link)
                    Spacer()
                    if let inspect{Button("只检查这台 Mac",action:inspect)}
                    Button("完成",action:close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }.controlSize(.large).padding(.horizontal,30).frame(height:65)
            }.frame(width:632,height:502).background(Color(nsColor:.windowBackgroundColor)).tint(accent)
        }
    }
    private func demonstrate(_ name:String){
        switch name{
        case "wave":pose=greetings.respond(at:ProcessInfo.processInfo.systemUptime).rawValue
        case "headpat":
            pose=["headpat","shy","love","tickle"][taps%4]
            taps+=1
        case "peek":pose=pose=="peek" ? "hang":"peek"
        default:pose=name
        }
    }

    private var practice: some View {
        let p = PracticeSpace.plan(at:Date())
        let picks = p.options(target:p.free_bytes+goal)
        let bytes = picks.reduce(Int64(0)) { $0 + $1.bytes }
        return VStack(alignment:.leading,spacing:16) {
            HStack {
                ReviewLabel(Text("试着腾出一点空间").font(.system(size:23,weight:.bold)),
                    Text("模拟数据 · 不读取或更改电脑里的文件").foregroundStyle(.secondary), spacing: 5)
                Spacer()
                PetPortrait(pose:"search").frame(width:64,height:64)
            }
            Picker("想腾出",selection:$goal) {
                ForEach([Int64(500_000_000),1_000_000_000,2_000_000_000,5_000_000_000],id:\.self) { n in
                    Text(Fmt.bytes(n)).tag(n)
                }
            }.pickerStyle(.segmented).controlSize(.large)
            VStack(spacing:8) {
                HStack {
                    Text("建议核对 \(picks.count) 项").font(.headline)
                    Text(Fmt.bytes(bytes)).monospacedDigit().font(.headline)
                    Spacer()
                    Text(bytes < goal ? "还差 "+Fmt.bytes(goal-bytes) : "按占用估算已够").foregroundStyle(accent)
                }
                ProgressView(value:Double(min(goal,bytes)),total:Double(goal))
            }.padding(.vertical,4)
            ForEach(p.choices) { item in
                let use = picks.contains { $0.id == item.id }
                HStack(spacing:14) {
                    Image(systemName:use ? "checkmark.circle.fill" : (item.cost > 2 ? "lock" : "circle"))
                        .accessibilityLabel(use ? "建议核对" : (item.cost > 2 ? "保留" : "暂不需要"))
                        .font(.title3)
                        .foregroundStyle(use ? accent:Color.secondary).frame(width:22)
                    DishArt(dish:item.dish,size:32)
                    VStack(alignment:.leading,spacing:3) {
                        DishTitle(dish:item.dish,title:item.title)
                        Text(item.effect).foregroundStyle(.secondary).font(.callout)
                    }
                    Spacer()
                    Text(Fmt.bytes(item.bytes)).monospacedDigit()
                }
            }
            Text("优先选择容易重建的缓存。目标太大时，也会留下可能要离线重装的文件。")
                .reviewNote()
        }.padding(.horizontal,32).padding(.top,16)
    }


}

/// Launching --demo bypasses AppDelegate, timers, account settings and CLI.
final class PresentationDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = FirstMeet(close:{ NSApp.terminate(nil) },tasting:true)
        let panel = NSWindow(contentViewController:NSHostingController(rootView:root))
        panel.title = "鲸鱼娘 · 本地演示"
        panel.styleMask.remove(.resizable)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        window = panel
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool {true}
}

// A self-contained rehearsal. No model, CLI, disk inventory or approvals.
struct RecoveryPractice:View {
    let close:()->Void
    @State var step=0
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let ink:Color = scheme == .dark ? .mint : Color(red:0.02,green:0.37,blue:0.4)
        return VStack(spacing:0) {
            HStack {
                ReviewLabel(Text("练习把文件找回来").font(.system(size:23,weight:.bold)),
                    Text("只用示例，不碰你的文件。").foregroundStyle(.secondary), spacing: 7)
                Spacer()
                PetPortrait(pose:step==2 ? "clap":"wave",animated:true).frame(width:100,height:100)
            }.padding(.horizontal,32).background(ink.opacity(0.07))
            Spacer()
            HStack(spacing:28) {
                example("桌面","folder",step != 1,ink)
                Image(systemName:step==1 ? "arrow.left":"arrow.right").font(.title2).foregroundStyle(ink)
                example("胃里与恢复","takeoutbag.and.cup.and.straw",step==1,ink)
            }
            Text(["扫描只列清单，文件还在桌面。","文件离开了桌面，仍占空间。手动暂存不会自动删除。","已经回到桌面。永久删除的文件就不能这样找回了。"][step])
                .font(.headline).padding(.top,25)
            Text("不放心时，说「暂停自动清理」或先保护文件夹。").foregroundStyle(.secondary).padding(.top,9)
            Spacer()
            Divider()
            HStack {
                Button("返回",action:close).buttonStyle(.link)
                Spacer()
                Button(["试试移入暂存","恢复原位","再练一次"][step]) {step=(step+1)%3}
                    .buttonStyle(.borderedProminent)
            }.controlSize(.large).frame(height:68).padding(.horizontal,30)
        }.frame(width:632,height:502).background(Color(nsColor:.windowBackgroundColor)).tint(ink)
    }
    func example(_ title:String,_ symbol:String,_ full:Bool,_ ink:Color)->some View {
        VStack(spacing:8) {
            Label(title,systemImage:symbol).font(.headline).foregroundStyle(ink)
            if full { FoodPlate(dish:.cookie,size:65); Text("演示文件.zip  ·  12 MB") }
            else { Text("空").foregroundStyle(.secondary).frame(height:89) }
        }.frame(width:202,height:155).background(ink.opacity(0.06),in:RoundedRectangle(cornerRadius:19))
    }
}
