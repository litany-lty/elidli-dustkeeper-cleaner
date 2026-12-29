import SwiftUI

extension ForageMenu {
    func isRecent(at now: Date) -> Bool { (0..<300).contains(now.timeIntervalSince(scanned_at)) }
}

extension AppModel {
    /// Only offer a dish from the same list the user will see. A fresh empty
    /// scan is a good outcome. Give her a break instead of asking again.
    func mealPrompt(at now: Date = Date()) -> MealPrompt? {
        guard let menu, menu.isRecent(at: now) else { return .search }
        // The spoken scan summary also describes the largest matching item.
        let items = candidates.lazy.filter(FoodFilter.recommended.includes)
        guard let item = items.max(by: { $0.bytes < $1.bytes }) else { return nil }
        return .review(item.dish)
    }

    func hungerPrompt(at now: Date = Date()) -> MealPrompt? {
        guard canAct, let status, status.isHungry else { return nil }
        if let lastMeal = status.last_meal_at, (0..<300).contains(now.timeIntervalSince(lastMeal)) { return nil }
        return mealPrompt(at: now)
    }
}

extension EatResult {
    /// A mixed plate describes only recipes on the successful receipt.
    var taste: String {
        guard let first = eaten?.first?.dish else { return "" }
        if let second = eaten?.lazy.map(\.dish).first(where: { $0 != first }) {
            return first.name + "配" + second.name + "，本鲸的双拼！"
        }
        return first.name + "！" + first.reaction
    }
}

extension Candidate {
    var dish:WhaleDish { .file(kind, paths.first ?? "") }
}
extension StomachEntry {
    var dish:WhaleDish {
        let first = bites?.first
        return .file(kind,first?.orig ?? title,directory:first?.fingerprint?.is_dir == true)
    }
}
extension CareChoice {
    var dish:WhaleDish {
        if impact == "offline" {return .croissant}
        if isWeb && impact == "local" {return .cookie}
        return .file(kind,path)
    }
}
extension DiskItem {
    var dish:WhaleDish {
        if group == "render_cache" {return .brownie}
        switch composition?.main {
        case "网页代码缓存","网页资源缓存","应用网络数据":return .jelly
        case "安装与压缩文件","未完成下载":return .croissant
        case "模型权重":return .sushi
        case "开发环境与依赖":return .pancakes
        case "插件与运行组件":return .latte
        case "本地资源与数据块","本地记录与离线内容":return .bento
        case "数据库与记录":return .sandwich
        case "图像与音视频":return .popcorn
        default:break
        }
        if isFrame || isSequence {return .file("render_frames",path)}
        switch category {
        case "AI 模型","模型数据块","工程与模型","代码与笔记本":return .sushi
        case "视频","渲染与中间文件":return .popcorn
        case "数据与数据库":return .sandwich
        case "图片与设计":return .cake
        case "音频":return .donut
        case "压缩包","未完成下载":return .croissant
        case "类型待确认":return .onigiri
        default:return .file(group,path)
        }
    }
}

struct DishTitle:View {
    let dish:WhaleDish
    let title:String
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:8) {
                Text(dish.name).font(.system(size:12,weight:.semibold))
                    .foregroundStyle(scheme == .dark ? Color.mint:Color(red:0.025,green:0.38,blue:0.43))
                    .fixedSize()
                Text(verbatim:title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
            Text(verbatim:title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        }.help(title)
    }
}
