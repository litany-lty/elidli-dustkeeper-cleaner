import SwiftUI

struct WorkPortfolio:View{
    let report:TaskInventory
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var model:AppModel
    let scan:TaskInspection
    @ObservedObject var judgment:WorkJudgment
    @State private var offer:WorkJudgment.Offer?
    @State private var large=false
    @StateObject private var scopedGuide=CleanupCoach()
    @State private var selectedFolder:TaskInventory.Row?
    @State private var preference:CleanupQuestion.Preference = .effort
    let ink:Color
    let reveal:(TaskInventory.Row,Bool)->Void
    let compare:()->Void
    let keep:(TaskInventory.Group)->Void
    let preview:(TaskInventory.Row,WorkChoice)->Void
    @Binding var browse:WorkBrowseState
    var showAll:(()->Void)?=nil
    private var view:TaskInventory.Viewpoint{browse.view}
    private var focus:WorkChoice?{browse.focus}
    private var term:String{browse.term}
    private var groups:[TaskInventory.Group]{
        report.portfolio(view,term:term){!state.denyFiles($0.locations)}
    }
    private func palette(_ choice:WorkChoice)->Color{
        switch choice{case .edit:return ink;case .final:return Color(nsColor:.systemTeal);case .retire:return .orange}
    }
    private func reset(){browse.focus=nil;browse.expanded=nil}
    var body:some View{
        Group {
            if let showAll {highlights(showAll)}
            else{fullList}
        }.sheet(item:$selectedFolder,onDismiss:{scan.refresh(model)}){
            row in
            CleanupInquirySheet(model:model,coach:scopedGuide,ink:ink,scope:row.homeFolder){_ in selectedFolder=nil}
        }
    }
    private func highlights(_ more:@escaping ()->Void)->some View{
        let bigger=report.largeWorks{!state.denyFiles($0.locations)}
        let usual=report.firstWorks{!state.denyFiles($0.locations)}
        let useLarge=(!bigger.isEmpty && (large || usual.isEmpty))
        let local=useLarge ? bigger:usual
        let picks=judgment.ranked(local)
        let comparable = !picks.isEmpty && picks.allSatisfy{report.comparison($0,large:useLarge) != nil}
        let count=picks.count
        let shared=judgment.sharedCall(picks.map(\.id))
        let preview=picks.contains(where:\.canPreview)
        let retained=report.retainedMatches{!state.denyFiles($0.locations)}
        let uncertain=report.limited || report.stale || !report.activity_known || report.origin_limited==true
        let title=useLarge ? "从大作品里找线索" : count==0 ? (uncertain ? "这次没能核实完整" : "这些作品先留着") :
            (preview ? "先看这 \(count) 组作品":"有 \(count) 组作品值得再看")
        let detail=useLarge ? "工程留在原处。只核对你点开的工作目录。" : count==0 ? (uncertain ? "资料不足，先保留原文件。" : "暂时没找到能单独整理的旧文件。") :
            (preview ? "点开看具体范围，暂存前还会请你确认。" : "只提供线索。还想改版或复用的话，就先留着。")
        return VStack(alignment:.leading,spacing:13){
            ScrollViewReader{proxy in
                ScrollView{
                    VStack(alignment:.leading,spacing:9){
                        HStack(spacing:14){
                            if picks.isEmpty {
                                PetPortrait(pose:"wave",animated:false).frame(width:78,height:78)
                            }else{
                                FoodPlate(dish:.bento,size:67)
                            }
                            ReviewLabel(Text(title).font(.title2.bold()),
                                Text(judgment.note ?? detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true), spacing: 6)
                            Spacer(minLength:0)
                            if comparable {comparison(local,large:useLarge)}
                        }.padding(17).frame(maxWidth:.infinity,alignment:.leading)
                            .background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:16))
                        if let shared {
                            Label("\(count) 组作品 · "+shared.title+"。"+shared.detail,systemImage:"sparkles")
                                .font(.callout).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)
                                .frame(maxWidth:.infinity,alignment:.leading).padding(.top,3)
                        }
                        ForEach(picks){group in
                            if shared==nil,let call=judgment.calls[group.id],judgment.order.count==picks.count,
                               Set(judgment.order)==Set(picks.map(\.id)){
                                Label(call.title+" · "+call.detail,systemImage:"sparkles")
                                    .font(.callout).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)
                            }
                            if useLarge {
                                largeSummary(group).id(group.id)
                            }else if !group.canPreview,let hint=report.trial(group.first) {
                                trialSummary(group,hint).id(group.id)
                            }else{
                                entry(group).id(group.id)
                            }
                            if group.id != picks.last?.id{Divider().padding(.leading,40)}
                        }
                        if let retained,!useLarge {
                            HStack(alignment:.top,spacing:10){
                                Image(systemName:"checkmark.shield").foregroundStyle(ink)
                                VStack(alignment:.leading,spacing:5){
                                    Text("这些先保留").fontWeight(.medium)
                                    Text(retained).font(.callout).lineSpacing(3).foregroundStyle(.secondary)
                                        .fixedSize(horizontal:false,vertical:true)
                                }
                                Spacer(minLength:0)
                            }.padding(.horizontal,12).padding(.vertical,7)
                        }
                    }.padding(.trailing,5).padding(.bottom,5)
                }
                .onChange(of:browse.expanded){_ in
                    if let target=browse.restored(in:picks){proxy.scrollTo(target.id,anchor:.top)}
                }
            }
            Divider()
            HStack(spacing:12){
                Text("已查看 \(report.rows.count) 个工作目录"+(uncertain ? " · 部分结果":""))
                    .reviewNote()
                Spacer()
                if !bigger.isEmpty && !usual.isEmpty {
                    Button(useLarge ? "回到建议":"看大作品"){judgment.reset();offer=nil;large.toggle()}
                        .buttonStyle(.bordered)
                }
                Button("查看全部作品",action:more).buttonStyle(.link)
                if report.packages==true && report.tracks_checked==true{
                    Label(uncertain ? "已核对部分内容":"已深入核对",systemImage:"checkmark.circle").foregroundStyle(ink)
                }else{
                    Button("深入核对…",action:compare)
                        .disabled(state.pausesUnattended)
                        .help("在本机核对交付包和视频轨道，不会移动或删除文件")
                }
            }
        }
    }

    private func explore(_ row:TaskInventory.Row) {
        scan.refresh(model)
        guard let fresh=scan.report,fresh.scanned_at==report.scanned_at,
              let item=fresh.rows.first(where:{$0.folder==row.folder}),item.canExplore,
              fresh.activity_known,!fresh.stale,CleanupInquiry.canRead(model),
              fresh.rows.filter({$0.groupKey==item.groupKey}).allSatisfy({$0.canExplore && !state.denyFiles($0.locations)}) else{
            scan.note="目录状态或保护发生变化，保留原件。请重新核对。";return
        }
        if judgment.thinking {judgment.reset()}
        selectedFolder=item
    }
    private func largeSummary(_ group:TaskInventory.Group)->some View {
        let row=group.mainFolder
        let reason = row.cited || row.web ? "工作路径可能还在被引用，整组保留。" :
            row.masters>0 || row.sources>0 ? "有疑似母版或源文件，先留好工程。" : "缺少完整的交付证据，先查目录内部。"
        return VStack(alignment:.leading,spacing:8) {
            ReviewRow(Text(group.title).font(.headline).lineLimit(1).truncationMode(.middle).help(row.folder),
                Text("占用 "+WorkStudy.space(group.bytes)).monospacedDigit().fontWeight(.medium).fixedSize())
            if group.members.count>1 {
                Text("\(group.members.count) 个目录，先看最大的「\(row.name)」 · "+WorkStudy.space(row.exclusive))
                    .font(.callout).lineLimit(2).truncationMode(.middle)
            }
            Text(row.breakdown).reviewExplanation()
            Text(reason).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:16) {
                Button("查里面的文件"){explore(row)}.disabled(!CleanupInquiry.canRead(model))
                Button("在访达查看"){reveal(row,false)}.buttonStyle(.link)
                Spacer()
                Button("本轮保留"){keep(group)}.buttonStyle(.link)
            }
        }.padding(.vertical,8)
    }
    @ViewBuilder private func comparison(_ local:[TaskInventory.Group],large:Bool)->some View {
        if judgment.thinking {
            ProgressView().controlSize(.small)
            Button("停止判断"){judgment.reset()}
        } else {
            Button {
                offer=judgment.offer(local,report,model,large:large)
                preference=judgment.preference
            }label:{Label("请 DeepSeek 判断",systemImage:"sparkles")}
                .disabled(!CleanupInquiry.canRead(model))
                .popover(item:$offer,arrowEdge:.bottom){captured in
                    CleanupConsent(close:{offer=nil},draft:$preference,count:captured.folders.count,scope:"按当前作品清单",ready:CleanupInquiry.canRead(model),
                        local:{judgment.local($0,report,local)},connect:{model.onCoachBrain?()},
                        send:{judgment.compare($0,rows:local,scan:scan,model:model,large:large,approved:captured)})
                }
        }
    }

    // Hints have no execution controls. Show why and what could be lost
    // without requiring a second click or disclosing the whole path.
    private func trialSummary(_ group:TaskInventory.Group,_ hint:CoachTrial)->some View{
        let row=group.first
        return VStack(alignment:.leading,spacing:8){
            HStack(spacing:10){
                VStack(alignment:.leading,spacing:4){
                    Text(group.title).font(.headline).lineLimit(1).truncationMode(.middle).help(row.folder)
                    Text([row.origin ?? "本机",hint.label,"目录共 \(hint.files) 项"].joined(separator:" · "))
                        .reviewNote()
                }
                Spacer()
                Text("相关文件占 "+WorkStudy.space(hint.bytes)).monospacedDigit().fontWeight(.medium).fixedSize()
            }
            Text(hint.reason).fixedSize(horizontal:false,vertical:true).padding(.top,3)
            Text(hint.cost).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:16){
                if row.canExplore && report.activity_known && !report.stale {
                    Button("查里面的文件"){explore(row)}.disabled(!CleanupInquiry.canRead(model))
                }
                Button("在访达查看"){reveal(row,false)}.buttonStyle(.link).help(row.folder)
                Button("本轮保留"){keep(group)}.buttonStyle(.link)
                    .help("本轮不再建议整理这份作品，同时暂停后台清理。可在目标模式里取消。")
            }.padding(.top,4)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
    }

    private var fullList:some View{
        let items=groups
        let shown=items.filter{focus==nil || $0.choice==focus}
        return VStack(alignment:.leading,spacing:11){
            HStack(spacing:12){
                Picker("作品范围",selection:$browse.view){
                    ForEach(TaskInventory.Viewpoint.allCases.filter{ candidate in
                        candidate != .trials || view == .trials || !report.portfolio(.trials,term:"",allow:{ !state.denyFiles($0.locations) }).isEmpty
                    }){k in Text(k.rawValue).tag(k)}
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:405)
                HStack(spacing:6){
                    Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                    TextField("作品、文件夹或工具",text:$browse.term).textFieldStyle(.plain)
                    if !term.isEmpty{Button{browse.term=""}label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")}
                }.padding(.horizontal,9).frame(height:25).background(.quaternary.opacity(0.65),in:RoundedRectangle(cornerRadius:7))
            }
            HStack(alignment:.top,spacing:10){
                ForEach(WorkChoice.allCases){choice in
                    category(choice,items.filter{$0.choice==choice})
                }
            }
            if shown.isEmpty{
                Spacer()
                VStack(spacing:9){
                    Image(systemName:"checkmark.shield").font(.title).foregroundStyle(ink)
                    Text(emptyMessage).font(.headline)
                    if focus != nil || !term.isEmpty || view != .all{
                        Button("查看全部作品"){browse.term="";browse.view = .all;reset()}.buttonStyle(.link)
                    }
                }.multilineTextAlignment(.center).frame(maxWidth:.infinity)
                Spacer()
            }else{
                ScrollViewReader{proxy in
                    AgentPreview(trailing:8){
                        ForEach(shown){g in
                            entry(g).id(g.id)
                            Divider().padding(.leading,40)
                        }
                    }
                    .onAppear{
                        if let target=browse.restored(in:shown){proxy.scrollTo(target.id,anchor:.top)}
                    }
                    .onChange(of:browse.expanded){_ in
                        if let target=browse.restored(in:shown){
                            withAnimation(.easeOut(duration:0.16)){proxy.scrollTo(target.id,anchor:.top)}
                        }
                    }
                }.id(view.rawValue+term+(focus?.rawValue ?? ""))
            }
            HStack(spacing:10){
                Text("\(shown.count) 组 · 占用 "+WorkStudy.space(shown.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}))
                    .monospacedDigit().foregroundStyle(.secondary)
                if report.limited || report.origin_limited==true || report.stale || !report.activity_known{
                    Text(report.stale ? "交付索引已过期":"仅部分覆盖").foregroundStyle(.orange)
                }else{Text("实际释放量需另核").foregroundStyle(.secondary)}
                Spacer(minLength:2)
                if report.packages==true && report.tracks_checked==true{
                    Label("已深入核对",systemImage:"checkmark.circle").foregroundStyle(ink)
                }else{
                    Button("深入核对…",action:compare)
                        .disabled(state.pausesUnattended)
                        .help("在本机比对交付 ZIP 与工作文件内容、H.264 与同目录 MP4 的视频数据。不会移动或删除。")
                }
            }.font(.callout).frame(minHeight:24)
        }
        .onChange(of:view){_ in reset()}
        .onChange(of:term){_ in browse.expanded=nil}
        .onAppear{
            if view == .delivered && !report.rows.contains(where:{$0.delivery>0}){browse.view = .local}
            browse.reconcile(groups)
        }
    }
    private var emptyMessage:String{
        if !term.isEmpty{return "没有找到匹配的作品"}
        if focus == .retire{return "没有符合整项清理条件的独立试验"}
        if focus == .final && report.packages != true{return "还没有核实完整副本，可深入核对交付包"}
        if view == .trials{return "暂时没找到可单独核对的旧文件"}
        if view == .ready{return "没有能单独复核的范围，原文件已保留"}
        if view == .delivered{return "目前没有核到同轮交付的作品"}
        return "当前条件下没有作品"
    }
    private func category(_ choice:WorkChoice,_ items:[TaskInventory.Group])->some View{
        let tint=palette(choice),selected=choice==focus
        let current=items.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}
        let done=items.flatMap(\.members).compactMap{$0.study?.handled_bytes}.reduce(Int64(0),GoalMath.add)
        let tally=current==0 && done>0 ? "已处理 "+WorkStudy.space(done):WorkStudy.space(current)
        return Button{browse.focus=selected ? nil:choice;browse.expanded=nil}label:{
            VStack(alignment:.leading,spacing:6){
                HStack(spacing:6){
                    Image(systemName:choice.icon).foregroundStyle(tint)
                    Text(choice.name).fontWeight(.medium)
                    Spacer()
                    Text("\(items.count) 组").foregroundStyle(.secondary).font(.callout)
                }
                Text(items.isEmpty ? "暂无":tally)
                    .font(.system(size:items.isEmpty || current==0 ? 14:19,weight:.semibold,design:.rounded))
                    .foregroundStyle(items.isEmpty ? Color.secondary:Color.primary)
                    .monospacedDigit().frame(height:23)
            }
            .padding(.horizontal,13).padding(.vertical,10).frame(maxWidth:.infinity,alignment:.leading)
            .background(tint.opacity(selected ? 0.15:0.067),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(tint.opacity(selected ? 0.78:0.16),lineWidth:selected ? 1.5:0.7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected:[]).help(selected ? "再点一次显示全部建议":"只看这类建议，不会处理文件")
    }
    private func entry(_ group:TaskInventory.Group)->some View{
        let expanded=browse.expanded==group.folderKeys
        let r=group.first
        let hint=group.members.compactMap{ report.trial($0) }.first?.label ?? message(r)
        let tint=palette(group.choice)
        return VStack(alignment:.leading,spacing:0){
            let amount=group.bytes==0 && r.study?.finished != nil ? "已处理":(showAll==nil ? "":"占用 ")+WorkStudy.space(group.bytes)
            AgentDisclosure(group.title,(r.origin ?? "本机")+"  ·  "+hint,amount:amount,open:expanded,
                icon:group.canPreview ? "doc.text.magnifyingglass":glyph(r),ink:tint,minimumHeight:54,badge:{
                    if group.members.count>1{Text("\(group.members.count) 个目录").reviewNote().fixedSize()}
                },extra:{
                    Text(group.canPreview ? "查看范围":showAll==nil ? group.choice.name:"查看线索")
                        .foregroundStyle(group.canPreview ? ink:Color.secondary).font(.callout)
                }){browse.expanded=expanded ? nil:group.folderKeys}.help(group.title+"\n"+hint)
            if expanded{
                VStack(alignment:.leading,spacing:11){
                    ForEach(group.members){member in
                        detail(member)
                        if member.id != group.members.last?.id{Divider()}
                    }
                    HStack{
                        if r.delivery>0{
                            Button("显示交付物"){reveal(r,true)}.buttonStyle(.link)
                            Text(TaskInventory.date(r.delivery)+" · \(r.results) 件").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("本轮保留"){keep(group)}.help("本轮保留整组工作目录和已知成果，同时暂停后台清理。可在目标模式里取消。")
                    }
                }.padding(13).background(.quaternary.opacity(0.47),in:RoundedRectangle(cornerRadius:10))
                    .padding(.bottom,10).padding(.leading,38)
            }
        }
    }
    private func message(_ r:TaskInventory.Row)->String{
        guard let s=r.study else{return r.details}
        if let m=s.media_proof,m.full+m.fragments>0{return "整轨匹配 \(m.full) 份，片段匹配 \(m.fragments) 份，保留原位"}
        if let sets=s.same_picture,!sets.isEmpty{return "\(sets.count) 组视频画面数据相同，音轨或时序可能不同"}
        if let n=s.related_movies{return "\(n) 支 MOV 与母版时间和大小接近，仍需核对"}
        return s.reason
    }
    private func glyph(_ row:TaskInventory.Row)->String{
        switch (row.output as NSString).pathExtension.lowercased(){
        case "mp4","mov","m4v","webm":return "film"
        case "html","htm":return "safari"
        case "png","jpg","webp":return "photo"
        case "zip":return "doc.zipper"
        default:return "folder"
        }
    }
    private func detail(_ row:TaskInventory.Row)->some View{
        VStack(alignment:.leading,spacing:6){
            if let trial=report.trial(row) {
                ReviewLabel(Text("\(trial.label) · 相关文件占 \(WorkStudy.space(trial.bytes)) · 目录共 \(trial.files) 项").fontWeight(.medium),
                    Text(trial.reason+" "+trial.cost).fixedSize(horizontal:false,vertical:true)).font(.callout).foregroundStyle(ink).padding(.vertical,4)
            }
            HStack{
                Text(row.name).fontWeight(.medium).textSelection(.enabled)
                Spacer()
                if row.canExplore && report.activity_known && !report.stale {
                    Button("查里面的文件"){explore(row)}.buttonStyle(.link).fixedSize().disabled(!CleanupInquiry.canRead(model))
                }
                Button("在访达显示"){reveal(row,false)}.buttonStyle(.link).fixedSize()
            }
            Text(row.folder).foregroundStyle(.secondary).textSelection(.enabled)
            if let s=row.study {
                if s.reason != message(row) || s.package==nil{Text(s.reason).fontWeight(.medium)}
                if let done=s.handled_bytes{Text("上次处理文件量 "+WorkStudy.space(done)+" · 不重复计入本轮").foregroundStyle(.secondary)}
                if let n=s.related_movies,let b=s.movie_bytes{Text("\(n) 支 MOV（"+WorkStudy.space(b)+"）与 MP4 母版大小和时间接近，可能有独立音轨或色彩信息。")}
                if let sets=s.same_picture,!sets.isEmpty{
                    Text("视频画面数据相同，未核实音轨和时序，保留各版本。")
                    ForEach(sets,id:\.self){names in
                        Text(names.joined(separator:"　·　")).reviewNote(.caption).textSelection(.enabled)
                    }
                }
                if let m=s.media_proof{
                    Text(m.text)
                    if m.full+m.fragments>0{Text("匹配结果只供核对，尚未确认可恢复和无引用。").foregroundStyle(.secondary)}
                }
                if let coverage=s.package{Text(coverage.text)}
                if !s.split.isEmpty{Text(s.split.map{$0.0+" "+WorkStudy.space($0.1)}.joined(separator:"　")).foregroundStyle(.secondary)}
                if let hint=s.guardText,!hint.isEmpty,row.delivery>0{Text(hint).foregroundStyle(.secondary)}
                if let modes=s.modes,!modes.isEmpty{
                    HStack{
                        ForEach(modes){mode in
                            Button(actionTitle(mode,s)){preview(row,mode)}.buttonStyle(.borderedProminent).controlSize(.regular)
                                .help("只读检查文件内容、依赖和占用，下一步可逐项查看，不会直接移动")
                        }
                    }.padding(.top,4)
                }
            }else{Text(row.breakdown)}
        }.font(.callout).fixedSize(horizontal:false,vertical:true)
    }
    private func actionTitle(_ choice:WorkChoice,_ s:WorkStudy)->String{
        switch choice{
        case .edit:return s.capture_review==true ? "核对旧测试截图…":"核对试片…"
        case .final:return s.package?.complete==true ? "核对验收副本…":"查看只留成果的范围…"
        case .retire:return "查看整项范围…"
        }
    }
}

struct WorkPreviewPane:View{
    let plan:WorkPreview
    let back,confirm:()->Void
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text(plan.folder).lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary).textSelection(.enabled)
            AgentPlan(total:plan.policy.name+" · \(plan.files) 个文件 · "+WorkStudy.space(plan.private)+" 独占",
                effect:plan.effect,boundary:"暂存不腾空间，可在胃里恢复。",keep:plan.keep,items:plan.portions,location:{part in
                    part.path.hasPrefix(plan.folder+"/") ? String(part.path.dropFirst(plan.folder.count+1)):part.path
                }){part in
                Text((part.files>1 ? "\(part.files) 个文件 · ":"")+WorkStudy.space(part.bytes)).monospacedDigit().reviewNote()
            }
            Divider()
            HStack{
                Spacer()
                Button("先保留",action:back).keyboardShortcut(.cancelAction)
                Button("暂存到胃里…",action:confirm).buttonStyle(.borderedProminent)
            }
        }
    }
}
