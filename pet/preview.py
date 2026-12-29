"""Build a source-only snapshot of the pet without walking the developer's home or Git tree."""
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
import hashlib
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
NAME = "DustkeeperPet-1.0-preview.1"
FILES = """
LICENSE go.mod go.sum
pet/README.md pet/OPEN_SOURCE.md pet/Info.plist pet/build.sh pet/verify.sh
pet/distribution.sh pet/voice.sha256 pet/preview.py pet/GO-LICENSES.txt
pet/brain/soul.md pet/brain/pet-brain.ts pet/Tests/Archive/main.swift pet/Tests/main.swift pet/Tests/Editing/main.swift
pet/RESOURCES.md pet/resource_provider.py pet/Tests/test_resource_provider.py pet/Tests/CloseoutChecks.swift pet/Tests/CloseoutPreview.swift pet/Tests/LegacySurveyChecks.swift AGENTS.md pet/Tests/AgentChecks.swift pet/Tests/GrowthSelectionChecks.swift pet/Tests/ResourceAdviceChecks.swift pet/whale_task.py pet/Tests/test_task_host.py cmd/whale-task/broker.go cmd/whale-task/broker_test.go cmd/whale-task/broker_grants_test.go cmd/whale-task/main.go cmd/whale-task/tool.go cmd/whale-task/worker.go
pet/TASKS.md pet/GitHubLogin.command pet/task_links.py pet/task_bridge.mjs pet/Tests/test_task_links.py pet/Tests/test_task_bridge.mjs
pet/Sources/ASR-Bridging.h pet/assets/LICENSE.md pet/assets/pantry/menu.png
pet/assets/icons/menubar.png pet/assets/icons/menubar@2x.png pet/assets/icons/AppIcon.icns
""".split()
PROBES = {"classify.go","flags_darwin.go","flags_other.go","probe.go","probe_linux.go","probe_other.go"}
SECRET = re.compile(rb"(?i)(?:(?<![a-z0-9.])/Users/(?!test/)[a-z0-9._-]|/private/var/folders/[a-z0-9_]{2}/|-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY|(?:sk-|ghp_)[a-z0-9_-]{24,})")


def members():
    paths = [ROOT / f for f in FILES]
    for lib in ("whale-girl", "whale-girl-q"):
        base = ROOT / "pet/assets" / lib
        paths.extend([base / "manifest.json", base / "CREDITS.md"])
        paths.extend(base.glob("*.png"))
    paths.extend((ROOT / "pet/Sources").glob("*.swift"))
    for pkg in ("cmd/dustkeeper-pet", "internal/forage", "internal/assess", "internal/domain",
                "internal/fsops", "internal/strictjson", "internal/errs"):
        for path in (ROOT / pkg).glob("*.go"):
            if pkg == "internal/assess" and path.name not in PROBES:
                continue
            if pkg not in ("cmd/dustkeeper-pet", "internal/forage") and path.name.endswith("_test.go"):
                continue
            paths.append(path)
    for path in sorted(paths):
        name = path.relative_to(ROOT).as_posix()
        if not path.is_file() or path.resolve() != path or path.name.startswith("."):
            raise ValueError(name)
        data = path.read_bytes()
        if path.suffix not in (".png", ".icns") and SECRET.search(data):
            raise ValueError("Check for local content before packing " + name)
        if name == "go.mod":
            data = b"\n".join(x for x in data.split(b"\n") if b"go-sqlite3" not in x).replace(b" // indirect", b"")
        if name == "go.sum":
            data = b"\n".join(x for x in data.split(b"\n") if b"go-sqlite3" not in x)
        yield name, data


def main():
    target = Path(sys.argv[1]) if len(sys.argv) == 2 else ROOT / "pet/build" / (NAME + "-source.zip")
    if len(sys.argv) > 2 or target.suffix != ".zip":
        raise SystemExit("python3 pet/preview.py [output.zip]")
    files = dict(members())
    files["README.md"] = """# 鲸鱼娘 · 1.0 预览版

macOS 13 或更高版本。先读 [使用与构建](pet/README.md) 和 [发布检查](pet/OPEN_SOURCE.md)。
运行 `bash pet/verify.sh` 验证，再运行 `bash pet/build.sh`。
只演示时使用 `pet/build/DustkeeperPet.app/Contents/MacOS/DustkeeperPet --demo`。
演示只使用模拟数据，不启动清理引擎。

源码可见。代码采用 [MIT + NO CLAUDE 1.0](LICENSE)，[角色与素材](pet/assets/LICENSE.md) 单独授权。
""".encode()
    files["SHA256SUMS"] = "".join(hashlib.sha256(v).hexdigest() + "  " + k + "\n"
                                  for k, v in sorted(files.items())).encode()
    target.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(target, mode="x", compression=ZIP_DEFLATED) as archive:
        for name, data in sorted(files.items()):
            info = ZipInfo(NAME + "/" + name)
            info.create_system = 3
            info.external_attr = (0o100755 if name.endswith(".sh") else 0o100644) << 16
            archive.writestr(info, data, compress_type=ZIP_DEFLATED, compresslevel=6)
    print(len(files), "files", hashlib.sha256(target.read_bytes()).hexdigest(), target.name)


if __name__ == "__main__":
    main()
