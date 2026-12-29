import SwiftUI
import AppKit

struct ProjectArchiveButton:View{
    let action:()->Void
    var body:some View{
        Button(action:action){Label("项目存到 Git",systemImage:"shippingbox").fixedSize()}
            .accessibilityIdentifier("project-archive").help("挑选要保留的项目核心，验证成功后再决定是否移除本地")
    }
}

struct ProjectArchivePage:View {
    let model:AppModel
    @StateObject var desk:ArchiveDesk
    let ink:Color
    let close:()->Void
    @State private var choosingHub=false
    @State private var omissions=false
    @State private var input=""
    @State var editing:String?
    @State var limit=120
    @State var files:ArchiveReview?
    @State var detail=0
    @State var browse=AgentBrowse()

    init(model:AppModel,bridge:ArchiveBridge,ink:Color,close:@escaping()->Void){
        self.model=model
        _desk=StateObject(wrappedValue:ArchiveDesk(bridge:bridge))
        self.ink=ink
        self.close=close
    }
    private func dismiss(){
        if desk.batch{desk.back()}else{close()}
    }
    var body:some View{
        let screen=NSScreen.main?.visibleFrame.size ?? CGSize(width:860,height:800)
        let confirming=desk.step == .confirm || desk.step == .erase
        return AgentPanel(desk.step.rawValue,width:min(756,max(580,screen.width-80)),height:min(658,max(432,screen.height-113)),
                          bar:56,exit:confirming ? "取消":"完成",close:desk.busy ? nil:dismiss,tools:{
            if desk.busy{
                if desk.stoppable{Button("停止"){desk.stop()}}
            }else{
                switch desk.step{
                case .confirm:Button("返回修改"){desk.back(.review)}
                case .erase:Button("返回修改"){desk.back(.stored)}
                case .review:Button(desk.batch ? "返回":"更换项目"){desk.back(desk.batch ? .browse:.pick)}
                case .records:Button("返回"){desk.back()}
                default:Button("归档记录"){desk.back(.records)}.buttonStyle(.link)
                }
            }
        }){
            Divider()
            if !desk.message.isEmpty{
                Text(desk.message).font(.callout).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(12).background(.orange.opacity(0.11))
            }
            if desk.busy{
                ProgressView(desk.progress).multilineTextAlignment(.center).padding().frame(maxWidth:.infinity,maxHeight:.infinity)
            }else{
                content
                Divider()
                controls.padding(.horizontal,18).padding(.vertical,12)
            }
        }
        .tint(ink)
        .sheet(isPresented:$choosingHub){
            ArchiveHubView(desk:desk,use:{d in desk.input(d.target.url,verified:d);choosingHub=false},dismiss:{choosingHub=false}).tint(ink)
        }
        .sheet(isPresented:$omissions){missingFiles}
        .sheet(item:$files){names($0)}
        .onAppear{model.archiveDesk=desk;desk.scanHistory()}
        .onDisappear{if model.archiveDesk===desk{model.archiveDesk=nil}}
        .interactiveDismissDisabled(desk.busy || confirming)
        .onChange(of:desk.step){_ in editing=nil;input="";limit=120;browse=AgentBrowse()}
        .onChange(of:desk.tab){_ in limit=120;desk.search=""}
        .onChange(of:desk.search){_ in limit=120}
    }

    @ViewBuilder private var content:some View{
        switch desk.step{
        case .pick:
            AgentRecommendation(model:model,topic:.archive)
            AgentPreview(spacing:15,side:20,vertical:18){
                AgentResult(title:"哪些项目最占空间？",detail:"一起挑选要存的核心，默认保留本机原件。",icon:"folder.badge.plus",ink:ink){
                    Button("找大项目"){desk.back(.browse)}.buttonStyle(.borderedProminent).controlSize(.large)
                }.padding(18).background(ink.opacity(0.07),in:RoundedRectangle(cornerRadius:16))
                HStack{
                    Button("选择项目…"){desk.chooseProject()}
                    Button("输入项目路径…"){editing="project"}.buttonStyle(.link)
                    Text("单独调整文件，或检查已有 Git 历史").reviewNote()
                }
                if editing=="project"{pathField("项目文件夹路径","检查此项目",action:desk.browse)}
                if !desk.bridge.projects.isEmpty{
                    Text("最近检查的项目").font(.headline)
                    ForEach(desk.bridge.projects.prefix(limit)){p in
                        AgentDisclosure(p.name,relative(p.path),amount:"已识别 "+ArchiveAmount.size(p.bytes),open:nil,icon:"folder.fill",ink:ink){
                            desk.browse(p.path)
                        }.help(p.hold ? p.note:p.path).disabled(p.hold)
                    }
                    more(desk.bridge.projects.count)
                }
                if let recent=desk.history.first{Text("最近归档").font(.headline);record(recent)}
                else{Text("普通文件夹也可归档。只建独立分支，不上传旧提交。可从归档记录恢复到新位置。").reviewExplanation()}
            }
        case .browse:browser
        case .review,.confirm,.erase:
            if let plan=desk.plan{
                if desk.step == .review{picker(plan)}else{confirmation(plan)}
            }else{batchReview}
        case .stored:
            if let receipt=desk.receipt{stored(receipt)}else{results}
        case .records:
            AgentPreview(spacing:12,side:18,vertical:16){
                if desk.history.isEmpty{Text("还没有归档。上传后，仓库、分支和版本会保存在这里。").reviewNote()}
                ForEach(desk.history){record($0)}
            }
        case .restored:
            if let url=desk.restored,let receipt=desk.receipt{
                VStack(spacing:15){
                    Label("已取回 \(receipt.parts.count) 份核心文件",systemImage:"checkmark.seal.fill").font(.title2.bold())
                    Text(verbatim:url.path).textSelection(.enabled)
                    Text("未归档的依赖需要重新安装，本机配置需要重新填写。")
                    Button("在访达中显示"){NSWorkspace.shared.activateFileViewerSelecting([url])}
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
    }

    @ViewBuilder func pathField(_ label:String,_ button:String,manifest:Bool=false,action:@escaping(String)->Void)->some View{
        let path=(input as NSString).expandingTildeInPath
        let folder=path.hasSuffix("/") ? String(path.dropLast()):path
        let valid=folder.hasPrefix(desk.bridge.scope.home+"/") && !folder.contains("/.local/") && ArchiveFS.absolute(folder)
        HStack{
            TextField(label,text:$input).accessibilityLabel(label).textFieldStyle(.roundedBorder)
            Button(button){action(folder)}.disabled(!valid || (manifest && !path.hasSuffix(".whaleprojects.json")))
            Button("收起"){editing=nil;input=""}.buttonStyle(.link)
        }
    }
    @ViewBuilder func more(_ count:Int)->some View{
        if count>limit{Button("继续显示"){limit+=120}}
    }
    private var missingFiles:some View{
        AgentPanel("未存入仓库的源码和配置",width:530,height:min(460,(NSScreen.main?.visibleFrame.height ?? 650)-110),
                   exit:"返回",close:{omissions=false}){
            Text("锁定项留在本机，不能上传。请另行备份后再考虑移除原项目。")
            AgentPreview(spacing:9){
                ForEach(desk.omissions){file in
                    Text(verbatim:file.path).textSelection(.enabled)
                    Text(file.selectable ? "可返回文件清单补选":file.role.rawValue+" · 已锁定").reviewNote()
                    Divider()
                }
            }
        }
    }
    @ViewBuilder private var missingCode:some View{
        if !desk.omissions.isEmpty{
            Button{omissions=true}label:{
                Label(ArchivePolicy.omission(desk.omissions),systemImage:"exclamationmark.triangle.fill")
                    .font(.callout).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
            }.buttonStyle(.link).tint(.orange).help("查看未归档源码和工程配置")
        }
    }
    private func picker(_ p:ArchiveSnapshot)->some View{
        let term=desk.search.trimmingCharacters(in:.whitespacesAndNewlines)
        let all=desk.group[desk.tab]
        let list=term.isEmpty ? all:all.filter{$0.path.localizedCaseInsensitiveContains(term) || $0.role.rawValue.localizedCaseInsensitiveContains(term)}
        return VStack(alignment:.leading,spacing:11){
            ArchiveOverview(project:p.name,disk:p.disk,included:desk.sums[0],lost:desk.sums[1],builds:desk.sums[2],ink:ink,tab:$desk.tab)
            missingCode
            if let old=desk.earlier{
                ReviewRow(Text("有同名归档，可重新核对，无需再次上传。").reviewNote(),
                    Button("复核已有归档"){desk.revisit(old)}.help(old.destination))
            }else{Text(p.repo.summary).reviewExplanation()}
            HStack{
                TextField("搜索文件、目录或类型",text:$desk.search).textFieldStyle(.roundedBorder)
                if !desk.search.isEmpty{Button("清除"){desk.search=""}.buttonStyle(.link)}
                if !list.isEmpty && desk.tab==0 && list.count<=limit{
                    Button("全部取消勾选"){desk.change(list,include:false)}
                }
                Button("恢复建议"){desk.suggest()}.buttonStyle(.link)
            }
            AgentPreview{entries(list,editable:true)}
            Text(p.blockers.first ?? (desk.tab==1 ? "可勾选补充资源。锁定项不上传，移除项目会失去。":desk.tab==2 ? "请确认能重建这些内容，也可只归档。":"只存当前文件。原 Git 历史、暂存区和 stash 不上传。")).reviewExplanation()
            HStack{
                Button("GitHub…"){choosingHub=true}.accessibilityLabel("新建或选择 GitHub 仓库")
                TextField("HTTPS 或 SSH 地址",text:Binding(get:{desk.address},set:{desk.input($0)}))
                    .textFieldStyle(.roundedBorder).accessibilityLabel("归档仓库地址")
                Button("选本机仓库…"){desk.chooseDestination()}
            }
            if let d=desk.hub{Label("已核实 · "+d.target.access.label+" · "+d.target.full,systemImage:d.target.access == .world ? "globe":"lock.fill")}
            if !desk.address.isEmpty && desk.endpoint==nil{Text(ArchiveEndpoint.invalid.note).reviewNote()}
        }.padding(.horizontal,20).padding(.vertical,14)
    }
    @ViewBuilder private func entries(_ list:[ArchiveEntry],editable:Bool=false)->some View{
        if list.isEmpty{Text(desk.search.isEmpty ? "这一栏没有文件。":"没有匹配项。").reviewNote()}
        ForEach(list.prefix(limit)){file in
            HStack(spacing:10){
                if editable{
                    if file.selectable{
                        Toggle("",isOn:Binding(get:{desk.selection.contains(file.path)},set:{desk.change([file],include:$0)}))
                            .labelsHidden().toggleStyle(.checkbox).accessibilityLabel("存到 Git "+file.path)
                    }else{Image(systemName:"lock.fill").foregroundStyle(.secondary).frame(width:16)}
                }
                ReviewLabel(Text(verbatim:file.path).lineLimit(2).truncationMode(.middle).help(file.path).textSelection(.enabled),
                    Text(file.role.rawValue+(file.status.isEmpty || file.role == .ignored ? "":" · "+file.status)).reviewNote(.caption))
                Spacer()
                Text(ArchiveAmount.size(file.file.size)).monospacedDigit().fixedSize()
            }.padding(.vertical,5)
            Divider()
        }
        more(list.count)
    }
    private func confirmation(_ p:ArchiveSnapshot)->some View{
        let erase=desk.step == .erase
        let skipped=desk.group[1]+desk.group[2]
        let media=skipped.filter{["mp4","mkv","mov","m4v","wav","mp3","webm"].contains(($0.path as NSString).pathExtension.lowercased())}
        let models=skipped.filter{["blend","obj","psd","glb","npz","fbx","ai","prproj","aep"].contains(($0.path as NSString).pathExtension.lowercased())}
        return AgentPreview(spacing:12,side:20,vertical:18){
            if erase{
                Label("将永久移除整个「\(p.name)」",systemImage:"exclamationmark.triangle.fill").font(.title3.bold()).foregroundStyle(.red)
                Text(verbatim:p.root).textSelection(.enabled)
                Text("包括所有子目录、未选内容及本地 Git 记录。外部链接仅移除链接本身。")
                if let r=desk.receipt{Text(verbatim:r.destination+"  ·  "+String(r.commit.prefix(12))).textSelection(.enabled)}
            }else{
                Text(verbatim:desk.endpoint?.value ?? "").font(.headline).textSelection(.enabled)
                Text("将为「\(p.name)」新建独立分支。仓库读者可以访问这些文件，请核对权限和内容。")
                if let d=desk.hub{Text(d.target.access.label+" · "+d.target.access.audience).font(.headline).foregroundStyle(d.target.access == .world ? Color.orange:ink)}
                else if desk.endpoint?.local==false{Text("手填地址未核实可见性。请先确认谁能读取这份归档。").foregroundStyle(.orange)}
                if !desk.localPaths.isEmpty{
                    Text("\(desk.localPaths.count) 份文件含本机用户路径，可能暴露用户名，换电脑后路径可能失效。").foregroundStyle(.orange)
                    ForEach(desk.localPaths.prefix(5)){Text(verbatim:$0.path).textSelection(.enabled)}
                    Toggle("我已核对，允许保留这些路径并上传",isOn:$desk.accepted)
                }
            }
            VStack(alignment:.leading,spacing:7){
                Text("整删最多腾出 "+ArchiveAmount.size(p.disk)+"。可恢复 \(desk.sums[0].count) 份，另有 \(skipped.count) 份无法从这份归档取回。").font(.headline)
                if !media.isEmpty{Text("有 \(media.count) 份音视频留在仓库外。未核实独立成片，删除后可能无法重剪。")}
                if !models.isEmpty{Text("\(models.count) 份工程或模型没有入库，可能无法继续制作。")}
                missingCode
                if p.repo.git{
                    Text("原仓库的 \(p.repo.branches) 个分支、\(p.repo.localCommits) 个可能仅在本地的提交、\(p.repo.stashes) 条 stash 和暂存区均不上传。")
                    Text("按本机已知的远端记录估算。工作区改动和未跟踪文件只保存已勾选的当前版本。").reviewNote()
                }
                Text("其中 \(desk.sums[1].count) 项 · "+ArchiveAmount.size(desk.sums[1].bytes)+" 需另行保留，\(desk.sums[2].count) 项 · "+ArchiveAmount.size(desk.sums[2].bytes)+" 通常能重建。")
                if p.entries.contains(where:{ArchivePolicy.automation($0.path)}){Text("已排除自动运行的工作流文件，恢复后需要另行配置。")}
                let locked=desk.group[1].filter{$0.role == .sensitive}.count,ignored=desk.group[1].filter{$0.role == .ignored}.count
                if locked+ignored+p.emptyFolders>0{Text("其中私密或本机资料 \(locked) 项、忽略文件 \(ignored) 项。另有 \(p.emptyFolders) 个空目录不会恢复。")}
                DisclosureGroup("查看未上传的文件"){entries(skipped)}
            }.fixedSize(horizontal:false,vertical:true).padding(14).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.orange.opacity(0.09),in:RoundedRectangle(cornerRadius:12))
            if erase{
                Toggle("我已核对「\(p.name)」和未归档内容，确认不再需要本地原件",isOn:$desk.accepted)
                Button("保留本地，返回结果"){desk.back(.stored)}.buttonStyle(.link)
            }else{
                Text("上传 \(desk.sums[0].count) 份当前文件 · "+ArchiveAmount.size(desk.sums[0].bytes)).font(.headline)
                entries(desk.group[0])
            }
        }
    }
    private func record(_ r:ArchiveReceipt)->some View{
        VStack(alignment:.leading,spacing:7){
            ReviewRow(Text(verbatim:r.name).font(.headline)){
                Text(r.date,style:.date).reviewNote()
                Button("输入恢复位置…"){editing=r.id;input=""}.buttonStyle(.link)
                Button("恢复到…"){desk.chooseParent(r)}
            }
            if editing==r.id{pathField("恢复位置路径","取回到新文件夹"){desk.restore(r,parent:URL(fileURLWithPath:$0,isDirectory:true))}}
            Text(verbatim:r.destination).textSelection(.enabled)
            Text(verbatim:r.branch).textSelection(.enabled).font(.callout)
            Text(verbatim:r.commit).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
            if let clips=r.trimmed,!clips.isEmpty{
                DisclosureGroup("已单独清理 \(clips.count) 段视频"){paths(clips)}
            }
            if r.state == .pending{
                if desk.history.contains(where:{$0.state == .verified && $0.date>r.date && $0.name==r.name && $0.destination==r.destination && $0.parts==r.parts}){
                    Text("这次未完成。相同文件已有较新的已验证归档，请使用新记录。").reviewNote()
                }else{Text("尚未完成验证。可尝试恢复以核实分支，找不到时请保留原项目。").foregroundStyle(.orange)}
            }
            if r.state == .removing || r.state == .interrupted{
                Text("移除未确认完成，请先核实原位置和剩余文件。").foregroundStyle(.orange)
                if let path=r.remainder{Text(verbatim:path).textSelection(.enabled)}
            }
            DisclosureGroup("\(r.parts.count) 份核心文件 · "+ArchiveAmount.size(r.bytes)){paths(r.parts.map(\.path))}
        }.padding(15).frame(maxWidth:.infinity,alignment:.leading)
         .background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:15))
    }
    @ViewBuilder func paths(_ values:[String])->some View{
        ForEach(values.prefix(limit),id:\.self){Text(verbatim:$0).font(.callout).textSelection(.enabled)}
        more(values.count)
    }
    private func stored(_ r:ArchiveReceipt)->some View{
        AgentPreview(spacing:16,side:20,vertical:18){
            Text(r.state == .removed ? "已移除本地项目":r.state == .verified ? "远端核心已逐份核对，本地项目仍在":"需要核对本地状态")
                .font(.title3.bold()).foregroundStyle(ink)
            record(r)
            if r.state == .removed{
                Text("处理前预计可腾出 "+ArchiveAmount.size(r.disk))
                if let before=r.before,let after=r.after{
                    Text("磁盘可用 "+ArchiveAmount.size(before)+" → "+ArchiveAmount.size(after))
                    diskDelta(after-before)
                }else{Text("没有取得完整的磁盘读数。")}
            }else if let reason=desk.plan?.blockers.first{Text(reason).reviewNote()}
            else if desk.proof != nil{Text("只保留核心时，可再次回读核对再移除本地项目。之后在「归档记录」中恢复。")}
        }
    }
    private var controls:some View{
        HStack(spacing:12){
            switch desk.step{
            case .pick:Text("检查在本机完成，确认后才上传。").reviewNote()
            case .browse:
                ReviewRow(Text("已选 \(desk.picked.count) 个项目"),
                    Button("核对选中项目",action:desk.inspectPicked).buttonStyle(.borderedProminent).disabled(desk.picked.isEmpty))
            case .review:
                if desk.batch{
                    Text("已有私有仓库")
                    TextField("GitHub 仓库名",text:$desk.repo).textFieldStyle(.roundedBorder)
                }else{Text("可点上方三栏调整范围。移除本地需要另行确认。").reviewExplanation();Spacer()}
                Button(desk.batch ? "核对仓库与范围":"核对上传内容…",action:desk.confirm).buttonStyle(.borderedProminent).disabled(!desk.valid)
            case .confirm:
                if desk.batch{batchApproval}
                else{
                    ReviewRow(Text("只新建归档分支。原项目和已有分支保持原样。").reviewExplanation(),
                        Button("确认上传 \(desk.sums[0].count) 份",action:desk.commit).buttonStyle(.borderedProminent).disabled(!desk.canCommit))
                }
            case .erase:
                ReviewRow(Text("永久移除，不经过废纸篓。").reviewNote(),
                    Button("永久移除「"+(desk.plan?.name ?? "")+"」",role:.destructive,action:desk.commit)
                        .tint(.red).disabled(!desk.canCommit).focusable(false).lineLimit(1).truncationMode(.middle))
            case .stored:
                Text("从归档记录可把核心取回到新文件夹。").reviewNote()
                if desk.receipt?.state == .verified,desk.proof != nil,desk.plan?.blockers.isEmpty==true{
                    Spacer()
                    Button("移除本地项目…",action:desk.previewRemoval)
                    Button("只归档，保留本地",action:close).buttonStyle(.borderedProminent)
                }
            case .records:
                ReviewRow(Text("恢复时新建项目文件夹，不覆盖同名内容。").reviewNote(),
                    Button("选择项目…"){desk.back();desk.chooseProject()})
            case .restored:Text("已按归档版本核对文件内容与可执行权限。").reviewNote()
            }
        }
    }
}
