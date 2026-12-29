#!/usr/bin/env python3
"""Pack a local Codex handoff. The input must contain task facts, never transcripts.

Default: write an opaque index to stdout. With --install only, create the
private local index. Updating a previously produced index requires --replace.
The app never runs this program. No model, credentials, network or cleanup API.
"""
import argparse
import hashlib
import json
import os
import re
import secrets
import stat
import sys
import time
import unicodedata
from pathlib import Path

INDEX = "task-links-v1.json"
UUID = re.compile(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}")
LOG = re.compile(r"rollout-[0-9T:-]+-([a-f0-9-]{36})\.jsonl(?:\.zst)?")
M = 1024 * 1024


def require(test):
    if not test:
        raise ValueError("invalid handoff")


def distinct(fields):
    data = dict(fields)
    require(len(data) == len(fields))
    return data


def safe_component(name):
    low = name.casefold()
    return (bool(name) and not name.startswith(".") and name == name.strip()
            and not any(unicodedata.category(c) in ("Cf", "Cc") or c in "/:\\" for c in name)
            and len(name.encode()) <= 768
            and low not in ("accounts", "auth", "sessions", "credentials", "tokens", "antigravity",
                            "secrets", "keychains", "backups", "dropbox", "onedrive", "icloud drive")
            and not low.startswith(("application-local.", "password", "secret.", "credential"))
            and not low.endswith((".pem", ".key", ".p12", ".keychain", ".keychain-db", ".icloud")))


def marked(s):
    return ":".join(str(n) for n in (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns))


def local(path, home, folder):
    # Only stat components under our own local home. No file bodies.
    at = home
    for part in path.relative_to(home).parts:
        at = at / part
        s = at.lstat()
        require(s.st_dev == home.stat().st_dev and s.st_uid == os.getuid()
                and not stat.S_ISLNK(s.st_mode) and not s.st_flags & 0x40000000)
        if at != path or folder:
            require(stat.S_ISDIR(s.st_mode))
        else:
            require(stat.S_ISREG(s.st_mode) and s.st_nlink == 1 and s.st_size > 0)
    return s


def log_marks(home, wanted):
    # Use file metadata to discover new activity. Never open a session.
    d = home / ".codex"
    found = {}
    seen = 0
    def visit(path, depth):
        nonlocal seen
        try:
            local(path, home, True)
            with os.scandir(path) as stream:
                for item in stream:
                    seen += 1
                    require(seen <= 100000)
                    if depth:
                        if re.fullmatch("[0-9]{4}" if depth == 3 else "[0-9]{2}", item.name):
                            visit(path / item.name, depth - 1)
                        continue
                    m = LOG.fullmatch(item.name)
                    if not m or m[1] not in wanted:
                        continue
                    try:
                        s = local(path / item.name, home, False)
                        found[m[1]] = None if m[1] in found else s
                    except (OSError, ValueError):
                        found[m[1]] = None
        except OSError:
            return
    for name, depth in (("sessions", 3), ("archived_sessions", 0)):
        visit(d / name, depth)
    return found


def pack(data, home, now):
    require(isinstance(data, dict) and set(data) == {"observed", "partial", "threads"})
    when = data["observed"]
    require(type(when) is int and now - 86400 <= when <= now and type(data["partial"]) is bool)
    threads = data["threads"]
    require(isinstance(threads, list) and 0 < len(threads) <= 1024)
    ids = {t["key"] for t in threads}
    require(len(ids) == len(threads) and all(UUID.fullmatch(x) for x in ids))
    salt = secrets.token_hex(16)

    def token(kind, value):
        p = unicodedata.normalize("NFC", value)
        return hashlib.sha256((salt + "\0" + kind + "\0" + p).encode()).hexdigest()

    index = dict(version=1, at=when, salt=salt, partial=data["partial"], threads=[])
    logs = log_marks(home, ids)
    count = 0
    for t in threads:
        require(set(t) - {"scratch"} == {"key", "wd", "live", "incomplete", "turns"})
        k, base = t["key"], t["wd"]
        parts = base.split("/")
        ok_base = (parts[0] == "Documents" and len(parts) in (2, 3, 4) and
                   all(safe_component(p) for p in parts) and
                   ((len(parts) == 4 and parts[1] == "Codex") or
                    (len(parts) == 3 and parts[1] == "ChatGPT") or
                    (len(parts) == 2 and parts[1] not in ("ChatGPT", "Codex"))))
        require(isinstance(t["turns"], list) and type(t["incomplete"]) is bool)
        require(t["live"] in ("busy", "ended", "stopped", "unknown"))
        log = logs.get(k)
        current = log and log.st_mtime_ns // 10**9 <= when
        row = dict(key=token("thread", k), base=token("base", base) if ok_base else "",
                   mark=token("mark", marked(log)) if current else "",
                   state=t["live"], partial=t["incomplete"], events=[])
        if "scratch" in t:
            status = t["scratch"]
            require(set(status) == {"end", "linked", "final"} and type(status["end"]) is int
                    and 0 <= status["end"] <= when and type(status["linked"]) is bool
                    and type(status["final"]) is bool)
            row["scratch"] = status
        for r in t["turns"]:
            count += 1
            require(count <= 12000 and set(r) - {"pins"} == {"start", "end", "state", "partial", "work", "cited", "outputs"})
            beg, end = r["start"], r["end"]
            require(type(beg) is int and type(end) is int and 0 < beg <= end <= when)
            require(r["state"] in ("delivery", "answer", "unfinished", "stopped") and type(r["partial"]) is bool)
            if not ok_base:
                continue
            def areas(field):
                values = r[field]
                require(isinstance(values, list) and len(values) <= 512)
                return sorted({token("area", base + "/work/" + name) for name in values if safe_component(name)})
            files = r["outputs"]
            require(isinstance(files, list) and len(files) <= 128)
            outputs = set()
            for rel in files:
                if len(rel.encode()) > 1536 or not all(safe_component(x) for x in rel.split("/")):
                    continue
                path = base + "/outputs/" + rel
                try:
                    s = local(home / path, home, False)
                    # A link to an older input or a later overwrite is not a new delivery.
                    if max(s.st_mtime_ns // 10**9, int(s.st_birthtime)) > end or max(s.st_mtime_ns // 10**9, int(s.st_birthtime)) < beg:
                        continue
                    outputs.add(token("file", path + "\0" + marked(s)))
                except (OSError, ValueError):
                    continue
            work, cited = areas("work"), areas("cited")
            # Additional domain-separated vetoes retain the v1 on-disk shape.
            # Old readers still see the original area veto. A missing/partial
            # child list, or a link to the root, protects all children.
            if "pins" in r:
                pins = r["pins"]
                require(isinstance(pins, list) and len(pins) <= 256)
                guards = set()
                for value in pins:
                    require(isinstance(value, str))
                    leaf = value.split("/")
                    require(1 <= len(leaf) <= 2 and all(safe_component(p) for p in leaf) and leaf[0] in r["cited"])
                for name in r["cited"]:
                    group = [x for x in pins if x.split('/')[0] == name]
                    if r["partial"] or not group or name in group or not safe_component(name):
                        continue
                    prefix = base + "/work/" + name
                    guards.add(token("known-links", prefix))
                    for value in group:
                        guards.add(token("work-child", prefix + "/" + value.split("/")[1].lower()))
                if len(guards) + len(cited) <= 512:
                    cited = sorted(set(cited) | guards)
            if work or cited or outputs:
                row["events"].append(dict(start=beg, end=end, state=r["state"], partial=r["partial"],
                                          work=work, cited=cited, outputs=sorted(outputs)))
        index["threads"].append(row)
    result = json.dumps(index, separators=(",", ":")).encode()
    require(len(result) <= 4*M)
    return result


def install(home, payload, replace):
    # Never create application settings, read key material, or accept a caller-supplied path.
    parent = home / ".dustkeeper-pet"
    root = local(parent, home, True)
    require(root.st_mode & 0o022 == 0)
    fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW_ANY | os.O_CLOEXEC)
    name = ".task-index-" + secrets.token_hex(12)
    made = False
    try:
        require(os.fstat(fd).st_ino == root.st_ino)
        f = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
        made = True
        with os.fdopen(f, "wb") as out:
            out.write(payload)
            out.flush()
            os.fsync(out.fileno())
        if replace:
            old = local(parent / INDEX, home, False)
            require(old.st_mode & 0o077 == 0 and old.st_size <= 4*M)
            src = os.open(INDEX, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            with os.fdopen(src, "rb") as f:
                require(os.fstat(src).st_ino == old.st_ino)
                prior = json.loads(f.read(4*M+1), object_pairs_hook=distinct)
            require(set(prior) == {"version","at","partial","salt","threads"} and prior["version"] == 1
                    and prior["at"] <= json.loads(payload)["at"] and
                    marked(os.stat(INDEX, dir_fd=fd, follow_symlinks=False)) == marked(old))
            os.replace(name, INDEX, src_dir_fd=fd, dst_dir_fd=fd)
            made = False
        else:
            os.link(name, INDEX, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
    finally:
        if made:
            os.unlink(name, dir_fd=fd)
        os.close(fd)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--replace", action="store_true")
    opt = parser.parse_args()
    require(not opt.replace or opt.install)
    home = Path.home()
    require(home.resolve() == home and home != Path("/") and home.stat().st_uid == os.getuid())
    raw = sys.stdin.buffer.read(8*M+1)
    require(len(raw) <= 8*M)
    payload = pack(json.loads(raw, object_pairs_hook=distinct), home, int(time.time()))
    if opt.install:
        install(home, payload, opt.replace)
        print("仅更新了本机任务索引，请在「按任务」重新核对。")
    else:
        sys.stdout.buffer.write(payload)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (OSError, KeyError, IndexError, ValueError, TypeError, AttributeError, OverflowError, RecursionError):
        sys.exit("未能核实输入或目标位置，未确认更新。请重新导出符合格式的任务摘要。")