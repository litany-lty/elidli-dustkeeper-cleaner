"""Local host client. A session's pipe, not an AI's assertion, holds its loans."""
import base64
import json
import os
from pathlib import Path
import stat
import subprocess
import threading


class TaskUnavailable(RuntimeError):
    pass


class Session:
    """One task per session. Keep it open until all of its jobs have finished.

    Pass invitations privately using share() / borrow(). A resource ID alone
    grants no access. Do not let a borrowed object outlive its session.
    """
    def __init__(self, name, *, executable=None):
        path = Path(executable) if executable else Path(__file__).resolve().with_name("whale-task")
        if not path.is_absolute() or path.name != "whale-task" or ".." in path.parts:
            raise TaskUnavailable("请使用已核实的鲸鱼娘工具路径")
        for node in (path, path.parent):
            st = node.lstat()
            if (st.st_uid not in (0, os.getuid()) or st.st_mode & 0o022 or
                    not (stat.S_ISREG(st.st_mode) if node == path else stat.S_ISDIR(st.st_mode))):
                raise TaskUnavailable("工具路径发生变化")
        self._pid = os.getpid()
        self._lock = threading.RLock()
        self._child = subprocess.Popen(
            [str(path), "session", name], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, close_fds=True, env={"HOME": str(Path.home()), "PATH": "/usr/bin:/bin"})
        try:
            self.id = self._read()["id"]
        except Exception:
            self.close()
            raise

    def _read(self):
        line = self._child.stdout.readline(2 << 20)
        if not line.endswith(b"\n"):
            raise TaskUnavailable("未连接任务托管")
        answer = json.loads(line)
        if answer.get("ok") is not True:
            raise TaskUnavailable("当前借用无效或托管未确认")
        return answer

    def _request(self, op, **args):
        if self._pid != os.getpid():
            raise TaskUnavailable("借用不能继承到其他进程")
        data = json.dumps(dict(op=op, **args), ensure_ascii=False, allow_nan=False).encode()
        if len(data) >= 2 << 20:
            raise ValueError("单次请求过大")
        with self._lock:
            if self._child is None:
                raise TaskUnavailable("任务已结束")
            self._child.stdin.write(data + b"\n")
            self._child.stdin.flush()
            return self._read()

    @staticmethod
    def _encode(b):
        if not isinstance(b, bytes) or len(b) > 1 << 20:
            raise ValueError("单次传输只接受不超过 1 MiB 的字节串")
        return base64.b64encode(b).decode("ascii")

    def create(self, kind, name, *, size=0, data=b""):
        if size == 0 and kind != "slot":
            size = max(4096, len(data))
        return self._request("create", kind=kind, name=name, size=size, data=self._encode(data))

    def get(self, resource):
        return base64.b64decode(self._request("get", id=resource["id"]).get("data", ""), validate=True)

    def put(self, resource, data):
        self._request("put", id=resource["id"], data=self._encode(data))

    def drop(self, resource):
        self._request("drop", id=resource["id"])

    def share(self, resource):
        return self._request("share", id=resource["id"])["token"]

    def borrow(self, invitation):
        return self._request("borrow", token=invitation)

    def close(self):
        if self._pid != os.getpid():
            return
        with self._lock:
            p = self._child
            if p is not None:
                self._child = None
                try:
                    p.stdin.close()
                finally:
                    p.stdout.close()
                    p.wait(timeout=10)

    def __enter__(self):
        return self

    def __exit__(self, *unused):
        self.close()

