package forage

import (
	"path/filepath"
	"strings"
)

// Keep the display names in sync with FoodBindings.swift and Pantry.swift.
// Only this fixed vocabulary may reach the client. Filenames can influence
// classification, but can never become text in the response.
func assistLabels(v DiskItem) (string, string) {
	switch v.Group {
	case "web_cache":
		return "网页缓存", "鲸尾汽水冻"
	case "render_cache":
		return "渲染缓存", "方块布朗尼"
	case "sequence":
		return "工程帧序列", "焦糖爆米花"
	case "temporary":
		return "临时工作目录", "海湾便当"
	case "render", "proof":
		return "渲染与中间文件", "焦糖爆米花"
	case "cache":
		path := strings.ToLower(v.Path)
		if containsAny(path, "swift", "modulecache", "go-build", "clang", "shader", "metal", "cycles", "kernel") {
			return "编译缓存", "方块布朗尼"
		}
		if containsAny(path, "cache_data", "code cache", "gpucache", "http cache", "webkit", "chromium") {
			return "网页缓存", "鲸尾汽水冻"
		}
		return "应用缓存", "巧克力曲奇"
	}
	if v.Composition != nil {
		switch k := v.Composition.Main; k {
		case "网页代码缓存", "网页资源缓存", "应用网络数据":
			return k, "鲸尾汽水冻"
		case "安装与压缩文件", "未完成下载":
			return k, "黄油可颂"
		case "模型权重":
			return k, "三文鱼握寿司"
		case "开发环境与依赖":
			return k, "蜂蜜松饼"
		case "插件与运行组件":
			return k, "鲸湾拿铁"
		case "本地资源与数据块", "本地记录与离线内容":
			return k, "海湾便当"
		case "数据库与记录":
			return k, "三层三明治"
		case "图像与音视频":
			return k, "焦糖爆米花"
		}
	}
	switch k := v.Category; k {
	case "AI 模型", "模型数据块", "工程与模型", "代码与笔记本":
		return k, "三文鱼握寿司"
	case "视频", "渲染与中间文件":
		return k, "焦糖爆米花"
	case "文档", "数据与数据库", "二进制数据", "网页与交互作品":
		return k, "三层三明治"
	case "图片与设计":
		return k, "草莓蛋糕"
	case "音频":
		return k, "音符甜甜圈"
	case "压缩包", "未完成下载":
		return k, "黄油可颂"
	case "安装包", "镜像与虚拟磁盘":
		return k, "红豆鲷鱼烧"
	case "运行记录":
		return k, "抹茶卷"
	case "类型待确认":
		return k, "海苔饭团"
	case "其他大文件", "":
		if k == "" {
			k = "其他待核对项"
		}
		return k, assistFileDish(v.Path)
	default:
		return "类型待确认", "海苔饭团"
	}
}

// Some extensions have a food label but intentionally no large-file type.
func assistFileDish(path string) string {
	name := strings.ToLower(filepath.Base(path))
	switch name {
	case "cache", "caches":
		return "巧克力曲奇"
	case "node_modules", ".venv":
		return "蜂蜜松饼"
	}
	switch filepath.Ext(name) {
	case ".app":
		return "鲸湾拿铁"
	case ".xcodeproj", ".xcworkspace", ".sh", ".c", ".kt", ".vue", ".json", ".css", ".rb":
		return "三文鱼握寿司"
	case ".txt", ".md":
		return "三层三明治"
	case ".mid", ".midi":
		return "音符甜甜圈"
	case ".bmp":
		return "草莓蛋糕"
	case ".o", ".pcm", ".metallib", ".pyc", ".swiftmodule", ".class":
		return "方块布朗尼"
	case ".cache", ".tmp":
		return "巧克力曲奇"
	}
	return "海苔饭团"
}
