import SwiftUI
import AppKit
import ImageIO

/// Decoration only. Never infer safety, ownership, consent or space savings from food.
enum WhaleDish: Int, CaseIterable, Identifiable {
    case cookie, jelly, brownie, roll
    case twins, croissant, bento, taiyaki
    case cake, popcorn, donut, sandwich
    case pancakes, sushi, latte, onigiri
    case rice, omelette, fish, parfait
    var id: Int {rawValue}

    private var recipe: (String,String,String) {
        switch self {
        case .cookie: return ("巧克力曲奇","应用缓存","咔嚓，边上这一圈最酥。")
        case .jelly: return ("鲸尾汽水冻","网页缓存","晃一晃，里面有一小片海！")
        case .brownie: return ("方块布朗尼","编译缓存","一格一格掰开，巧克力好浓。")
        case .roll: return ("抹茶卷","日志与崩溃记录","最后一圈奶油，留给我！")
        case .twins: return ("双生马卡龙","重复文件","长得一样，也要留好原件。")
        case .croissant: return ("黄油可颂","压缩包","一层一层，酥皮快掉啦。")
        case .bento: return ("海湾便当","文件夹与临时目录","掀开盖子，每格都不一样。")
        case .taiyaki: return ("红豆鲷鱼烧","安装包与旧版本","从鱼头吃，还是从尾巴吃？")
        case .cake: return ("草莓蛋糕","图片与设计稿","尖尖上那颗草莓最甜。")
        case .popcorn: return ("焦糖爆米花","视频与渲染帧","啪！再来一颗。")
        case .donut: return ("音符甜甜圈","音频文件","糖霜粘到鼻尖了。")
        case .sandwich: return ("三层三明治","文档、网页与数据","面包夹着好多层馅儿。")
        case .pancakes: return ("蜂蜜松饼","项目依赖","叠高一点，再浇一勺蜂蜜。")
        case .sushi: return ("三文鱼握寿司","代码、工程与模型","一口刚刚好！")
        case .latte: return ("鲸湾拿铁","旧工具与应用","先闻闻香气，小心烫。")
        case .onigiri: return ("海苔饭团","其他文件","海苔还脆着呢。")
        case .rice: return ("白米饭","最爱","热腾腾的白米饭，最喜欢了。")
        case .omelette: return ("蛋包饭","插画","番茄酱再画一道波浪吧。")
        case .fish: return ("小鱼干","插画","烤得香喷喷的，尾巴都翘起来了。")
        case .parfait: return ("草莓巴菲","插画","先吃草莓，还是先吃奶油呢？")
        }
    }
    var name: String {recipe.0}
    var source: String {recipe.1}
    var reaction: String {recipe.2}

    // The catalog is a rehearsal. A real meal uses the receipt and its actual
    // outcome, never a hint that might misdescribe what happened to a file.
    var tastingHint:String {
        switch self {
        case .cookie:return "曲奇能再烤，先看应用还用不用。"
        case .jelly:return "汽水冻化了，网页可能要重新加载。"
        case .brownie:return "布朗尼能重烤，编译时先不碰。"
        case .roll:return "这卷有线索，排查故障时留着。"
        case .twins:return reaction
        case .croissant:return "层层酥皮里，可能藏着唯一的备份。"
        case .bento:return "便当要分格看，不能整盒吞！"
        case .taiyaki:return "这条鱼先留着，离线重装可能用到。"
        case .cake:return "我尝草莓，原图和设计稿你留好。"
        case .popcorn:return "爆米花可以吃，渲染帧可能是正片。"
        case .donut:return "甜甜圈归我，录音原轨要留好。"
        case .sandwich:return "夹心藏着数据，先确认有备份。"
        case .pancakes:return "松饼能重做，依赖未必能重新下载。"
        case .sushi:return "寿司一口，工程和模型先别动。"
        case .latte:return "拿铁凉了，旧版本也许还要用。"
        case .onigiri:return "不知道什么馅，先包好留着。"
        case .rice,.omelette,.fish,.parfait:return reaction
        }
    }
    /// The last row of the atlas is decorative artwork, not file recipes.
    static let recipes = allCases.prefix(while: { $0 != .rice })
    static func file(_ kind:String, _ path:String = "", directory:Bool = false) -> Self {
        // Only read metadata already available to the caller. A stable, original
        // path survives staging. Filenames never become model prompts.
        switch kind {
        case "duplicate": return .twins
        case "web_cache","web_observed","browser_payload": return .jelly
        case "swift_modules","go_build","clang_modules","metal","compile","build_cache": return .brownie
        case "logs","crash_dump": return .roll
        case "old_version","installer","apk_copy":return .taiyaki
        case "deps","gradle_copy":return .pancakes
        case "stale_checkout":return .sushi
        case "idle_tool":return .latte
        case "temp_dir","dated_dir","temporary","workspace":return .bento
        case "ai_report":return .sandwich
        case "partial_download":return .croissant
        case "sort_render","render_frames","sequence","frames","proof","frame":return .popcorn
        default:break
        }
        let lower = path.lowercased()
        let leaf = (lower as NSString).lastPathComponent
        if ["cache","disk_cache","home_cache","rebuilt_cache","tool_cache"].contains(kind)
            || (kind == "fed" && directory && lower.contains("/library/caches/")) {
            if ["swift","modulecache","go-build","clang","shader","metal","cycles","kernel"].contains(where:{lower.contains($0)}) {return .brownie}
            if ["cache_data","code cache","gpucache","http cache","webkit","chromium"].contains(where:{lower.contains($0)}) {return .jelly}
            return .cookie
        }
        switch (leaf as NSString).pathExtension {
        case "iso","vmdk","qcow2","vdi","vhdx","img","sparseimage","dmg","pkg","apk","xip","msi","exe","ipa","deb":return .taiyaki
        case "app":return .latte
        case "xcodeproj","xcworkspace":return .sushi
        default:break
        }
        if leaf == "node_modules" || leaf == ".venv" {return .pancakes}
        if directory || path.hasSuffix("/") {return .bento}
        switch (leaf as NSString).pathExtension {
        case "crdownload","download","part","partial","zip","tar","gz","rar","7z","tgz","zst","bz2","xz","lz4":return .croissant
        case "png","jpg","jpeg","heic","webp","gif","psd","ai","svg","tif","tiff","bmp","avif","dng","exr","raw","sketch","fig","cr3":return .cake
        case "mp4","mov","mkv","webm","m4v","avi","mxf","flv","ts","h264","h265","hevc","264","av1","m2ts","mjpeg","rgba","dpx","bgeo","abc":return .popcorn
        case "mp3","flac","wav","caf","m4a","aiff","aac","mid","midi","ogg","opus":return .donut
        case "txt","md","rtf","xlsx","xls","doc","docx","pdf","ppt","pptx","pages","numbers","epub","csv","html","htm","mhtml","webarchive","npz","npy","h5","mat","hdf5","db","sqlite","sqlite3","bin","dat","key","arrow","sql","parquet","jsonl":return .sandwich
        case "swift","sh","go","py","c","cpp","rs","java","kt","js","tsx","vue","json","css","rb","prproj","blend","blend1","aep","safetensors","gguf","onnx","pth","ckpt","pt","fbx","obj","glb","stl","usdz","c4d","mesh","ply","gltf","usda","usdc","usd","ggml","mlmodel":return .sushi
        case "log","crash","ips","dmp":return .roll
        case "o","pcm","metallib","pyc","swiftmodule","class":return .brownie
        case "cache","tmp":return .cookie
        default:break
        }
        if leaf == "cache" || leaf == "caches" {return .cookie}
        return .onigiri
    }

    static func preview(_ urls:[URL]) -> [Self] {
        urls.prefix(5).map { file("fed",$0.path,directory:$0.hasDirectoryPath) }
    }

    // Padded, hand-measured rectangles in the original transparent atlas.
    // Only the immutable image tiles are cached, never file or user metadata.
    private static let boxes: [[Int]] = [
        [7,43,271,280],[281,14,551,282],[565,45,824,286],[833,36,1116,291],
        [1,319,273,553],[279,306,554,554],[555,307,834,551],[836,305,1121,549],
        [8,562,268,848],[286,565,541,843],[553,580,834,830],[837,561,1116,844],
        [6,859,270,1107],[272,873,554,1090],[556,830,840,1103],[841,858,1114,1102],
        [2,1126,269,1387],[269,1149,574,1377],[557,1131,855,1375],[855,1103,1093,1396]
    ]
    static func tiles(at url:URL) -> [CGImage] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
              let sheet = CGImageSourceCreateImageAtIndex(src,0,nil),
              sheet.width == 1122 && sheet.height == 1402, boxes.count == allCases.count else {return []}
        let tiles = allCases.compactMap { dish -> CGImage? in
            let b = boxes[dish.rawValue]
            let w = b[2]-b[0], h = b[3]-b[1]
            guard let tile = sheet.cropping(to:CGRect(x:b[0],y:b[1],width:w,height:h)) else {return nil}
            // The fish nose sits below the rim of the adjacent plate. Clip
            // along the transparent channel, in atlas coordinates, once.
            guard dish == .omelette || dish == .fish else {return tile}
            guard let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
            let outside = dish == .fish ? b[2] : b[0]
            let edge = [(outside,b[1]),(573,b[1]),(573,1277),(563,1296),(556,1307),(556,b[3]),(outside,b[3])]
            c.addLines(between:edge.map{CGPoint(x:$0.0-b[0],y:b[3]-$0.1)})
            c.closePath()
            c.clip()
            c.draw(tile,in:CGRect(x:0,y:0,width:w,height:h))
            return c.makeImage()
        }
        return tiles.count == boxes.count ? tiles : []
    }
    private static let atlas: [CGImage] = {
        guard let u=Bundle.main.url(forResource:"menu",withExtension:"png",subdirectory:"pantry") else {return []}
        return tiles(at:u)
    }()
    var art: CGImage? { Self.atlas.indices.contains(rawValue) ? Self.atlas[rawValue] : nil }
}

enum MealPrompt: Equatable {
    case search
    case review(WhaleDish)

    var title: String { self == .search ? "找吃的" : "看菜单" }
    var dish: WhaleDish {
        if case let .review(dish) = self { return dish }
        return .rice
    }
}

struct DishArt: View {
    let dish:WhaleDish
    let size:CGFloat
    var body: some View {
        Group {
            if let tile=dish.art {
                Image(decorative:tile,scale:2).resizable().interpolation(.high).scaledToFit()
            } else {Image(systemName:"fork.knife").font(.title3)}
        }.frame(width:size,height:size).accessibilityLabel(dish.name)
    }
}

/// A small china dish. The file controls keep their own independent state.
struct FoodPlate:View {
    let dish:WhaleDish
    var size:CGFloat = 48
    var selected=false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @State private var hovering=false
    private var accent:Color {scheme == .dark ? .mint : Color(red:0.01,green:0.43,blue:0.52)}
    var body: some View {
        ZStack {
            Ellipse().fill(accent.opacity(selected ? 0.25:0.09))
                .overlay(Ellipse().strokeBorder(accent.opacity(selected ? 0.70:0.16),lineWidth:selected ? 1.5:1))
                .frame(width:size,height:size*0.37).offset(y:size*0.27)
            DishArt(dish:dish,size:size*0.86)
                .shadow(color:.black.opacity(0.13),radius:size*0.035,y:size*0.04)
                .offset(y:reduced ? 0 : (hovering || selected ? -size*0.08:0))
                .rotationEffect(.degrees(hovering && !reduced ? -6:0))
        }.frame(width:size,height:size)
            .animation(reduced ? nil:.spring(response:0.28,dampingFraction:0.64),value:hovering || selected)
            .onHover { hovering=$0 }
            .help(dish.name+" · "+dish.source)
            .accessibilityElement(children:.ignore).accessibilityLabel(dish.name)
    }
}

struct ServingTray: View {
    let dishes:[WhaleDish]
    var body: some View {
        HStack(spacing:-4) {
            ForEach(Array(dishes.prefix(5).enumerated()),id:\.offset) { _,dish in
                DishArt(dish:dish,size:27).shadow(color:.black.opacity(0.16),radius:1,y:1)
            }
        }.accessibilityElement(children:.ignore)
            .accessibilityLabel(dishes.prefix(5).map(\.name).joined(separator:"、"))
            .help(dishes.prefix(5).map(\.name).joined(separator:"、"))
    }
}
