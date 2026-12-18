"""真真的 Ming 配音服务：Ming-3.0-tts-0.5B 的内置音色（例如「灵心恬_中性」），显卡上同批生成。

协议与 worker/worker.py 相同（按行传 JSON，见 docs/设计.md 第 4.2 节），另有：
  - 就绪行的 "window"：可以同时在途的请求数。调用方一次发这么多条，回复按完成的先后到达（带 id）；
  - 就绪行的 "speed": false：内置音色不能调语速，请求里的 speed 不用，由调用方对录音做保持音高的变速；
  - 就绪行的 "pinyin": false：拼音标注 `[行](hang2)` 换成读音唯一的同音字（homophones.json，只改送去合成的
    文字）；查不到的去掉标注、留原字。回复的 "said" 是实际送去合成的文字，"substitutions" 列出每处标注怎么处理的；
  - 不给逐字时间戳（chars）。

两种用法：
  serve   常驻：在一块卡上加载一次模型，听本机的 Unix 套接字（只有本用户能连）。每个连接是一个会话：
          连上先收到就绪行（还在加载时等加载完），之后按行发请求；所有连接的请求进同一个批。quit 只结束
          这个会话。没有连接、也没有活干超过 --idle-minutes 分钟就退出，把显卡让出来。
  stdio   不常驻：标准输入输出就是会话（与 worker.py 相同），标准输入关闭或超过 --max-minutes 就退出。

由 worker/ming/run.sh 启动（设好环境变量、离线读权重）；常驻服务一般由 connect.py 按需拉起。
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import queue
import re
import socket
import sys
import threading
import time

MODEL_NAME = "Ming-3.0-tts-0.5B"
DEFAULT_SEED = 1234
HERE = os.path.dirname(os.path.abspath(__file__))
_MARK = re.compile(r"\[([^\[\]()]+)\]\(([A-Za-züÜv:0-9 ]+)\)")


def log(msg):
    print(f"[Ming {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def brief(e):
    msg = str(e).strip().splitlines()[0] if str(e).strip() else type(e).__name__
    return f"显存不足：{msg}" if "out of memory" in msg.lower() else msg


# ---------------------------------------------------------------- 拼音标注 → 同音字

_HOMOPHONES = None


def homophones():
    global _HOMOPHONES
    if _HOMOPHONES is None:
        with open(os.path.join(HERE, "homophones.json"), encoding="utf-8") as f:
            _HOMOPHONES = json.load(f)
    return _HOMOPHONES


def apply_marks(text):
    """`银[行](hang2)` → `银航`。返回（送去合成的文字，替换记录）；音节数与字数不符时报错。"""
    table = homophones()
    subs = []

    def one(m):
        hanzi = [c for c in m.group(1) if not c.isspace()]
        sylls = m.group(2).split()
        if len(sylls) != len(hanzi):
            raise ValueError(f"拼音标注“{m.group(0)}”的音节数（{len(sylls)}）与汉字数（{len(hanzi)}）不符")
        out = []
        for c, s in zip(hanzi, sylls):
            key = s.lower().replace("ü", "v").replace("u:", "v")
            if key[-1:] == "0":
                key = key[:-1] + "5"
            h = table.get(key)
            if h and h != c:
                subs.append({"mark": m.group(0), "char": c, "pinyin": s, "said": h})
                out.append(h)
            else:
                subs.append({"mark": m.group(0), "char": c, "pinyin": s, "said": c,
                             "note": "原字" if h == c else "没有读音唯一的常用同音字，去掉标注留原字"})
                out.append(c)
        return "".join(out)

    return _MARK.sub(one, text), subs


# ---------------------------------------------------------------- 音频

def wav_b64(samples, rate):
    """16 位 PCM 的 WAV（用 soundfile 写，与官方脚本存盘的换算相同，便于逐位对照）。"""
    import soundfile as sf

    buf = io.BytesIO()
    sf.write(buf, samples, rate, subtype="PCM_16", format="WAV")
    return base64.b64encode(buf.getvalue()).decode("ascii")


# ---------------------------------------------------------------- 会话

class Session:
    """一个会话（一个连接或标准输入输出）。回复由单独的线程写出，不卡住生成。"""

    def __init__(self, service, rfile, wfile, name):
        self.service, self.rfile, self.wfile, self.name = service, rfile, wfile, name
        self.out = queue.Queue()
        self.closed = False
        self.inflight = 0
        self.lock = threading.Lock()
        self.writer = threading.Thread(target=self._write_loop, daemon=True)
        self.writer.start()

    def send(self, obj):
        if not self.closed:
            self.out.put(obj)

    def _write_loop(self):
        while True:
            obj = self.out.get()
            if obj is None:
                return
            try:
                self.wfile.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                self.wfile.flush()
            except (OSError, ValueError):
                self.closed = True
                return

    def serve(self):
        svc = self.service
        svc.loaded.wait()
        if svc.engine is None:
            self.send({"ready": False, "error": svc.load_error or "加载失败"})
            return
        e = svc.engine
        self.send({"ready": True, "model": MODEL_NAME, "voices": e.voices, "sample_rate": e.sample_rate,
                   "device": e.device_name(), "load_seconds": e.load_seconds, "pinyin": False, "speed": False,
                   "window": svc.window, "slots": e.B, "exact": e.exact,
                   "host": socket.gethostname().split(".")[0]})
        for raw in self.rfile:
            line = raw.decode("utf-8", "replace").strip()
            if not line:
                continue
            try:
                req = json.loads(line)
                if not isinstance(req, dict):
                    raise ValueError("请求要是 JSON 对象")
            except ValueError as err:
                self.send({"ok": False, "error": f"请求不是合法的 JSON：{err}"})
                continue
            op = req.get("op")
            svc.touch()
            if op == "synth":
                self.synth(req)
            elif op == "info":
                self.send({"id": req.get("id"), **svc.info()} if "id" in req else svc.info())
            elif op == "quit":
                break
            else:
                self.send({"id": req.get("id"), "ok": False, "error": f"不认识的请求类型：{op!r}（只有 synth、info、quit）"})

    def synth(self, req):
        from engine import Job

        svc, e = self.service, self.service.engine
        rid = req.get("id")
        text = req.get("text")
        if not isinstance(text, str) or not text.strip():
            return self.send({"id": rid, "ok": False, "error": "缺少配音文字（text）"})
        voice = req.get("voice")
        if not isinstance(voice, str) or (e.voices and voice not in e.voices):
            return self.send({"id": rid, "ok": False,
                              "error": f"没有这个音色：{voice!r}；可用的音色见就绪行的 voices（带情感变体的要写全，如 灵心恬_中性）"})
        seed = req.get("seed", DEFAULT_SEED)
        if not isinstance(seed, int) or isinstance(seed, bool):
            return self.send({"id": rid, "ok": False, "error": f"种子（seed）要是整数，收到 {seed!r}"})
        try:
            said, subs = apply_marks(text)
            request, frags = e.prepare(said, voice)
        except Exception as err:  # noqa: BLE001
            return self.send({"id": rid, "ok": False, "error": f"文字处理失败：{brief(err)}"})

        def done(job):
            with self.lock:
                self.inflight -= 1
            if job.cancelled:
                return
            if job.error:
                self.send({"id": rid, "ok": False, "error": job.error, "said": said})
                return
            reply = {"id": rid, "ok": True, "sample_rate": e.sample_rate,
                     "duration": round(len(job.wav) / e.sample_rate, 3), "audio": wav_b64(job.wav, e.sample_rate),
                     "said": said, "fragments": len(frags), "steps": job.steps, "seconds": round(job.seconds, 3)}
            if subs:
                reply["substitutions"] = subs
            self.send(reply)

        job = Job(rid, said, voice, seed, request, frags, done)
        job.session = self
        with self.lock:
            self.inflight += 1
        e.submit(job)

    def close(self):
        self.closed = True
        if self.service.engine is not None:
            self.service.engine.cancel(lambda j: getattr(j, "session", None) is self)
        self.out.put(None)


class Service:
    def __init__(self, args):
        self.args = args
        self.engine = None
        self.load_error = None
        self.loaded = threading.Event()
        self.sessions = 0
        self.lock = threading.Lock()
        self.last_active = time.time()
        self.started = time.time()
        self.window = max(4, 2 * (1 if args.exact else args.slots))

    def touch(self):
        self.last_active = time.time()

    def load(self):
        try:
            import torch

            from engine import Engine

            if not torch.cuda.is_available():
                raise RuntimeError("这台机器上没有可用的显卡（Ming 服务只支持显卡）")
            torch.backends.cudnn.benchmark = False
            torch.backends.cudnn.deterministic = True
            e = Engine(self.args.src, self.args.model, device=self.args.device, slots=self.args.slots,
                       chunk=self.args.chunk, exact=self.args.exact, normalize=not self.args.no_normalize, log=log)
            e.load()
            if self.args.warmup:
                warm(e)
            self.engine = e
            threading.Thread(target=e.run, daemon=True, name="engine").start()
            log(f"就绪：{MODEL_NAME}，{e.device_name()}，槽位 {e.B}{'（逐位对齐官方）' if e.exact else ''}，"
                f"加载 {e.load_seconds} 秒")
        except Exception as err:  # noqa: BLE001
            self.load_error = f"加载失败：{brief(err)}"
            log(self.load_error)
            import traceback

            traceback.print_exc()
        finally:
            self.loaded.set()

    def info(self):
        e = self.engine
        out = {"ok": True, "op": "info", "model": MODEL_NAME, "uptime": round(time.time() - self.started, 1),
               "sessions": self.sessions}
        if e is not None:
            import torch

            st = dict(e.stats)
            busy = st.get("row_steps", 0)
            out.update({"device": e.device_name(), "slots": e.B, "exact": e.exact, "load_seconds": e.load_seconds,
                        "queued": e.busy(), "stats": st,
                        "timing": {k: round(v, 2) for k, v in e.timing.items()},
                        "occupancy": round(busy / max(1, st.get("replays", 0) * e.B), 3),
                        "audio_seconds": round(st.get("audio_samples", 0) / e.sample_rate, 1),
                        "memory_mb": round(torch.cuda.max_memory_allocated(e.device) / 2**20)})
        return out


def warm(e):
    """合成一句预热（首句会触发各种内核的首次加载），不计入统计。"""
    done = threading.Event()
    from engine import Job

    req, frags = e.prepare("预热一下。", "灵心恬_中性")
    job = Job("warmup", "预热一下。", "", DEFAULT_SEED, req, frags, lambda j: done.set())
    e.submit(job)
    t = threading.Thread(target=e.run, daemon=True)
    t.start()
    done.wait(300)
    e.shutdown()
    t.join(60)
    e.stopping = False
    e.stats.clear()
    e.timing.clear()


# ---------------------------------------------------------------- serve：Unix 套接字

def serve(args):
    path = args.socket
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    if os.path.exists(path):
        os.unlink(path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o077)
    try:
        srv.bind(path)
    finally:
        os.umask(old)
    srv.listen(16)
    ino = _inode(path)
    log(f"在 {path} 上等连接（pid {os.getpid()}）")
    svc = Service(args)
    threading.Thread(target=svc.load, daemon=True, name="load").start()

    def handle(conn):
        with svc.lock:
            svc.sessions += 1
        svc.touch()
        r, w = conn.makefile("rb"), conn.makefile("wb")
        s = Session(svc, r, w, "conn")
        try:
            s.serve()
        except Exception as err:  # noqa: BLE001
            log(f"会话出错：{brief(err)}")
        finally:
            s.close()
            s.writer.join(30)
            for f in (r, w):
                try:
                    f.close()
                except OSError:
                    pass
            conn.close()
            with svc.lock:
                svc.sessions -= 1
            svc.touch()

    def accept_loop():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                return
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    threading.Thread(target=accept_loop, daemon=True, name="accept").start()
    idle = args.idle_minutes * 60
    while True:
        time.sleep(5)
        if svc.loaded.is_set() and svc.engine is None:
            time.sleep(5)  # 让等着的会话收到“没有就绪”
            break
        # 套接字被删掉或换成了别的服务：退出。
        mine = _inode(path)
        if mine != ino:
            log("套接字被删除或换成了别的服务，退出")
            break
        with svc.lock:
            sessions = svc.sessions
        if idle > 0 and sessions == 0 and (svc.engine is None or svc.engine.busy() == 0) \
                and time.time() - svc.last_active > idle:
            log(f"空闲超过 {args.idle_minutes:g} 分钟，退出")
            break
    if _inode(path) == ino:
        try:
            os.unlink(path)
        except OSError:
            pass
    srv.close()
    os._exit(0)


def _inode(path):
    try:
        return os.stat(path).st_ino
    except OSError:
        return None


# ---------------------------------------------------------------- stdio

def stdio(args):
    svc = Service(args)
    if args.max_minutes > 0:
        def watchdog():
            time.sleep(args.max_minutes * 60)
            log(f"运行超过 {args.max_minutes:g} 分钟，退出")
            os._exit(3)

        threading.Thread(target=watchdog, daemon=True).start()
    svc.load()
    s = Session(svc, sys.stdin.buffer, sys.stdout.buffer, "stdio")
    try:
        s.serve()
        # 标准输入关了：等在途的请求做完（最多 --drain 秒）再退出。
        deadline = time.time() + 600
        while s.inflight > 0 and time.time() < deadline and not s.closed:
            time.sleep(0.1)
    finally:
        s.out.put(None)
        s.writer.join(30)
    os._exit(0 if svc.engine is not None else 2)


def main():
    ap = argparse.ArgumentParser(description="真真的 Ming 配音服务")
    ap.add_argument("mode", choices=["serve", "stdio"])
    home = os.environ.get("ZZ_TTS_HOME") or os.path.join(os.environ.get("ZZ_HOME", "."), "tts")
    ap.add_argument("--src", default=os.path.join(home, "ming", "src"), help="官方推理代码（固定版本）")
    ap.add_argument("--model", default=os.path.join(home, "ming", "weights"), help="权重目录")
    ap.add_argument("--device", default="cuda:0")
    ap.add_argument("--slots", type=int, default=32, help="同批的槽位数（段数）；越大吞吐越高、单句越慢")
    ap.add_argument("--chunk", type=int, default=4, help="每同步一次重放几步")
    ap.add_argument("--exact", action="store_true", help="一次只生成一段、与官方代码逐位相同（回归测试用，慢）")
    ap.add_argument("--no-normalize", action="store_true", help="不做官方的文本规范化（要 pynini）")
    ap.add_argument("--no-warmup", dest="warmup", action="store_false")
    ap.add_argument("--socket", help="serve：套接字路径")
    ap.add_argument("--idle-minutes", type=float, default=30, help="serve：空闲多久退出（0 不退出）")
    ap.add_argument("--max-minutes", type=float, default=0, help="stdio：最长运行分钟数（0 不限）")
    args = ap.parse_args()
    sys.path.insert(0, HERE)
    if args.mode == "serve":
        if not args.socket:
            ap.error("serve 要给 --socket")
        serve(args)
    else:
        stdio(args)


if __name__ == "__main__":
    main()
