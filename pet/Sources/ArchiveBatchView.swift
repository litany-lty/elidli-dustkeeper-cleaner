import SwiftUI

extension ProjectArchivePage {
    func relative(_ path:String)->String{
        let prefix=desk.bridge.scope.home+"/"
        return path.hasPrefix(prefix) ? "~/"+String(path.dropFirst(prefix.count)):path
    }
    var browser:some View{
        VStack(spacing:10){
            HStack{
                Button("查工作目录"){desk.find()}.buttonStyle(.borderedProminent)
                Button("从全盘补查"){desk.find(disk:true)}
                Spacer()
                Button("选文件夹…"){desk.panel(projects:true)}
                Menu("读入清单"){
                    Button("选择项目清单…"){desk.panel(projects:false)}
                    Button("输入清单路径…"){editing="manifest"}
                }
            }
            if editing=="manifest"{pathField("项目清单路径","核对清单",manifest:true){desk.inspect([],file:$0)}}
            if desk.hints.isEmpty{
                VStack(spacing:12){
                    Image(systemName:"magnifyingglass").font(.system(size:37)).foregroundStyle(ink)
                    Text("先从大项目开始").font(.title3.bold())
                    Text("在本机查找作品和试验目录，按占用排序。检查不会上传文件。").reviewNote()
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }else{
                ReviewRow(Text("\(desk.hints.count) 个目录 · 由大到小").reviewNote(),
                    TextField("搜索项目",text:$desk.search).textFieldStyle(.roundedBorder).frame(maxWidth:245))
                Divider()
                AgentPreview{
                    ForEach(desk.visible){hint($0);Divider()}
                    if desk.visible.isEmpty{Text("没有符合的目录。").padding()}
                }
            }
        }.padding(16)
    }
    private func hint(_ p:ArchiveHint)->some View{
        let picked=Binding(get:{desk.picked.contains(p.id)},set:{on in
            if on{desk.picked.insert(p.id)}else{desk.picked.remove(p.id)}
        })
        return Toggle(isOn:picked){
            AgentResult(title:p.name,detail:relative(p.path),amount:ArchiveAmount.size(p.bytes),compact:true){
                if p.hold || !p.note.isEmpty{Text(p.note).reviewNote()}
            }
        }.toggleStyle(.checkbox).disabled(p.hold).help(p.path).padding(.vertical,10)
    }
    var batchReview:some View{
        let jobs=desk.choice,reviewing=desk.step == .review
        let upload=jobs.reduce(Int64(0)){GoalMath.add($0,$1.review.item.upload)}
        let projected=jobs.reduce(Int64(0)){GoalMath.add($0,$1.expected)}
        let impact=CleanupImpact.project(jobs)
        return VStack(spacing:10){
            ReviewRow(Text("存 \(jobs.count) 个项目 · "+ArchiveAmount.size(upload)),
                Text(!desk.destructive ? "保留本机原件":projected==0 ? "独占空间未确认":"预计最多腾出 "+ArchiveAmount.size(projected))
                    .fontWeight(.semibold).foregroundStyle(ink)).padding(.horizontal,18)
            if reviewing{
                HStack{
                    Button("选择可存项"){
                        desk.actions=Dictionary(uniqueKeysWithValues:desk.rows.filter{$0.item.allowed}.map{($0.id,.keep)})
                    }.buttonStyle(.link)
                    Button("清空"){desk.actions=[:]}.buttonStyle(.link)
                    Spacer()
                    Menu("统一设定本地处理"){
                        ForEach(ArchiveLocalAction.allCases){mode in Button(mode.rawValue){desk.use(mode)}}
                    }.fixedSize().disabled(jobs.isEmpty)
                }.padding(.horizontal,18)
            }
            Divider()
            AgentPreview(spacing:10,side:16,vertical:4){
                if !reviewing{
                    Label("私有 · "+(desk.hub?.target.full ?? ""),systemImage:"lock.fill").font(.headline)
                    Text("请逐项确认。每个项目单独建分支，核实内容和权限后才处理本地，遇到变化就跳过。").reviewExplanation()
                }
                if !jobs.isEmpty{Text(impact.text).fixedSize(horizontal:false,vertical:true)}
                if reviewing{
                    ForEach(desk.issues.indices,id:\.self){Text(verbatim:desk.issues[$0]).reviewNote().textSelection(.enabled)}
                    ForEach(desk.rows){row in project(row,mode:desk.actions[row.id],reviewing:true)}
                }else{
                    ForEach(jobs){job in project(job.review,mode:job.local,reviewing:false)}
                }
            }
        }.padding(.top,12)
    }
    private func project(_ r:ArchiveReview,mode:ArchiveLocalAction?,reviewing:Bool)->some View{
        let item=r.item,chosen=reviewing ? mode != nil:desk.approved.contains(r.id)
        let title=desk.display(r.id)
        let risky=mode == .remove || mode == .trim
        let amount=ArchiveAmount.size(mode == .trim ? r.clipBytes:item.disk)
        let caption=mode == .trim ? r.status+" · 项目 "+ArchiveAmount.size(item.disk):r.status
        return AgentFinding(ink:risky ? .red:ink,title:title,path:r.id,caption:caption,amount:risky ? "最多省 "+amount:amount,
            expanded:$browse[open:r.id],pick:.init(count:chosen ? 1:0,total:1,label:(reviewing ? "选择 ":"确认 ")+title,
                enabled:item.allowed){on in
                    if reviewing{desk.actions[r.id]=on ? .keep:nil}
                    else if on{desk.approved.insert(r.id)}
                    else{desk.approved.remove(r.id)}
                }){
            Text(verbatim:relative(r.id)).reviewNote(.caption).textSelection(.enabled).help(r.id)
            ReviewRow(Button("上传 \(item.parts.count) 份，未存 \(item.omitted) 份"){detail=0;files=r}.buttonStyle(.link)){
                if !reviewing,let mode{Text(mode.rawValue).fontWeight(.medium).foregroundStyle(risky ? Color.red:.secondary)}
                else if reviewing && chosen{
                    Picker("验证归档后",selection:Binding(get:{mode ?? .keep},set:{desk.actions[r.id]=$0})){
                        Text("保留原件").tag(ArchiveLocalAction.keep)
                        if r.canTrim{Text("只清 \(r.clips.count) 段视频").tag(ArchiveLocalAction.trim)}
                        if r.canRemove{Text("移除整个项目").tag(ArchiveLocalAction.remove)}
                    }.fixedSize()
                }
            }
            if mode == .trim{
                Button("查看将永久删除的 \(r.clips.count) 段视频 · "+ArchiveAmount.size(r.clipBytes)){detail=2;files=r}.buttonStyle(.link)
                Text("这些镜头可能是唯一版本。其余文件在原位置保留。").font(.callout)
            }else if mode == .remove || (reviewing && r.canRemove && item.omitted>0){
                Text("整删最多省 "+ArchiveAmount.size(item.disk)+"，"+CleanupImpact.project([.init(review:r,local:.remove)]).text)
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                if reviewing && mode == .remove{Button("改为保留原件"){desk.actions[r.id] = .keep}.buttonStyle(.link)}
            }else if reviewing{Text(item.notice).reviewExplanation()}
        } evidence:{}
    }
    func names(_ row:ArchiveReview)->some View{
        let paths=detail==0 ? row.item.parts.map(\.path):detail==1 ? row.omittedPaths:row.clips
        return AgentPanel(row.item.name,width:535,height:min(475,(NSScreen.main?.visibleFrame.height ?? 700)-100),exit:"返回",close:{files=nil}){
            AgentTabs("文件",$detail,["上传 \(row.item.parts.count)","不上传 \(row.item.omitted)","可单独清的视频 \(row.clips.count)"])
            AgentPreview(spacing:10){
                self.paths(paths)
                if paths.isEmpty{Text("这一类没有文件。").reviewNote()}
            }
        }
    }
    var batchApproval:some View{
        VStack(alignment:.leading,spacing:10){
            if desk.destructive{
                Button("改为只存核心，保留所有原件"){desk.back(.review);desk.use(.keep)}.buttonStyle(.link)
                Toggle("我同意验证归档后按以上范围永久删除。未上传的内容无法从 Git 恢复。",isOn:$desk.accepted)
                    .toggleStyle(.checkbox).fixedSize(horizontal:false,vertical:true)
            }
            ReviewRow(Text("已确认 \(desk.approved.count) / \(desk.choice.count) 项").reviewNote(),
                Button(desk.destructive ? "存入并按所选范围清理":"只存入私有仓库",action:desk.commit)
                    .buttonStyle(.borderedProminent).tint(desk.destructive ? .red:ink).disabled(!desk.canCommit))
        }
    }
    func diskDelta(_ value:Int64)->some View{
        ReviewLabel(Text("全盘可用 "+(value<0 ? "减少 ":"增加 ")+ArchiveAmount.size(abs(value))).monospacedDigit().fontWeight(.semibold).foregroundStyle(ink),
            Text("全盘变化也受其他应用读写和系统快照影响。").reviewNote(.caption))
    }
    var results:some View{
        let total=desk.choice.count,list=desk.outcomes.filter(\.verified)
        let removed=list.filter{$0.receipt?.state == .removed}.count
        let videos=list.reduce(0){$0+($1.receipt?.trimmed?.count ?? 0)}
        let kept=list.filter{!$0.changed}.count
        return AgentPreview(spacing:11,side:18,vertical:16){
            ReviewRow(Text("共 \(total) 项 · 已移除 \(removed) 个目录").font(.headline)){
                if let value=desk.diskChange{diskDelta(value)}
            }
            Text("原样保留 \(kept) 项 · 跳过或需核对 \(total-list.count) 项"+(videos>0 ? " · 另清 \(videos) 段视频":""))
            ForEach(desk.outcomes){outcome in
                Divider()
                Text(verbatim:desk.display(outcome.id)).font(.headline).lineLimit(2).help(outcome.id)
                Text(outcome.message).font(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                if let receipt=outcome.receipt{
                    DisclosureGroup("分支信息"){
                        Text(verbatim:receipt.branch).reviewNote(.caption).textSelection(.enabled)
                        if receipt.state == .removed{Text("原独占 "+ArchiveAmount.size(receipt.disk))}
                    }
                }
            }
        }
    }
}
