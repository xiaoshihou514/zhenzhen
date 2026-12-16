#!/usr/bin/env python3
"""配音工作进程的自检：按 docs/设计.md 第 4.2 节的协议走一遍，也用来测速与标定语速（J4）。

只用标准库，任何 Python 3.8 以上都能运行，不必进工作进程的环境。

用法：
  worker/selftest.py [--device cpu|cuda]          在本机启动 worker/run.sh 自检
  worker/selftest.py --host gpu15 [--gpu auto]     经 ssh 在实验室 GPU 上启动，启动命令与 examples/speech-ssh.sh 相同
  worker/selftest.py … --calibrate 句子.json [--voices zf_001,zm_010,zm_033] [--speed 1.0,1.1] [--out 目录]
                                                   标定各音色语速（字/秒，按 zz 的 spokenLen 计字）并测实时倍数，
                                                   可存下音频
  worker/selftest.py … --end close|kill            合成中途关标准输入或杀掉 ssh，检查工作进程随之退出（S6）
  worker/selftest.py … -- 命令 参数…               用给定的命令启动工作进程

结果：标准输出一个 JSON 对象（passed、ready_seconds、load_seconds、rtf、checks……）；过程写标准错误。
退出码：0 全部通过，1 有检查没通过，2 用法错误。
"""

from __future__ import annotations

import argparse
import array
import base64
import io
import json
import math
import os
import queue
import shlex
import subprocess
import sys
import threading
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
# 角色音色（docs/配音选型.md 第 5 节）：anchor、narrator、quote
ROLE_VOICES = ["zf_001", "zm_010", "zm_033"]

T_PLAIN = "这家银行的行长表示，重新调整利率还需要长时间的观察。"
T_PINYIN = "这家银行的行长表示，重新调整利率还需要[长](chang2)时间的观察。"
T_LATIN = "据NHK报道，国际货币基金组织（IMF）将今年全球经济增长预期上调至百分之三点一。"
T_SHORT = "日本政府十五日公布医疗费分担方案。"


def log(msg: str) -> None:
    print(f"[自检] {msg}", file=sys.stderr, flush=True)


def is_han(cp: int) -> bool:
    return (0x4E00 <= cp <= 0x9FFF or 0x3400 <= cp <= 0x4DBF or 0x20000 <= cp <= 0x2A6DF
            or 0xF900 <= cp <= 0xFAFF or cp == 0x3007)


def spoken_len(s: str) -> float:
    """与 zz 的 utf8.spokenLen 相同：汉字算 1，连续的拉丁字母或数字按音节粗估。"""
    n, run = 0.0, 0

    def flush(r: int) -> float:
        return float(r) if r <= 4 else r / 3.0 + 1.0

    for c in s:
        if ord(c) < 0x80 and c.isalnum():
            run += 1
            continue
        if run:
            n += flush(run)
            run = 0
        if is_han(ord(c)):
            n += 1
    if run:
        n += flush(run)
    return n


class Worker:
    def __init__(self, argv: list[str]) -> None:
        log("启动：" + " ".join(shlex.quote(a) for a in argv))
        self.t0 = time.time()
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        self.lines: "queue.Queue[bytes | None]" = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        for line in self.proc.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, obj) -> None:
        data = obj if isinstance(obj, bytes) else json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.proc.stdin.write(data + b"\n")
        self.proc.stdin.flush()

    def recv(self, timeout: float) -> dict:
        try:
            line = self.lines.get(timeout=timeout)
        except queue.Empty:
            raise TimeoutError(f"{timeout:g} 秒内没有回复") from None
        if line is None:
            raise EOFError(f"工作进程的输出已关闭（退出码 {self.proc.poll()}）")
        try:
            return json.loads(line.decode("utf-8"))
        except Exception as e:
            raise ValueError(f"回复不是 JSON：{line[:200]!r}（{e}）") from None

    def wait(self, timeout: float) -> int | None:
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            return None

    def kill(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()


class Report:
    def __init__(self) -> None:
        self.checks: list[dict] = []

    def check(self, name: str, ok: bool, detail: str = "") -> bool:
        self.checks.append({"name": name, "passed": bool(ok), "detail": detail})
        log(f"{'通过' if ok else '失败'}：{name}" + (f"（{detail}）" if detail else ""))
        return ok

    @property
    def passed(self) -> bool:
        return all(c["passed"] for c in self.checks)


def decode_wav(reply: dict) -> tuple[bytes, int, int, int, float, float]:
    """返回（原始字节、声道数、位宽、采样率、时长、均方根）。"""
    raw = base64.b64decode(reply["audio"], validate=True)
    with wave.open(io.BytesIO(raw)) as w:
        ch, sw, fr, n = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        frames = w.readframes(n)
    rms = 0.0
    if sw == 2 and n:
        a = array.array("h")
        a.frombytes(frames[: len(frames) // 2 * 2])
        if sys.byteorder == "big":
            a.byteswap()
        rms = math.sqrt(sum(x * x for x in a) / len(a)) / 32768.0
    return raw, ch, sw, fr, n / fr if fr else 0.0, rms


class Session:
    def __init__(self, w: Worker, rep: Report, ready: dict, timeout: float) -> None:
        self.w, self.rep, self.ready, self.timeout = w, rep, ready, timeout
        self.n = 0
        self.audio_seconds = 0.0
        self.synth_seconds = 0.0
        self.wall_seconds = 0.0

    def synth(self, text: str, voice: str, speed: float = 1.0, seed: int | None = None, chars: bool = True,
              rid: str | None = None) -> dict:
        self.n += 1
        req = {"id": rid or f"t{self.n}", "op": "synth", "text": text, "voice": voice, "speed": speed}
        if seed is not None:
            req["seed"] = seed
        if not chars:
            req["chars"] = False
        t = time.time()
        self.w.send(req)
        r = self.w.recv(self.timeout)
        if r.get("id") != req["id"]:
            raise ValueError(f"回复的编号 {r.get('id')!r} 与请求 {req['id']!r} 不符")
        if r.get("ok"):
            self.wall_seconds += time.time() - t
            self.audio_seconds += float(r.get("duration", 0))
            self.synth_seconds += float(r.get("seconds", 0))
        return r

    def check_audio(self, name: str, text: str, r: dict) -> bool:
        rep = self.rep
        if not rep.check(f"{name}：合成成功", r.get("ok") is True, r.get("error", "")):
            return False
        try:
            raw, ch, sw, fr, dur, rms = decode_wav(r)
        except Exception as e:
            return rep.check(f"{name}：音频是 base64 的 WAV", False, str(e))
        ok = rep.check(f"{name}：16 位单声道，采样率与回复一致",
                       ch == 1 and sw == 2 and fr == r.get("sample_rate") == self.ready.get("sample_rate"),
                       f"{ch} 声道，{sw * 8} 位，{fr} Hz")
        ok &= rep.check(f"{name}：时长与音频相符", abs(dur - float(r.get("duration", -1))) <= 0.002 and dur > 0.5,
                        f"回复 {r.get('duration')} 秒，实际 {dur:.3f} 秒")
        ok &= rep.check(f"{name}：不是静音", rms > 0.01, f"均方根 {rms:.4f}")
        cs = r.get("chars")
        want = sum(1 for c in text if not c.isspace())
        if cs is None:
            ok &= rep.check(f"{name}：有逐字时间戳", False, "回复里没有 chars")
        else:
            mono = all(0 <= c["start"] <= c["end"] <= dur + 0.05 for c in cs) and all(
                cs[i]["start"] <= cs[i + 1]["start"] for i in range(len(cs) - 1))
            ok &= rep.check(f"{name}：逐字时间戳与非空白字符一一对应且递增", len(cs) == want and mono,
                            f"{len(cs)} 个，应为 {want} 个")
        return ok


def basic_checks(s: Session, voices: list[str]) -> None:
    rep = s.rep
    v0 = voices[0]
    r1 = s.synth(T_PLAIN, v0)
    s.check_audio("普通句", T_PLAIN, r1)
    r2 = s.synth(T_PLAIN, v0)
    rep.check("同一句、同一音色、同一种子重复合成，音频逐字节相同（S1）",
              r1.get("ok") and r2.get("ok") and r1.get("audio") == r2.get("audio"))
    r3 = s.synth(T_PLAIN, v0, seed=99)
    rep.check("换种子也能合成", r3.get("ok") is True, r3.get("error", ""))
    r4 = s.synth(T_PINYIN, v0)
    s.check_audio("拼音标注", T_PINYIN, r4)
    rep.check("拼音标注起作用（与不标注的读法不同）", r4.get("ok") and r4.get("audio") != r1.get("audio"))
    r5 = s.synth(T_LATIN, v0)
    s.check_audio("英文缩写", T_LATIN, r5)
    for v in voices[1:]:
        r = s.synth(T_SHORT, v)
        s.check_audio(f"音色 {v}", T_SHORT, r)
    # 出错的请求：回 ok=false 与中文说明，进程不退出
    bad = [("不存在的音色", {"text": T_SHORT, "voice": "zz_000"}),
           ("写错的拼音", {"text": "[行](hangx)长", "voice": v0}),
           ("音节数与字数不符", {"text": "[银行](yin2)", "voice": v0}),
           ("语速越界", {"text": T_SHORT, "voice": v0, "speed": 5}),
           ("空文字", {"text": "  ", "voice": v0})]
    for name, extra in bad:
        rid = f"bad{len(rep.checks)}"
        s.w.send({"id": rid, "op": "synth", **extra})
        r = s.w.recv(s.timeout)
        rep.check(f"出错请求（{name}）回 ok=false 与说明",
                  r.get("id") == rid and r.get("ok") is False and isinstance(r.get("error"), str) and r["error"] != "",
                  r.get("error", ""))
    s.w.send(b"{not json")
    r = s.w.recv(s.timeout)
    rep.check("不是 JSON 的请求回 ok=false", r.get("ok") is False, r.get("error", ""))
    s.w.send({"id": "x", "op": "dance"})
    r = s.w.recv(s.timeout)
    rep.check("不认识的请求类型回 ok=false", r.get("id") == "x" and r.get("ok") is False, r.get("error", ""))


def calibrate(s: Session, items: list[str], voices: list[str], speeds: list[float], out: str | None) -> list[dict]:
    res = []
    for v, sp in ((v, sp) for v in voices for sp in speeds):
        chars = dur = synth = 0.0
        per = []
        for i, text in enumerate(items):
            r = s.synth(text, v, speed=sp, chars=False, rid=f"cal{i:02d}-{v}-{sp:g}")
            if not r.get("ok"):
                s.rep.check(f"标定句 {i} 用 {v} 合成", False, r.get("error", ""))
                continue
            n = spoken_len(text)
            chars += n
            dur += r["duration"]
            synth += r.get("seconds", 0)
            per.append(n / r["duration"])
            if out:
                with open(os.path.join(out, f"cal{i:02d}-{v}-{sp:g}.wav"), "wb") as f:
                    f.write(base64.b64decode(r["audio"]))
        mean = sum(per) / len(per) if per else 0
        sd = math.sqrt(sum((x - mean) ** 2 for x in per) / len(per)) if per else 0
        row = {"voice": v, "speed": sp, "sentences": len(per), "chars": chars, "audio_seconds": round(dur, 2),
               "chars_per_second": round(chars / dur, 3) if dur else None,
               "per_sentence_sd": round(sd, 3), "rtf": round(dur / synth, 1) if synth else None}
        log(f"标定 {v}（语速 {sp:g}）：{chars:g} 字，{dur:.2f} 秒，{row['chars_per_second']} 字/秒（逐句标准差 {sd:.3f}）")
        res.append(row)
    return res


def pick_gpu(host: str) -> int:
    q = "nvidia-smi --query-gpu=index,memory.free,utilization.gpu --format=csv,noheader,nounits"
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, q],
                       capture_output=True, text=True, timeout=60)
    for line in r.stdout.splitlines():
        try:
            idx, free, util = (int(x) for x in line.replace(" ", "").split(","))
        except ValueError:
            continue
        if free >= 3000 and util <= 50:
            log(f"{host} 用第 {idx} 块卡（空闲 {free} MiB，利用率 {util}%）")
            return idx
    raise SystemExit(f"[自检] {host} 上没有空闲的卡：{r.stdout.strip() or r.stderr.strip()}")


def leftover(host: str | None) -> list[str]:
    """列出本用户残留的工作进程（本机或远端）。同一用户别处在跑的工作进程也会列出来。"""
    q = "pgrep -u \"$(id -un)\" -af 'worker/worker[.]py' || true"
    argv = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, q] if host else ["sh", "-c", q]
    r = subprocess.run(argv, capture_output=True, text=True, timeout=60)
    return [x for x in r.stdout.splitlines() if x.strip()]


def main() -> int:
    ap = argparse.ArgumentParser(description="配音工作进程的自检、测速与语速标定")
    ap.add_argument("--host", help="经 ssh 在这台机器上启动（~/.ssh/config 里的别名或机房短名）")
    ap.add_argument("--gpu", default="auto", help="ssh 时用第几块卡（默认 auto：按 nvidia-smi 选空闲的）")
    ap.add_argument("--device", choices=["cuda", "cpu"], help="默认：有 --host 时 cuda，否则 cpu")
    ap.add_argument("--worker", default=os.path.join(HERE, "run.sh"), help="工作进程启动脚本（ssh 时是远端路径）")
    ap.add_argument("--tts-home", default=os.environ.get("ZZ_TTS_HOME") or
                    (os.path.join(os.environ["ZZ_HOME"], "tts") if os.environ.get("ZZ_HOME") else None),
                    help="部署目录（默认 $ZZ_TTS_HOME 或 $ZZ_HOME/tts）")
    ap.add_argument("--max-minutes", type=float, default=30)
    ap.add_argument("--memory-fraction", type=float, default=0.5)
    ap.add_argument("--voices", default=",".join(ROLE_VOICES), help="要检查（或标定）的音色，逗号分开")
    ap.add_argument("--calibrate", metavar="句子.json", help="标定语速：字符串数组，或带 speech（或 text）字段的对象数组")
    ap.add_argument("--speed", default="1.0", help="标定用的语速，可写几个，逗号分开（默认 1.0）")
    ap.add_argument("--out", help="把标定音频存到这个目录")
    ap.add_argument("--skip-basic", action="store_true", help="只做标定，不做协议检查")
    ap.add_argument("--end", choices=["quit", "close", "kill"], default="quit",
                    help="怎样结束：发 quit、关标准输入、或直接杀掉启动的进程（ssh 时即模拟断线）")
    ap.add_argument("--ready-timeout", type=float, default=600)
    ap.add_argument("--timeout", type=float, default=120, help="单条请求的超时（秒）")
    ap.add_argument("cmd", nargs=argparse.REMAINDER, help="-- 之后是启动工作进程的命令")
    a = ap.parse_args()

    device = a.device or ("cuda" if a.host else "cpu")
    voices = [v for v in a.voices.split(",") if v]
    cmd = a.cmd[1:] if a.cmd[:1] == ["--"] else a.cmd
    mins = f"{a.max_minutes:g}"
    if cmd:
        argv = cmd
    elif a.host:
        gpu = pick_gpu(a.host) if a.gpu == "auto" and device == "cuda" else (0 if a.gpu == "auto" else int(a.gpu))
        env = f"CUDA_VISIBLE_DEVICES={gpu} "
        if a.tts_home:
            env += f"ZZ_TTS_HOME={shlex.quote(a.tts_home)} "
        inner = (f"{env}exec timeout --kill-after=30 {math.ceil(a.max_minutes) + 1}m {shlex.quote(a.worker)} "
                 f"--device {device} --max-minutes {mins} --memory-fraction {a.memory_fraction:.2f}")
        argv = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=4", a.host, inner]
    else:
        if a.tts_home:
            os.environ["ZZ_TTS_HOME"] = a.tts_home
        argv = [a.worker, "--device", device, "--max-minutes", mins, "--memory-fraction", f"{a.memory_fraction:.2f}"]

    items: list[str] = []
    if a.calibrate:
        with open(a.calibrate, encoding="utf-8") as f:
            data = json.load(f)
        items = [x if isinstance(x, str) else (x.get("speech") or x["text"]) for x in data]
        if a.out:
            os.makedirs(a.out, exist_ok=True)

    rep = Report()
    summary: dict = {"command": argv}
    w = Worker(argv)
    try:
        try:
            ready = w.recv(a.ready_timeout)
        except Exception as e:
            rep.check("工作进程就绪", False, str(e))
            raise
        summary["ready_seconds"] = round(time.time() - w.t0, 2)
        ok = rep.check("就绪行", ready.get("ready") is True and isinstance(ready.get("voices"), list)
                       and isinstance(ready.get("sample_rate"), int) and isinstance(ready.get("model"), str),
                       ready.get("error", f"{ready.get('model')}，{ready.get('device')}，"
                                          f"加载 {ready.get('load_seconds')} 秒，"
                                          f"连同启动共 {summary['ready_seconds']} 秒"))
        for k in ("model", "device", "load_seconds", "sample_rate"):
            summary[k] = ready.get(k)
        if not ok:
            raise RuntimeError("工作进程没有就绪")
        missing = [v for v in voices if v not in ready["voices"]]
        rep.check("要用的音色都在", not missing, "缺：" + "、".join(missing) if missing else "、".join(voices))
        if missing:
            raise RuntimeError("缺音色")
        rep.check("支持拼音标注", ready.get("pinyin") is True)
        s = Session(w, rep, ready, a.timeout)
        if not a.skip_basic:
            basic_checks(s, voices)
        if items:
            summary["calibration"] = calibrate(s, items, voices, [float(x) for x in a.speed.split(",")], a.out)
        w.send({"op": "info"})
        info = w.recv(a.timeout)
        rep.check("info 请求", info.get("ok") is True and info.get("op") == "info" and isinstance(info.get("served"), int),
                  f"已合成 {info.get('served')} 条，运行 {info.get('uptime')} 秒"
                  + (f"，显存峰值 {info['memory_mb']} MiB" if "memory_mb" in info else ""))
        summary["memory_mb"] = info.get("memory_mb")
        if s.synth_seconds:
            summary["audio_seconds"] = round(s.audio_seconds, 2)
            summary["rtf"] = round(s.audio_seconds / s.synth_seconds, 2)
            summary["rtf_wall"] = round(s.audio_seconds / s.wall_seconds, 2)
            log(f"共合成 {s.audio_seconds:.1f} 秒音频；实时倍数 {summary['rtf']}（模型），"
                f"{summary['rtf_wall']}（含传输）")
        # 结束
        t = time.time()
        if a.end == "quit":
            w.send({"op": "quit"})
            code = w.wait(30)
            rep.check("收到 quit 后退出，退出码 0", code == 0, f"退出码 {code}，用时 {time.time() - t:.1f} 秒")
        else:
            # 先发一条长句不等回复，检验合成中途也能退出
            w.send({"id": "busy", "op": "synth", "text": T_LATIN * 6, "voice": voices[0]})
            time.sleep(0.3)
            if a.end == "close":
                w.proc.stdin.close()
                code = w.wait(30)
                rep.check("合成中途关闭标准输入后退出，退出码 0", code == 0, f"退出码 {code}，用时 {time.time() - t:.1f} 秒")
            else:
                w.kill()
                rep.check("合成中途杀掉启动的进程", True)
        if a.host or a.end != "quit":
            time.sleep(3)
            rest = leftover(a.host)
            rep.check(f"{a.host or '本机'}上没有残留的工作进程（S6）", not rest, "；".join(rest))
    except Exception as e:
        if not isinstance(e, RuntimeError):
            rep.check("自检过程", False, f"{type(e).__name__}：{e}")
    finally:
        w.kill()
    summary["passed"] = rep.passed
    summary["checks"] = rep.checks
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    log("全部通过" if rep.passed else "有检查没通过：" + "；".join(c["name"] for c in rep.checks if not c["passed"]))
    return 0 if rep.passed else 1


if __name__ == "__main__":
    sys.exit(main())
