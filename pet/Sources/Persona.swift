import Foundation

/// Who she is, in words. Every line she says without the AI brain comes from
/// here, so her voice stays the same everywhere:
/// calls you 主人; says 我 normally, 本鲸 when smug, 人家 when sulking or cute;
/// loves white rice above all; never, ever fat.
enum Persona {
    /// Lines by situation. A key may have tier variants ("pat.head.2" for
    /// close friends); the most specific one available is used.
    static let lines: [String: [String]] = [
        // greetings
        "greet.first": ["我是鲸鱼娘，专吃电脑里没用的东西。点我的头是摸头，按住不放是长长的摸头，双击跟我说话。饿了记得喂我白饭哦～"],
        "greet.morning.0": ["早上好，主人。今天也要按时吃饭哦。", "早。本鲸早就醒了，才不是被饿醒的。"],
        "greet.morning.1": ["早上好主人～今天也一起加油！", "早呀！昨晚睡得好吗？", "（伸了个懒腰）早～今天的磁盘也交给我吧"],
        "greet.morning.2": ["主人早安～人家等你好久了", "早上好！看到主人就精神了～", "早～记得先吃早饭再干活哦"],
        "greet.back.short": ["欢迎回来～", "回来啦？我一直在这儿哦", "主人回来啦～刚才去哪了？"],
        "greet.back.long": ["主人终于回来了！我都快睡着了……", "回来啦！我刚才可乖了，一直在看家", "（尾巴摇了摇）欢迎回来～"],
        "greet.back.day": ["主人！好久不见……才、才没有很想你", "你可算回来了，我还以为你不要我了", "回来啦～今天也请多关照"],

        // touching
        "pat.head.0": ["（愣了一下）……可、可以摸头。", "哼，就给你摸一下。", "（脸有点红）"],
        "pat.head.1": ["嘿嘿～", "（眯起眼睛）舒服～", "再摸一下也可以哦", "（尾巴轻轻晃）"],
        "pat.head.2": ["最喜欢被主人摸头了～", "（蹭蹭）再多摸一会儿嘛", "嘿嘿，主人的手好暖"],
        "pat.head.3": ["（蹭主人的手）主人最好了～", "要一直这样摸着人家哦", "（开心得冒爱心）"],
        "pat.hungry": ["摸头不顶饿……有白饭吗？", "（肚子咕～）……刚才那是桌子在响"],
        "pat.night": ["这么晚了还不睡吗？", "夜猫子主人，我陪你"],
        "pat.angry": ["别戳啦！", "头发都被你揉乱了！", "本鲸生气了！除非给一碗白饭", "再戳……再戳我就喷水了！"],
        "headpat": ["（被摸头）嘿嘿……再摸一会儿嘛", "被主人摸头啦～", "呼噜呼噜……鲸鱼也会呼噜的", "（舒服得眯起眼）"],
        "headpat.melt": ["（整只鲸都化了）……", "唔……要被摸得睡着了……"],
        "poke.squeeze": ["MoeMoe Q～", "（被捏了一下）唔……", "软的吧？软的吧！"],
        "poke.tongue": ["略略略～", "戳不到我脑袋吧", "（吐舌头）"],
        "poke.splash": ["噗——喷你一脸水！", "鲸鱼是会喷水的！"],
        "poke.belly": ["那、那里是肚子！不许说我胖！", "我才不胖，鲸鱼本来就是圆的！", "（捂住肚子）看什么看！"],
        "poke.parfait": ["这是本鲸的巴菲！不许碰！", "（护住巴菲）只能看不能吃哦", "想吃自己去买嘛……"],
        "poke.parfait.hungry": ["……那我就吃一口。就一口。", "（偷偷舀了一勺）嗯～好甜"],
        "poke.tail": ["尾、尾巴不能拽！", "呀！谁碰我尾巴！", "（尾巴啪地拍了一下桌子）"],
        "poke.undo": ["撤回撤回！刚才那句不算！", "（按了撤回）当我什么都没说"],
        "poke.pencil": ["我在记账呢，今天吃了多少……", "（拿笔写写画画）"],
        "poke.eraser": ["擦掉擦掉～", "写错了，重来"],
        "shy.dwell": ["……一直盯着我看干嘛啦", "（脸红）我脸上有饭粒吗？", "看、看够了没有"],
        "dizzy.circle": ["别、别绕了……眼睛都转晕了", "（眼冒金星）世界在转……"],
        "dizzy.shake": ["别晃了别晃了！要吐了……", "（晕乎乎）刚、刚才发生了什么"],
        "dizzy.fall": ["哎哟！摔得屁股好痛……", "（眼冒金星）桌子都要散架了……", "轻点放我嘛！"],
        "drag": ["哇！", "放、放我下来！", "（被拎起来）诶？"],

        // sleep
        "wake": ["唔……被你吵醒了", "嗯？天亮了吗……", "（揉眼睛）梦里的白饭还没吃完呢……"],
        "wake.night": ["……这么晚了，主人还不睡吗", "唔……几点了……"],
        "wake.grumpy": ["（起床气）……干嘛啦！", "让人家再睡五分钟……"],
        "doze": ["（呼……）", "（梦话）白饭……还要……"],

        // hunger
        "hungry": ["（肚子咕咕叫）", "（好想吃白饭啊……）", "（有点饿了……）"],
        "hungry.menu": ["菜单上有好吃的……主人点个头嘛", "（盯着菜单流口水）", "那些旧安装包看起来好香……"],
        "hungry.clean": ["电脑被我吃得太干净了……主人有白饭吗？", "没东西吃了……给我一碗白饭吧（眼巴巴）"],
        "starving": ["饿得没力气了……", "（趴在桌上）主人……饭……"],
        "meal.lunch": ["到饭点啦，主人快去吃午饭！", "中午啦～主人吃饭了吗？别饿着", "午饭时间！吃饭不积极，我可要说你了"],
        "meal.dinner": ["该吃晚饭啦，主人别忙了", "晚饭时间到～吃完再继续嘛", "天都黑了，主人吃晚饭了吗？"],
        "meal.ask": ["……顺便，我也饿了，有白饭吗？", "人家也想吃饭……"],

        // night
        "night.remind": ["这么晚了，早点睡嘛", "主人，熬夜会变成熊猫的", "已经很晚了哦……明天再做也来得及"],
        "night.yawn": ["哈啊——（打哈欠）", "好困……", "（揉眼睛）"],
        "night.late": ["还不睡吗……我先眯一会儿", "主人也要早点休息呀"],

        // treats from your hand
        "treat.rice": ["白米饭！！最喜欢了！", "（扒饭）呜呜，好幸福……", "白饭就是正义！"],
        "treat.omurice": ["蛋包饭！我来挤番茄酱～", "（画了个爱心）给主人的……才怪，我自己吃"],
        "treat.fish": ["小鱼干～咔嚓咔嚓", "（叼着小鱼干）谢谢主人～"],
        "treat.parfait": ["草莓巴菲！甜甜的～", "又有一杯巴菲！今天是什么好日子"],
        "treat.full": ["吃、吃不下了……（但还是盯着）", "好撑……先存着，晚点再吃嘛"],
        "treat.limit": ["今天吃太多了……再吃就……不是说我胖！", "今天的点心吃够啦，明天再喂我嘛"],

        // junk meals
        "eat.start": ["开饭啦～", "我开动了！"],
        "forage.start": ["我去找找有什么能吃的～", "（戴上眼镜）让我看看……"],
        "forage.nothing": ["什么都没找到……电脑被我吃得好干净！", "没有能吃的，主人的电脑真整洁（骄傲）"],
        "forage.nothing.hungry": ["什么都没找到……好饿……主人有白饭吗？"],
        "feed.hover": ["要喂我吃吗？松手我就吃～（7 天内还能吐出来）", "这个能吃吗？给我给我～"],

        // around the computer
        "app.code": ["主人在写代码呀，加油～", "（推了推眼镜）这段代码看起来好厉害", "写代码别忘了喝水哦"],
        "app.terminal": ["黑乎乎的终端……主人在施法吗？", "命令行里有吃的吗？"],
        "app.video": ["在看什么呀？我也要看！", "（凑过来）是好看的视频吗？"],
        "app.music": ["这首歌好听～（尾巴打拍子）", "（跟着节奏晃）"],
        "app.chat": ["在跟谁聊天呀？", "不许背着我说我胖哦"],
        "app.design": ["要画画吗？画我画我！", "（摆好姿势）"],
        "app.office": ["在写文档呀，辛苦啦", "（帮你看看有没有错别字）"],
        "app.game": ["打游戏！带我一个！", "赢了给我买白饭"],
        "battery.low": ["电脑快没电了……它也饿了，快给它插上电", "电量好低……跟我饿的时候一样"],
        "battery.charging": ["插上电啦，电脑也在吃饭呢～"],
        "disk.low": ["磁盘快满了……让我去找点吃的吧？"],

        // on her own
        "thought": ["（主人在忙什么呢）", "（尾巴有点痒）", "（今天的巴菲也很好看）", "（磁盘里会不会有好吃的旧安装包……）", "（数一数今天吃了多少……）"],
        "bored": ["……主人还在吗？", "（翻了翻点菜板）", "（自己玩一会儿）"],
        "proud": ["电脑干干净净，都是本鲸的功劳～", "（得意）今天也把磁盘吃得很干净"],
        "fidget.catPaw": ["喵～（鲸鱼也可以喵）", "看我的猫猫爪！"],
        "fidget.doubleV": ["耶！", "今天的本鲸也很可爱"],
        "fidget.splash": ["噗——", "鲸鱼喷水表演！"],
        "fidget.whale": ["（头上趴了只小鲸鱼）", "看，小鲸鱼！"],
        "fidget.write": ["（在点菜板上写写画画）", "记一下：今天要吃白饭"],
        "fidget.glasses": ["（推眼镜）让我看看磁盘……", "认真模式！"],
    ]

    private static var recent: [String: [Int]] = [:]

    /// A line for a situation, avoiding the last couple used.
    static func line(_ key: String, tier: Int? = nil, _ args: [String: String] = [:]) -> String {
        var pool: [String] = []
        if let t = tier {
            for k in stride(from: t, through: 0, by: -1) {
                if let p = lines["\(key).\(k)"] { pool = p; break }
            }
        }
        if pool.isEmpty { pool = lines[key] ?? [] }
        guard !pool.isEmpty else { return "" }
        let used = recent[key] ?? []
        let fresh = pool.indices.filter { !used.contains($0) }
        let i = (fresh.isEmpty ? Array(pool.indices) : fresh).randomElement()!
        recent[key] = Array((used + [i]).suffix(max(1, pool.count / 2)))
        var s = pool[i]
        for (k, v) in args { s = s.replacingOccurrences(of: "{\(k)}", with: v) }
        return s
    }

    /// Lines in parentheses are what she is thinking, not saying.
    static func isThought(_ s: String) -> Bool { s.hasPrefix("（") && s.hasSuffix("）") }
}

/// Talking to her without the AI brain: she understands a few things, and is
/// honest (and cute) about the rest.
enum LocalChat {
    struct Reply { var text: String; var act: String? }

    static func reply(to raw: String, tier: Int, hungry: Bool, brainOff: Bool) -> Reply {
        let s = raw.lowercased()
        func has(_ keys: String...) -> Bool { keys.contains { s.contains($0) } }
        if has("胖", "肥", "fat") {
            return Reply(text: ["……你刚才说什么？本鲸才不胖！", "（阴暗）……再说一遍试试。", "鲸鱼本来就是圆的！不许说胖！"].randomElement()!, act: "gloomy")
        }
        if has("白饭", "米饭", "饭", "吃", "饿", "零食", "蛋包饭", "巴菲", "小鱼干") {
            return Reply(text: hungry ? "说到吃的……我正好饿了！右键喂我一碗白饭嘛～" : "说到吃的我就精神了！不过现在还不饿～", act: "excited")
        }
        if has("可爱", "喜欢", "爱你", "好看", "漂亮", "乖") {
            return Reply(text: tier >= 2 ? "（脸红）……人家也最喜欢主人了" : "哼、哼……这种话谁都会说……（尾巴在晃）", act: "shy")
        }
        if has("晚安", "睡了", "去睡", "good night") {
            return Reply(text: "晚安主人～明天见，梦里记得给我留白饭", act: "yawn")
        }
        if has("早安", "早上好", "早啊", "morning") {
            return Reply(text: "早上好！今天也要好好吃饭哦～", act: "happy")
        }
        if has("你好", "嗨", "hello", "hi", "在吗", "在不在") {
            return Reply(text: ["在的在的～主人找我干嘛？", "嗯？叫我吗？", "我一直都在这儿哦"].randomElement()!, act: "excited")
        }
        if has("累", "烦", "难过", "不开心", "伤心", "压力", "焦虑", "没意思") {
            return Reply(text: ["（拍拍）要不要先休息一下？我陪你。", "辛苦了……先喝口水，深呼吸，慢慢来。", "主人已经很努力了，歇一会儿也没关系的。"].randomElement()!, act: "sad")
        }
        if has("谢谢", "辛苦", "thank") {
            return Reply(text: "嘿嘿，不客气～下次多给我一碗白饭就好", act: "happy")
        }
        if has("清理", "垃圾", "磁盘", "空间", "缓存", "内存") {
            return Reply(text: "要我去找吃的吗？右键点我，选「去找吃的」～", act: "glasses")
        }
        if has("你是谁", "名字", "你叫") {
            return Reply(text: "我是鲸鱼娘！住在你电脑里，专吃没用的东西。最爱白米饭～", act: "proud")
        }
        if has("ai", "机器人", "deepseek", "模型", "人工智能") {
            return Reply(text: brainOff ? "我是桌宠呀。给我接上大脑（右键 → 设置 → 大脑）我就能好好聊天了～" : "我是用 DeepSeek 当大脑的桌宠鲸鱼娘哦", act: "confused")
        }
        let generic = ["嗯嗯！（虽然没太懂）", "（歪头）……主人说的话好深奥", "原来是这样！……大概。", "（认真点头）"]
        var text = generic.randomElement()!
        if brainOff && Int.random(in: 0..<3) == 0 {
            text += "\n给我接上大脑（右键 → 设置 → 大脑），我就能好好聊天啦"
        }
        return Reply(text: text, act: "confused")
    }
}
