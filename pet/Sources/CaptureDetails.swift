import AppKit
import SwiftUI

struct CaptureDetails:Decodable {
    let limited:Bool
    let groups:[Group]
    struct Group:Identifiable,Decodable{
        let folder,format,kind,source,status,reason:String
        let count,total,step,referenced,linked,days:Int
        let private_bytes:Int64
        let video_hint,read_only:Bool
        let newer:String?
        var id:String{folder}
        var title:String{folder.split(separator:"/").suffix(2).joined(separator:" / ")}
        var preview:Bool{format=="views" || format=="preview"}
        var label:String{
            if linked>0{return "\(linked) 张有链接"}
            if referenced>0{return "\(referenced) 张涉及剪辑"}
            if status=="incomplete"{return "录制中断"}
            if status=="missing"{return "缺帧待核"}
            if newer != nil{return "有新一组"}
            if format=="views"{return "场景对照"}
            if status=="sampled"{return "抽样记录"}
            if kind=="trial"{return "疑似试录"}
            if status=="complete"{return "编号完整"}
            return "证据有限"
        }
        var valid:Bool{
            func safe(_ path:String)->Bool{
                GoalUsageReport.Area.supported(path,child:true)
            }
            return read_only && ["take","record","play","views","preview"].contains(format) &&
                ["complete","missing","incomplete","unknown","sampled"].contains(status) &&
                safe(folder) && (newer.map{safe($0) && $0 != folder} ?? true) &&
                !reason.isEmpty && (1...10000).contains(count) && (0...10000).contains(total) &&
                (0...count).contains(referenced) && (0...count).contains(linked) && days>=0 && (0...(Int64(1)<<44)).contains(private_bytes)
        }
    }
    func checked()->Self? {
        guard groups.count<=512,Set(groups.map(\.folder)).count==groups.count,groups.allSatisfy(\.valid) else{return nil}
        let all=Set(groups.map(\.folder))
        guard groups.allSatisfy({$0.newer.map{all.contains($0)} ?? true}) else{return nil}
        return self
    }
}

struct CaptureList:View{
    let details:CaptureDetails
    let ink:Color
    @State private var filter=0
    @State private var search=""
    @State private var missing=false
    private var rows:[CaptureDetails.Group] {
        details.groups.filter{row in
            let hit=filter==0 || (filter==1 && !row.preview) || (filter==2 && row.preview) || (filter==3 && row.newer != nil)
            return hit && (search.isEmpty || row.folder.localizedCaseInsensitiveContains(search) || row.label.localizedCaseInsensitiveContains(search))
        }
    }
    private func reveal(_ p:String){
        missing = !VolumeInventory.reveal("Documents/"+p,area:"home",file:false)
    }
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            HStack{
                Picker("筛选",selection:$filter){
                    Text("全部").tag(0)
                    Text("录制帧").tag(1)
                    Text("测试图").tag(2)
                    Text("有新一组").tag(3)
                }.labelsHidden().pickerStyle(.segmented).frame(width:304)
                TextField("搜索任务、目录或状态",text:$search).textFieldStyle(.roundedBorder)
            }
            let shown=rows
            HStack(alignment:.firstTextBaseline){
                Text("\(shown.count) 组").font(.headline)
                Text("核实到 "+GoalMath.space(shown.reduce(Int64(0)){GoalMath.add($0,$1.private_bytes)})).monospacedDigit()
                Spacer()
                Label("仅查看",systemImage:"lock").foregroundStyle(ink)
            }
            ScrollView{
                LazyVStack(spacing:0){
                    if shown.isEmpty{Text("没有符合筛选条件的记录。").padding(.vertical,18)}
                    ForEach(shown){row in
                        HStack(alignment:.top,spacing:10){
                            DishArt(dish:row.preview ? .cake:.popcorn,size:36)
                            VStack(alignment:.leading,spacing:5){
                                HStack(alignment:.firstTextBaseline){
                                    Text(verbatim:row.title).fontWeight(.semibold).fixedSize(horizontal:false,vertical:true)
                                    Spacer(minLength:5)
                                    Text(row.label).foregroundStyle(ink).fixedSize()
                                    Text("\(row.count) 张").foregroundStyle(.secondary).fixedSize()
                                    if row.private_bytes>0{Text(GoalMath.space(row.private_bytes)).fixedSize()}
                                }.monospacedDigit()
                                Text(row.reason).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                                HStack{
                                    Button("定位这一组"){reveal(row.folder)}.buttonStyle(.link)
                                    if let newer=row.newer{Button("查看较新一组"){reveal(newer)}.buttonStyle(.link)}
                                    Spacer()
                                    Text("\(row.days) 天未改").foregroundStyle(.secondary)
                                }
                            }
                        }.padding(.vertical,10)
                        Divider()
                    }
                }.padding(.trailing,8)
            }.frame(height:min(340,max(170,(NSScreen.main?.visibleFrame.height ?? 760)-365)))
            if missing{Text("位置有变化，请重新核实。").foregroundStyle(.orange)}
            Text((details.limited ? "本次只查完一部分。":"")+"这里显示的是工作区内的占用，未计入可清理空间。编号完整只代表与记录相符，成片不能还原原帧。")
                .reviewExplanation()
        }
    }
}
