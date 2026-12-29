import AppKit
import SwiftUI

struct TaskReviewSheet:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var scan:TaskInspection
    let ink:Color
    var initialQuery:String?=nil
    var fromHome=false
    @State private var detailed=false
    private var guided:Bool{fromHome && initialQuery==nil && !detailed && !history}
    let close:()->Void
    @State private var history=false
    @State private var browse=WorkBrowseState()
    // Keep a single cancel shortcut in the active page. A popover may
    // deliver Escape to the sheet after it has already dismissed itself.
    private enum Guide {case rules,index}
    @State private var guide:Guide?
    @State private var deepInfo=false
    @State private var wholeBatch=false
    @State private var openAfterInspection=false
    @State private var showScope=false
    private func inspectBatch(){
        scan.judgment.reset()
        scan.refresh(model)
        if let result=scan.report,result.video_metadata && result.packages==true && result.tracks_checked==true {
            wholeBatch=true
        }else{showScope=true}
    }
    @State private var notice:String?
    private var height:CGFloat{min(562,max(395,(NSScreen.main?.visibleFrame.height ?? 768)-108))}
    private func copyPrompt(){
        let board=NSPasteboard.general
        board.clearContents()
        notice=board.setString(TaskInventory.updatePrompt,forType:.string) ? "已复制，粘贴到本机 Codex 即可。":"没有复制成功，请重试。"
    }
    private func reveal(_ row:TaskInventory.Row,_ output:Bool){
        scan.refresh(model)
        let relative=output ? "Documents/"+row.example:row.homeFolder
        guard scan.report != nil,!state.denyFiles(row.locations),
              VolumeInventory.reveal(relative,area:"home",file:output) else{
            notice="位置已变化或受保护，请重新核对。";return
        }
    }
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            if wholeBatch {
                BatchJudgmentView(model:model,scan:scan,state:state,ink:ink,close:{wholeBatch=false},follow:{group in
                    scan.refresh(model)
                    guard scan.report != nil,!state.denyFiles(group.members.flatMap(\.locations)) else{return}
                    browse=WorkBrowseState(view:.all,term:group.mainFolder.name,expanded:group.folderKeys)
                    detailed=true;history=false;wholeBatch=false
                })
            }else if let guide {
                guidePage(guide)
            }else{
                workspace
            }
        }.padding(.horizontal,21).padding(.vertical,16)
         .frame(width:714,height:height,alignment:.topLeading).tint(ink)
         .interactiveDismissDisabled(scan.storing || wholeBatch)
         .alert("先在本机核对全部作品？",isPresented:$showScope){
             Button("取消",role:.cancel){}
             Button("本机核对"){
                 notice=nil
                 scan.start(model,video:true,packages:true,tracks:true)
                 openAfterInspection=scan.busy
             }
         }message:{Text("范围包括筛选外的作品。先核对交付包、工作副本和视频轨道。下一步再决定是否请 DeepSeek 判断。")}
         .onChange(of:scan.busy){active in
             if !active && openAfterInspection{
                 openAfterInspection=false
                 if let r=scan.report,r.video_metadata,r.packages==true,r.tracks_checked==true {wholeBatch=true}
             }
         }
         .onAppear{
             if let initialQuery{browse.view = .all;browse.term=initialQuery}
             if !scan.busy && scan.report==nil && scan.problem==nil{scan.start(model)}
         }
         .onChange(of:model.safetyGeneration){_ in scan.refresh(model)}
         .onChange(of:guided){_ in scan.judgment.reset()}
         .onChange(of:guide){_ in scan.judgment.reset()}
         .onDisappear{scan.judgment.reset()}
         .task{@MainActor in
             while !Task.isCancelled {
                 scan.refresh(model)
                 do{try await Task.sleep(nanoseconds:3_000_000_000)}catch{return}
             }
         }
    }
    @ViewBuilder private var workspace:some View{
        HStack(spacing:11){
            Image(systemName:"rectangle.stack").font(.title2).foregroundStyle(ink)
            Text(scan.preview==nil ? "按作品整理":"确认范围").font(.title2.bold())
            if scan.preview==nil && scan.report != nil && !scan.busy && !history{
                Button("整批判断…"){inspectBatch()}
                  .help("在本机核对所有作品，再决定是否向 DeepSeek 发送匿名分类")
                  .disabled(!CleanupInquiry.canRead(model) || scan.judgment.thinking)
            }
            if scan.preview==nil && !guided{
                Button("判断依据"){guide = .rules}.buttonStyle(.link)
            }
            Spacer()
            if scan.preview != nil && !scan.busy{
                Button("返回作品"){scan.back()}
            }else if scan.busy{
                Button(scan.stopping ? "正在停止…":scan.storing ? "停止后续暂存":"停止核对"){scan.cancel()}.keyboardShortcut(.cancelAction).disabled(scan.stopping)
            }else{
                if guided {
                    if scan.report != nil {
                        Menu("更多"){
                            Button("重新核对"){notice=nil;scan.start(model)}.disabled(!model.canAct || state.protectFiles)
                            Button("判断依据"){guide = .rules}
                            Button("交付明细"){history=true}
                            Button("Codex 记录…"){guide = .index}
                        }.fixedSize().menuStyle(.borderlessButton)
                    }else{
                        Button("重新核对"){notice=nil;scan.start(model)}.disabled(!model.canAct || state.protectFiles)
                    }
                }else{
                    if scan.report != nil{
                        if fromHome && initialQuery==nil && !history{
                            Button("先看建议"){detailed=false;browse=WorkBrowseState()}.buttonStyle(.link)
                        }
                        Button(history ? "作品建议":"交付明细"){history.toggle()}.buttonStyle(.link)
                    }
                    Button("Codex 记录…"){guide = .index}
                        .help("查看临时工作区和更新交付记录的方式")
                    Button("重新核对"){notice=nil;scan.start(model)}.disabled(!model.canAct || state.protectFiles)
                }
                Button("完成"){close()}.keyboardShortcut(.cancelAction)
            }
        }
        if let notice=notice ?? scan.note{
            HStack{Text(notice).lineLimit(2).foregroundStyle(.secondary).help(notice);Spacer();Button("知道了"){self.notice=nil;scan.note=nil}.buttonStyle(.link)}
        }
        if scan.busy{
            Spacer()
            VStack(spacing:13){
                ProgressView().controlSize(.small)
                Text(scan.stopping ? "正在停止":scan.storing ? "正在复核并暂存":scan.stage.label).font(.headline)
                Text(scan.storing ? "已暂存的内容可在胃里恢复。停止会保留剩余文件。":scan.stage.count ?? "仅在本机核对，不会移动或删除文件").foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity)
            Spacer()
        }else if let plan=scan.preview{
            WorkPreviewPane(plan:plan,back:{scan.back()},confirm:{scan.confirm(model)})
        }else if let report=scan.report,!history{
            WorkPortfolio(report:report,state:state,model:model,scan:scan,judgment:scan.judgment,ink:ink,reveal:reveal,compare:{
                deepInfo=true
            },keep:{scan.keep($0,model)},preview:{scan.review($0,$1,model)},browse:$browse,
              showAll:guided ? {browse=WorkBrowseState(view:.all);detailed=true}:nil)
            .alert("深入核对本机作品？",isPresented:$deepInfo){
                Button("取消",role:.cancel){}
                Button("开始核对"){notice=nil;scan.start(model,video:true,packages:true,tracks:true)}
            }message:{Text("会核对所有符合条件的工作目录，包括筛选结果以外的作品。比较 ZIP 交付包、工作副本和视频轨道。只在本机读取，不会移动或删除文件。")}
        }else if let report=scan.report{
            TaskResults(report:report,state:state,ink:ink,reveal:reveal,movieCheck:{
                notice=nil;scan.start(model,video:true,packages:report.packages==true,tracks:report.tracks_checked==true)
            }){ rows in
                scan.refresh(model)
                guard scan.report != nil,!state.denyFiles(rows.flatMap(\.locations)),
                      let message=TaskInventory.request(rows) else{notice="记录或保护设置已变化，请重新核对。";return}
                let board=NSPasteboard.general
                board.clearContents()
                notice=board.setString(message,forType:.string) ? "已复制带相对目录的只读核对请求，请在本机 Codex 粘贴。":"复制失败，请重试。"
            }.id(report.scanned_at)
        }else{
            Spacer()
            Text(scan.problem ?? "准备核对工作目录").frame(maxWidth:.infinity)
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Spacer()
        }
    }
    private func topic(_ symbol:String,_ title:String,_ text:String)->some View{
        HStack(alignment:.top,spacing:13){
            Image(systemName:symbol).font(.title3).frame(width:24,height:22).foregroundStyle(ink)
            ReviewLabel(Text(title).font(.headline),
                Text(text).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true), spacing: 5)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private func guidePage(_ page:Guide)->some View{
        VStack(alignment:.leading,spacing:13){
            HStack{
                Button{guide=nil}label:{Label("返回核对",systemImage:"chevron.left")}
                    .buttonStyle(.link).keyboardShortcut(.cancelAction)
                Divider().frame(height:15)
                Text(page == .rules ? "判断依据":"Codex 记录").font(.title2.bold())
                Spacer()
                if scan.busy{
                    ProgressView().controlSize(.small)
                    Text(scan.stage.count ?? "核对中").foregroundStyle(.secondary).font(.callout)
                }
            }
            Divider()
            ScrollView{
                VStack(alignment:.leading,spacing:19){
                    if page == .rules{
                        topic("checkmark.seal","只留成果","有独立成果，工作区只剩试片、对照图或已逐字节核实的验收副本。交付过的原图和仍有引用的文件会保留。")
                        topic("folder","保留工程","优先保护工程、母版、模型和仍在用的素材。只把可单独核实的旧测试列出来。相同画面可能配有不同音轨，文件名和访问时间只能提供线索。")
                        topic("archivebox","整项可清","仅限静置至少 14 天的独立试验。工作区只有测试内容，还要核到独立试片。你可以选择留下试片。")
                        Divider()
                        topic("link","怎样确认交付","Codex 同一轮操作过工作目录、回复中有完成说明和成果链接，且输出文件当时生成或更新、现在仍能核对。其他工具按工程和导出目录识别，不读取聊天。交付不代表验收通过。")
                        topic("hand.raised","最后由你决定","深入核对只在本机读取。确认暂存前可以逐项查看范围。暂存会改变路径，不会腾出空间。作品不会自动清理，永久清理需要在胃里再次确认。")
                        if let r=scan.report{
                            Text("已查看 \(r.visited.formatted()) 项，跳过 \(r.skipped.formatted()) 项，另有 \(GoalMath.space(r.loose)) 散文件未分组。只计可核实的独占空间。").reviewNote()
                        }
                    }else{
                        if let lab=scan.report?.scratch,lab.count>0{
                            topic("folder","临时工作区 · "+WorkStudy.space(lab.bytes),"\(lab.matched) / \(lab.count) 个会话可核对。活动中 "+WorkStudy.space(lab.active)+"，已答复 "+WorkStudy.space(lab.ended)+"，曾交付 "+WorkStudy.space(lab.linked)+"，待核 "+WorkStudy.space(lab.unclear)+"。")
                            Divider()
                        }
                        topic("arrow.triangle.2.circlepath","更新交付索引","复制下方请求，粘贴到本机 Codex。它会核对相关任务，生成不含正文和原始路径的索引。完成后回到作品面板点「重新核对」。")
                        Text("这里只复制请求，不会发送清单或更改自动清理设置。").foregroundStyle(.secondary)
                        Button("复制给 Codex"){copyPrompt();guide=nil}.buttonStyle(.borderedProminent)
                    }
                }.padding(.vertical,6).padding(.trailing,13)
            }
        }
    }
}

struct TaskResults:View{
    let report:TaskInventory
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let reveal:(TaskInventory.Row,Bool)->Void
    var movieCheck:(()->Void)?=nil
    let copy:([TaskInventory.Row])->Void
    @State private var scope=TaskInventory.Scope.first
    @State private var search=""
    @State private var expanded:String?
    @State private var selected=Set<String>()
    private var allowed:[TaskInventory.Row]{report.rows.filter{!state.denyFiles($0.locations)}}
    private func reset(){selected.removeAll();expanded=nil}
    private func stat(_ title:String,_ rows:[TaskInventory.Row])->some View{
        ReviewLabel(Text("\(title) · \(rows.count) 个目录").reviewNote(),
            Text(GoalMath.space(TaskInventory.total(rows))).font(.title3.bold()).monospacedDigit().foregroundStyle(ink), spacing: 2).frame(maxWidth:.infinity,alignment:.leading)
    }
    private var warning:String?{
        if report.index_at==0{return "尚未收到交付记录。点「Codex 记录」，在本机 Codex 完成后再核对。"}
        if report.stale{return "索引已超过 7 天。请先让 Codex 更新记录。"}
        if report.limited || !report.activity_known{return "本轮未能完成盘点或核实占用状态，仅显示已查到的线索。"}
        return nil
    }
    var body:some View{
        let items=allowed
        let delivered=items.filter{$0.delivery>0}
        let candidates=items.filter(\.review_first)
        let shown=report.groups(scope,term:search){!state.denyFiles($0.locations)}
        let chosen=shown.filter{selected.contains($0.id)}.flatMap(\.members)
        VStack(alignment:.leading,spacing:10){
            HStack(spacing:12){
                stat("同轮有交付",delivered)
                Divider().frame(height:30)
                stat("未见续写",candidates)
                Divider().frame(height:30)
                stat("其中先看",candidates.filter{!$0.web})
            }.padding(.horizontal,14).padding(.vertical,10).background(ink.opacity(0.075),in:RoundedRectangle(cornerRadius:12))
            HStack(spacing:10){
                AgentTabs("任务范围",$scope,TaskInventory.Scope.allCases.map{($0,$0.rawValue)})
                TextField("搜索成果或目录",text:$search).textFieldStyle(.roundedBorder).frame(width:166)
            }
            Text(warning ?? scope.note).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
            Divider()
            if shown.isEmpty{
                VStack(spacing:10){
                    Text(search.isEmpty ? "这个范围还没有匹配的任务":"没找到匹配的成果或目录").font(.headline)
                    if !items.isEmpty{Button("查看全部工作目录"){scope = .all;search=""}.buttonStyle(.link)}
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }else{
                AgentPreview(trailing:6){
                    ForEach(shown){group in line(group);Divider()}
                }.id(scope.rawValue+"/"+search)
            }
            HStack(spacing:10){
                if chosen.isEmpty{
                    Text("\(shown.count) 组 · 仅统计占用，不计入可释放空间")
                    Spacer()
                    if let movieCheck,!report.video_metadata,candidates.contains(where:{$0.masters>0 && !$0.web && $0.output.lowercased().hasSuffix(".mp4")}){
                        Button("加查视频规格",action:movieCheck).buttonStyle(.link)
                            .disabled(state.pausesUnattended)
                            .help("重新核对，并读取候选任务中疑似母版与同轮 MP4 成果的本机视频索引。不会播放或删除。")
                    }else if report.index_at>0{Text("索引 \(TaskInventory.date(report.index_at)) · \(report.threads) 个会话")}
                }else{
                    Text("已选 \(selected.count) 组 · 目录占用 "+GoalMath.space(TaskInventory.total(chosen))).monospacedDigit()
                    Spacer()
                    Button("清空选择"){selected.removeAll()}.buttonStyle(.link)
                    Button("复制核对清单"){copy(chosen)}.help("复制所选工作目录的相对路径和只读核对请求，不会发送或处理文件")
                }
            }.reviewNote().frame(minHeight:25)
        }.onAppear{
            if !items.contains(where:{$0.scope == .first}){
                scope=items.first(where:{$0.review_first})?.scope ?? (delivered.isEmpty ? .all:delivered[0].scope)
            }
        }.onChange(of:scope){_ in reset()}.onChange(of:search){_ in reset()}
    }
    private func line(_ group:TaskInventory.Group)->some View{
        let isOpen=expanded==group.id
        let editable=(scope == .first || scope == .web) && group.members.allSatisfy(\.review_first)
        return VStack(alignment:.leading,spacing:8){
            HStack(spacing:10){
                if editable{
                    Toggle("加入只读核对清单",isOn:Binding(get:{selected.contains(group.id)},set:{v in
                        if v{selected.insert(group.id)}else{selected.remove(group.id)}
                    })).toggleStyle(.checkbox).labelsHidden().help("选入核对清单，不会处理文件")
                }
                let mismatch=group.members.contains{$0.comparison.map{$0.example != $0.master} ?? false}
                AgentDisclosure(group.title,mismatch ? "视频规格不同 · 请分别保留":group.subtitle,
                    amount:GoalMath.space(group.bytes),open:isOpen,amountColor:ink,badge:{
                    if group.members.contains(where:{$0.masters>0}){
                        Image(systemName:"shield.lefthalf.filled").foregroundStyle(ink).help("含疑似母版或净版，请展开查看").accessibilityLabel("含疑似母版或净版")
                    }
                },extra:{Text("\(group.members.count) 个目录").reviewNote()}){expanded=isOpen ? nil:group.id}.help(group.title)
            }
            if isOpen{detail(group)}
        }.padding(.vertical,10)
    }
    private func detail(_ group:TaskInventory.Group)->some View{
        VStack(alignment:.leading,spacing:10){
            if group.first.delivery>0{
                ReviewRow(Text("同轮成果示例　"+group.first.example).textSelection(.enabled),
                    Button("定位成果"){reveal(group.first,true)}.buttonStyle(.link).fixedSize(), alignment: .firstTextBaseline)
            }
            ForEach(group.members){row in
                if group.first.delivery>0 || row.id != group.first.id{Divider()}
                ReviewRow(Text("文稿 / "+row.folder).fontWeight(.medium).textSelection(.enabled),
                    Button("定位工作目录"){reveal(row,false)}.buttonStyle(.link).fixedSize(), alignment: .firstTextBaseline)
                Text(row.scope.rawValue+" · "+GoalMath.space(row.exclusive)+" · \(row.files.formatted()) 个文件 · 最后写入 "+TaskInventory.date(row.written)).foregroundStyle(ink)
                if !row.breakdown.isEmpty{Text(row.breakdown)}
                if let c=row.comparison{Text(c.note).foregroundStyle(ink).monospacedDigit().fixedSize(horizontal:false,vertical:true)}
                else if report.video_metadata && row.review_first && row.masters>0 && !row.web && row.output.lowercased().hasSuffix(".mp4"){
                    Text("未能读到两份可比的本机视频索引，请分别保留。").foregroundStyle(.secondary)
                }
                if !row.details.isEmpty{Text(row.details).foregroundStyle(.secondary)}
            }
        }.font(.callout).fixedSize(horizontal:false,vertical:true).padding(13)
            .frame(maxWidth:.infinity,alignment:.leading).background(ink.opacity(0.055),in:RoundedRectangle(cornerRadius:10))
    }
}
