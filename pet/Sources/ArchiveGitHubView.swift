import SwiftUI
import AppKit

struct ArchiveHubView:View{
    @ObservedObject var desk:ArchiveDesk
    private var agent:ResourceAgent{desk.bridge.agent}
    let use:(HubDestination)->Void
    let dismiss:()->Void
    @State private var owner:HubOwner?
    @State private var name=""
    @State private var access=HubAccess.restricted
    @State private var rights=false
    private var busy:Bool{desk.busy}
    @State private var proposed:HubTarget?
    @State private var ticket:AgentWork?
    @State private var verified:HubDestination?
    @State private var openWeb=false
    private var target:HubTarget?{owner.map{HubTarget(owner:$0,name:name,access:access)}}
    private var ready:Bool{target?.valid==true && (access == .restricted || rights)}
    private func clear(){
        if let ticket{agent.discard(ticket)}
        ticket=nil
        proposed=nil
        verified=nil
        rights=false
        desk.message=""
    }
    private func perform<T>(_ ticket:AgentWork?,_ operation:@escaping()throws->T,done:@escaping(T)->Void){
        guard let plan=desk.plan,!busy else{return}
        desk.run("核对 GitHub 仓库…",ticket:ticket,operation:{_,allowed,_ in
            guard allowed(plan.root) else{throw ArchiveIssue.protected}
            return try operation()
        }){result in
            done(result)
            return (false,.verified)
        }
    }
    private func connect(){
        clear();owner=nil
        perform(nil,{try HubClient().account()}){owner=$0}
    }
    private func check(){
        guard let t=target,ready else{return}
        perform(nil,{try HubClient().lookup(t)}){(value:HubDestination?) in
            guard target==t else{return}
            verified=value
            if value==nil{
                guard let proposal=agent.preview(AgentSubject(.archive,.share,UUID())) else{desk.message=HubCLI.changed.note;return}
                ticket=proposal
                proposed=t
            }
        }
    }
    private func create(_ t:HubTarget){
        guard let ticket,!busy,t==proposed,target==t,ready else{return}
        let approved=rights
        let started=agent.commit(ticket,for:ticket.target,valid:{target==t && t==proposed && ready}){work in
            proposed=nil
            self.ticket=nil
            perform(work,{try HubClient().create(t,confirmed:true,rights:approved)}){value in
                if t==target{verified=value;desk.message="已新建空仓库，还没有上传文件。"}
            }
        }
        if !started{clear();desk.message=HubCLI.changed.note}
    }
    private func visit(_ url:String){if let u=URL(string:url){NSWorkspace.shared.open(u)}}
    var body:some View{
        AgentPanel("选择 GitHub 仓库",width:min(534,(NSScreen.main?.visibleFrame.width ?? 720)-64),
                   height:min(525,(NSScreen.main?.visibleFrame.height ?? 740)-120),exit:"取消",close:busy ? nil:dismiss,
                   tools:{if busy{ProgressView().controlSize(.small)}}){
            Divider()
            AgentPreview(spacing:15,side:2){
                ReviewRow(Label(owner.map{"已登录 · "+$0.login} ?? (busy ? "正在连接 GitHub…":"尚未连接 GitHub"),systemImage:"person.crop.circle").font(.headline),
                    Button("核对账户",action:connect).buttonStyle(.link))
                if owner==nil && !busy{
                    if HubCLI.tool==nil{
                        Text("在鲸鱼娘里建库需先安装 GitHub CLI。也可以直接在网页建库。")
                        Button("获取 GitHub CLI"){visit("https://cli.github.com/")}
                    }else{
                        Text("首次连接时，在“终端”完成 GitHub 官方网页登录，回来点「核对账户」。无需向鲸鱼娘提供密码或令牌。")
                        if let file=Bundle.main.url(forResource:"GitHubLogin",withExtension:"command"){
                            Button("开始 GitHub 官方登录…"){NSWorkspace.shared.open(file)}
                        }
                    }
                    Button("在 GitHub 网页新建…"){openWeb=true}.buttonStyle(.link)
                    Text("网页上请亲自核对账户和可见性。建好后可在上一页填写 HTTPS 或 SSH 地址。").reviewNote()
                }else if owner != nil{
                    TextField("仓库名，例如 project-archive",text:$name)
                        .accessibilityLabel("GitHub 仓库名").textFieldStyle(.roundedBorder).controlSize(.large)
                    if !name.isEmpty && target?.valid != true{
                        Text("名称请用英文字母、数字、短横线、下划线或点，最多 100 个字符，去掉 .git 后缀。").reviewNote()
                    }
                    Picker("可见性",selection:$access){
                        ForEach(HubAccess.allCases,id:\.rawValue){a in Text(a.label).tag(a)}
                    }.pickerStyle(.segmented)
                    Label(access.audience,systemImage:access == .restricted ? "lock":"globe").foregroundStyle(access == .restricted ? Color.secondary:.orange)
                    if access == .world{
                        Toggle("我已核对项目现有许可证和素材授权，确认可以公开。鲸鱼娘不会添加或改写许可证。",isOn:$rights).toggleStyle(.checkbox)
                    }
                    if let d=verified{
                        summary(d.target,"已核实 · 可以写入")
                    }else if let t=proposed{
                        summary(t,"准备新建空仓库")
                        Text("本次只建库，不添加文件、分支或许可证。").font(.callout)
                    }else{
                        Text("检查时只发送账户和仓库名。已有仓库保持原来的可见性。").reviewNote()
                    }
                }
                if !desk.message.isEmpty{Text(desk.message).foregroundStyle(verified==nil ? Color.orange:.secondary)}
            }.disabled(busy)
            Divider()
            HStack{
                Text("上传和移除本地项目都要另行确认。").reviewNote()
                Spacer()
                if let d=verified{
                    Button("使用这个仓库"){if target==d.target && ready{use(d)}}.buttonStyle(.borderedProminent)
                }else if let t=proposed{
                    Button(t.access == .restricted ? "确认新建私有仓库":"确认新建公开仓库"){create(t)}.buttonStyle(.borderedProminent).tint(t.access == .world ? Color.orange:nil)
                }else if owner != nil{
                    Button("检查仓库",action:check).buttonStyle(.borderedProminent).disabled(!ready)
                }
            }.disabled(busy)
        }
        .interactiveDismissDisabled(busy)
        .onAppear{connect()}.onChange(of:name){_ in clear()}.onChange(of:access){_ in clear()}
        .onChange(of:rights){value in if !value{clear()}}
        .alert("去 GitHub 网页建库？",isPresented:$openWeb){
            Button("留在这里",role:.cancel){}
            Button("打开网页"){visit("https://github.com/new")}
        }message:{Text("如需保密，在 GitHub 选择 Private（私有）后再创建。网页账户可能不同，鲸鱼娘不会替你提交。")}
    }
    private func summary(_ t:HubTarget,_ status:String)->some View{
        ReviewLabel(Text(status+" · "+t.access.label).font(.headline),
            Text(verbatim:t.full).textSelection(.enabled), spacing: 5).frame(maxWidth:.infinity,alignment:.leading).padding(12)
            .background(Color.accentColor.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
    }
}
