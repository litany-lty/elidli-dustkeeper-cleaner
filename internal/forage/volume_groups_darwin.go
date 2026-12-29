package forage

import (
	"path/filepath"
	"strings"
)

// Keys deliberately stop above private files. For example, session data is
// reduced to the tool's history folder, never a user, conversation or filename.
// These routes describe what should be investigated, not what may be removed.
type volumeKey struct{ area, folder, kind string }

func volumeIgnore(name string) bool {
	n := strings.ToLower(name)
	switch n {
	case ".dustkeeper", ".dustkeeper-pet", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config", ".password-store", ".trash",
		"keychains", "keychain", "keys", "auth", "authtokens", "oauth", "credentials", "secrets", "tokens", "cookies", "accounts", "identityservices", "passwords", "security", "session storage", "protectedcloudstorage", "addressbook", "autofill",
		"cloudstorage", "mobile documents", "icloud drive", "fileprovider", "dropbox", "onedrive", "google drive", "googledrive", "mail", "messages", "photos library.photoslibrary",
		"application-local.yml", "login data", "web data", "local state", "auth.json", "credentials.json", "keychain-db", ".netrc", ".npmrc", ".git-credentials", ".pypirc":
		return true
	}
	return strings.HasPrefix(n, ".env") || strings.HasPrefix(n, "onedrive - ") || hasAnySuffix(n, ".keychain-db", ".photoslibrary", ".musiclibrary", ".tvlibrary", ".imovielibrary", ".fcpbundle", ".keychain", ".p12", ".pem", ".key")
}
func volumeSkipFolder(rel string) bool {
	n := strings.ToLower(rel)
	if hasAnyPrefix(n, "library/application support/com.apple.", "library/caches/com.apple.", "library/com.apple.") {
		return true
	}
	switch n {
	case "music", "pictures", "desktop", "movies/tv", "movies/itunes", "library/photos", "library/applemedia", "library/suggestions", "library/personalization", "library/webkit", "library/intelligenceplatform", "library/safari technology preview", "library/application support/fileprovider", "library/application support/callhistorydb", "library/application support/callhistorytransactions", "library/application support/knowledge", "library/application support/icloud", "library/application support/facetime", "library/application support/cloudkit", "library/application support/homekit":
		return true
	case "library/mail", "library/messages", "library/addressbook", "library/assistant", "library/safari", "library/group containers", "library/daemon containers", "library/containers", "library/homekit", "library/metadata", "library/personalizationportrait", "library/calendars", "library/reminders", "library/biome", "library/identityservices", "library/cookies", "library/accounts", "library/application support/com.apple.tcc", "library/application support/addressbook", "library/application support/clouddocs", "library/application support/mobilesync":
		return true
	}
	return false
}
func volumeSub(parent volumeKey, rel, name string, level int) volumeKey {
	if parent.area == "shared" {
		if rel == "Applications" || rel == "Library" || rel == "opt" {
			return volumeKey{"shared", rel, "system"}
		}
		if level == 2 && (parent.folder == "Applications" || parent.folder == "Library" || parent.folder == "opt") {
			return volumeKey{"shared", rel, "system"}
		}
		if level == 3 && (parent.folder == "Library/Application Support" || parent.folder == "Library/Audio") {
			return volumeKey{"shared", rel, "system"}
		}
		return parent
	}
	k := func(kind string) volumeKey { return volumeKey{"home", rel, kind} }
	n := strings.ToLower(name)
	if level == 1 {
		switch n {
		case ".codex", ".gemini", ".workbuddy", ".minimax", ".opencode", ".claude", ".hermes", ".cursor", ".vscode", ".serena":
			return k("data")
		case ".cache", ".gradle", ".npm", ".m2", ".cargo", ".bun":
			return k("cache")
		case "applications", ".nvm", ".rustup", ".sdkman", ".pyenv", ".volta", "go", ".local":
			return k("software")
		case "documents", "workspace", "workbuddy", "ideaprojects", "developer", "development", "projects", "code", "repos", "src":
			return k("project")
		case "library":
			return k("data")
		case "downloads":
			return k("downloads")
		default:
			return k("personal")
		}
	}
	if level == 2 {
		root := strings.ToLower(parent.folder)
		switch root {
		case ".codex":
			switch n {
			case "visualizations":
				return k("scratch")
			case "sessions", "archived_sessions":
				return k("history")
			case "generated_images":
				return k("deliveries")
			}
			return parent
		case ".serena":
			if n == "language_servers" {
				return k("software")
			}
		case ".workbuddy":
			if n == "workspace" {
				return k("scratch")
			}
		case ".gemini", ".minimax", ".local", ".hermes":
			return k(parent.kind)
		case ".gradle", ".cache", ".npm", ".m2", ".cargo", ".bun":
			switch n {
			case "caches", "cache", "_cacache", "_npx", "pip", "uv", "go-build", "downloads", "registry":
				return k("cache")
			}
			return k("tool")
		case "library":
			switch n {
			case "caches":
				return k("cache")
			case "developer", "android", "audio":
				return k("software")
			case "logs":
				return k("history")
			}
			return k("data")
		case "applications":
			return k("software")
		case "movies", "downloads", "desktop":
			return k(parent.kind)
		default:
			if parent.kind == "project" {
				return k("project")
			}
		}
	}
	if parent.kind == "scratch" || parent.kind == "derived" || parent.kind == "delivery" || parent.kind == "deliveries" || parent.kind == "history" || parent.kind == "parts" || parent.kind == "update" || parent.kind == "deps" || parent.kind == "package" {
		return parent
	}
	if level == 3 {
		switch strings.ToLower(filepath.Dir(rel)) {
		case "library/caches":
			if strings.HasSuffix(n, "-updater") || strings.HasSuffix(n, ".bundlemigration") {
				return k("update")
			}
			return k("cache")
		case "library/application support":
			return k("data")
		case "library/developer", "library/android", "library/audio":
			return k("software")
		case ".local/share":
			return k("tool")
		case "documents/chatgpt", "documents/codex":
			return k("project")
		}
		if strings.HasPrefix(rel, ".gemini/") || strings.HasPrefix(rel, ".minimax/") {
			switch n {
			case "brain", "scratch", "spaces":
				return k("scratch")
			case "conversations":
				return k("history")
			}
		}
	}
	if level == 4 && strings.HasPrefix(rel, "Library/Application Support/") {
		switch n {
		case "snapshots", "backups", "backup", "history", "local history":
			return k("history")
		case "update", "updates", "updater", "googleupdater":
			return k("update")
		case "projects", "workspace", "models":
			return k("data")
		}
		if strings.EqualFold(filepath.Dir(rel), "Library/Application Support/JetBrains") {
			return k("plugins")
		}
	}
	if level == 4 && strings.HasPrefix(rel, "Documents/Codex/") {
		return k("project")
	}
	if parent.kind == "tool" && level == 4 && strings.HasPrefix(rel, ".local/share/") {
		switch n {
		case "editors", "toolchains", "language_servers", "dotnet", "runtimes", "versions":
			return k("software")
		}
	}
	// Never alias the whole IDE cache or build tree to replaceable data.
	// Keep local history, helpers and packaged releases out of this split.
	if level == 5 && parent.kind == "cache" && strings.EqualFold(parent.folder, "Library/Caches/JetBrains") {
		switch n {
		case "index", "caches", "jcef_cache", "semantic-search":
			return k("derived")
		case "localhistory", "local history", "history", "snapshots":
			return k("history")
		case "plugins", "acp-agents", "full-line":
			return k("tool")
		}
	}
	if strings.EqualFold(parent.folder, ".gradle/caches") && level == 4 {
		switch n {
		case "transforms", "generated-gradle-jars", "javacompile", "kotlin-dsl":
			return k("derived")
		}
	}
	if parent.kind == "cache" && strings.EqualFold(filepath.Base(parent.folder), ".cache") && filepath.Dir(rel) == parent.folder && (n == "snapshots" || n == "backups") {
		return k("history")
	}
	if parent.kind == "build" && strings.EqualFold(filepath.Base(parent.folder), "target") && filepath.Dir(filepath.Dir(rel)) == parent.folder {
		profile := filepath.Base(filepath.Dir(rel))
		if (profile == "debug" || profile == "release") && (n == "incremental" || n == "deps" || n == "build") {
			return k("derived")
		}
	}
	if n == "data" && strings.EqualFold(filepath.Base(filepath.Dir(rel)), "pcdn_ng") && parent.kind == "project" {
		return k("parts")
	}
	if parent.kind == "software" && ((level == 4 && filepath.Dir(rel) == ".nvm/versions/node" && volumeNodeVersion.MatchString(name)) || (level == 3 && filepath.Dir(rel) == ".rustup/toolchains")) {
		return k("software")
	}
	if parent.kind == "data" && !strings.HasPrefix(rel, ".hermes/") || parent.kind == "software" || parent.kind == "personal" || parent.kind == "plugins" || parent.kind == "cache" || parent.kind == "downloads" {
		return parent
	}
	if (hasAnySuffix(n, ".app", ".app.bak", ".app.previous")) && parent.kind != "build" {
		return parent
	}
	if parent.kind == "work" && filepath.Dir(rel) == parent.folder && strings.EqualFold(filepath.Base(parent.folder), "work") {
		return k("work")
	}
	if parent.kind == "work" || parent.kind == "build" || parent.kind == "frames" {
		return parent
	}
	if level > 8 {
		return parent
	}
	switch n {
	case ".docusaurus":
		return k("build")
	case "node_modules":
		return k("deps")
	case "work":
		return k("work")
	case "target", "build", "deriveddata", ".build", ".gradle", "intermediates", "builds":
		return k("build")
	case "renders", "render", "frames", "rushes":
		return k("frames")
	case ".cache", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache":
		return k("cache")
	case "outputs", "deliverables", "exports", "交付", "成片", "dist", "mobile-updates", "releases":
		return k("delivery")
	case "backups", "backup", "archives", "archive", "snapshots":
		return k("history")
	case ".git", ".svn", ".hg":
		return k("history")
	}
	if strings.HasSuffix(n, "-backups") {
		return k("history")
	}
	if strings.HasPrefix(rel, "Documents/ChatGPT/") && level == 4 {
		return k("project")
	}
	return parent
}
func volumeFormat(name string) string {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".mov", ".mp4", ".webm", ".mkv", ".m4v", ".h264", ".wav", ".flac", ".mp3", ".aac", ".f32le":
		return "media"
	case ".png", ".jpg", ".jpeg", ".heic", ".exr", ".webp", ".tiff", ".tga", ".gif":
		return "image"
	case ".blend", ".blend1", ".glb", ".usd", ".prproj", ".gltf", ".psd", ".fbx", ".obj":
		return "source"
	case ".gguf", ".ckpt", ".pt", ".safetensors", ".onnx", ".ort", ".npz", ".npy", ".pth":
		return "model"
	case ".apk", ".dmg", ".pkg", ".aab", ".ipa", ".msi":
		return "installer"
	case ".zip", ".gz", ".tar", ".tgz", ".7z", ".rar", ".zst", ".xz":
		return "archive"
	case ".sqlite3", ".sqlite", ".db", ".ibd", ".sql", ".wal":
		return "database"
	case ".img", ".vdi", ".qcow2", ".raw", ".vmdk", ".sparseimage":
		return "disk"
	case ".jar", ".aar", ".so", ".o", ".dylib", ".a", ".pcm", ".swiftmodule":
		return "compiled"
	case ".pack":
		return "pack"
	}
	return "other"
}
