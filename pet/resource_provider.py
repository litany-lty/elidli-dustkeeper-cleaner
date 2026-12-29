"""鲸鱼娘资源接入。仅供实际拥有资源的程序导入，不接受命令或脚本。

每个实例创建一个 ResourceProvider，每 10–15 秒调用一次 poll，归还后继续
调用以复查。所有本地借用走 borrow()。外部使用者、排队、写入、重启等
必须由 snapshot 全量核实，变化时递增 revision（包括两次采样之间的变化）。
接入方的准入、换代和归还必须共享 lock，或由 release 在资源端原子复核。
无法保证时将 exclusive 或 canReturn 设为 False。回调只能处理自有对象。
"""
import json
import os
import stat
import subprocess
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager
from dataclasses import asdict, dataclass, replace
from pathlib import Path


class Unavailable(RuntimeError):
    """状态不确定时保留资源，归还尝试后只允许复查。"""


@dataclass(frozen=True)
class Snapshot:
    instance: str  # 本代资源的唯一、不含凭据的标识
    revision: int
    finished: bool
    users: int  # 除 borrow() 外的所有使用者
    busy: bool
    queued: bool
    writing: bool
    restarting: bool
    protected: bool
    exclusive: bool
    canReturn: bool
    canVerify: bool

    def safe(self):
        return (self.finished and self.users == 0 and not self.busy and not self.queued
                and not self.writing and not self.restarting and not self.protected
                and self.exclusive and self.canReturn and self.canVerify)


@dataclass(frozen=True)
class Proof:
    released: bool
    peersSafe: bool
    billingClear: bool
    restarted: bool


def _client(executable):
    if executable is None:
        resources = Path(__file__).resolve().parent
        if resources.name != "Resources" or resources.parent.name != "Contents":
            raise Unavailable("请明确提供已核实的鲸鱼娘可执行文件绝对路径")
        executable = resources.parent / "MacOS" / "DustkeeperPet"
    path = Path(executable)
    if not path.is_absolute() or path.name != "DustkeeperPet" or ".." in path.parts:
        raise Unavailable("客户端路径无效")
    # 只使用随包客户端或调用方明确指定的可信本地安装，禁止通过 PATH 搜索。
    def check():
        for item in (path, *tuple(path.parents)[:3]):
            info = item.lstat()
            expected = stat.S_ISREG if item == path else stat.S_ISDIR
            if (not expected(info.st_mode) or info.st_uid not in (0, os.getuid())
                    or info.st_mode & 0o022):
                raise Unavailable("无法核实客户端")
        info = path.stat()
        return info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size

    original = check()

    def send(message):
        if check() != original:
            raise Unavailable("客户端已变更")
        data = json.dumps(message, ensure_ascii=False, allow_nan=False).encode()
        if len(data) > 8192:
            raise Unavailable("消息超长")
        result = subprocess.run([str(path), "--resource"], input=data, timeout=4,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                env={"PATH": "/usr/bin:/bin"})
        if result.returncode or len(result.stdout) > 1024:
            raise Unavailable("客户端未确认")
        return json.loads(result.stdout)
    return send


def _uuid(value):
    return type(value) is str and str(uuid.UUID(value)) == value.lower()


class ResourceProvider:
    def __init__(self, *, name, task, kind, adopted, temporary, snapshot, release, verify,
                 executable=None, descriptor=None, _transport=None):
        if type(adopted) is not bool or type(temporary) is not bool:
            raise ValueError("必须明确资源来源及用途")
        self._send = _client(executable) if _transport is None else _transport
        self._offer = dict(name=name, task=task, kind=kind, adopted=adopted, temporary=temporary)
        if descriptor is not None:
            if kind != "storage" or type(descriptor) is not int or descriptor < 0:
                raise ValueError("仅支持本进程的匿名文件句柄")
            self._offer["descriptor"] = descriptor
        self._snapshot, self._release, self._verify = snapshot, release, verify
        self.lock = threading.RLock()
        self._polling = threading.Lock()
        self._pid = os.getpid()
        self._loans = self._changes = 0
        self._last = self._identity = self._receipt = None
        self._stopped = False

    @contextmanager
    def borrow(self):
        """短暂持锁登记，在整个业务期间占用一个名额，异常也归还。"""
        with self.lock:
            if self._stopped or self._pid != os.getpid():
                raise Unavailable("该实例已停止接收新任务")
            self._loans += 1
            self._changes += 1
        try:
            yield
        finally:
            with self.lock:
                self._loans -= 1
                self._changes += 1

    def _read(self):
        s = self._snapshot()
        if (type(s) is not Snapshot or type(s.instance) is not str
                or not 0 < len(s.instance.encode()) <= 192
                or type(s.users) is not int or not 0 <= s.users <= 1000000 - self._loans
                or type(s.revision) is not int or not 0 < s.revision + self._changes < 2**52
                or s.revision <= 0 or any(type(v) is not bool for k, v in vars(s).items()
                                        if k not in ("instance", "users", "revision"))):
            raise Unavailable("快照不完整")
        old = self._last
        if old and (s.instance != old.instance or s.revision < old.revision
                    or (s.revision == old.revision and s != old)):
            raise Unavailable("实例或代次不一致")
        self._last = s
        return replace(s, users=s.users + self._loans, revision=s.revision + self._changes)

    def poll(self):
        """一次短轮询。返回状态字符串，不向调用方传递凭据或回调异常。"""
        if os.getpid() != self._pid or not self._polling.acquire(False):
            raise Unavailable("不能并发轮询")
        try:
            try:
                return self._step()
            except Exception:
                with self.lock:
                    self._changes += 1
        finally:
            self._polling.release()
        raise Unavailable("状态未确认，请核实资源并稍后复查")

    def _step(self):
        if self._receipt is None:
            with self.lock:
                s = self._read()
            if self._identity is None:
                answer = self._send(dict(op="offer", instance=s.instance, **self._offer))
                key = answer["key"]
                if (set(answer) != {"id", "key", "state"} or answer["state"] != "watching"
                        or not _uuid(answer["id"]) or type(key) is not str or len(key) != 72
                        or not _uuid(key[:36]) or not _uuid(key[36:])):
                    raise Unavailable()
                self._identity = dict(instance=s.instance, id=answer["id"], key=key)
            facts = asdict(s)
            del facts["instance"]
            reported = time.time()
            tick = time.monotonic()
            reply = self._send(dict(op="report", facts=facts, **self._identity))
            if reply == {"state": "watching"} or reply == {"state": "recheck"}:
                return reply["state"]
            if (set(reply) != {"state", "revision", "receipt"} or reply["state"] != "return"
                    or not _uuid(reply["receipt"]) or reply["revision"] != str(s.revision)):
                raise Unavailable()
            # 消费单次票据后即使回调抛错、确认断线也绝不重做归还。
            self._receipt = reply["receipt"]
            with self.lock:
                if (self._offer["temporary"] and s.safe() and self._read() == s
                        and 0 <= time.time() - reported <= 20
                        and 0 <= time.monotonic() - tick <= 20):
                    self._stopped = True
                    self._release(s.instance)
        with self.lock:
            proof = self._verify(self._identity["instance"])
            if type(proof) is not Proof or any(type(v) is not bool for v in vars(proof).values()):
                raise Unavailable()
        answer = self._send(dict(op="verify", receipt=self._receipt, proof=asdict(proof),
                                 **self._identity))
        if set(answer) != {"state"} or answer["state"] not in ("verifying", "reported", "closed", "pending", "returned"):
            raise Unavailable()
        return answer["state"]


def temporary_example(*, executable=None, _transport=None):
    """仅演示一个本进程独占、已用完的匿名文件。调用方在 finally 中自行兜底关闭。"""
    handle = tempfile.TemporaryFile()
    generation = str(uuid.uuid4())

    def snapshot():
        return Snapshot(generation, 1, finished=True, users=0, busy=False, queued=False,
                        writing=False, restarting=False, protected=False, exclusive=True,
                        canReturn=not handle.closed, canVerify=True)

    def release(instance):
        if instance == generation:
            handle.close()

    def verify(instance):
        return Proof(instance == generation and handle.closed, True, True, False)

    try:
        provider = ResourceProvider(name="临时文件演示", task="归还验证", kind="storage",
                                    adopted=False, temporary=True, snapshot=snapshot,
                                    release=release, verify=verify, descriptor=handle.fileno(), executable=executable,
                                    _transport=_transport)
        return provider, handle
    except BaseException:
        handle.close()
        raise
