#!/usr/bin/env python3
"""Ming 配音服务的自检与测速（只用标准库）。

用法：selftest.py [--lines 句子.json] [--repeat N] [--voice 灵心恬_中性] [--out 目录] -- 启动命令 参数…
  启动命令是任何讲 worker 协议的进程：worker/ming/run.sh stdio …、经 ssh 的 run.sh connect --gpu N 等。

做的事：等就绪行 → 按就绪行的 window 同时发请求（默认几句自带的测试句；--lines 给 [{"id","text"}…]）→
收齐回复，检查音频（WAV、采样率、时长）、拼音标注的替换 → 标准输出一个 JSON：passed、ready_seconds、
audio_seconds、wall_seconds、rtf（音频秒数 / 墙钟秒数，从发出第一句算起）、每句的结果。
--out 存下每句的 WAV 与回复（不含音频）。退出码：0 通过，1 有检查没通过，2 用法错误。
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import subprocess
import sys
import threading
import time
import wave

TESTS = [
    {"id": "t1", "text": "这家银[行](hang2)的[行](hang2)长表示，[重](chong2)新[调](tiao2)整利率还需要[长](chang2)时间的观察。"},
    {"id": "t2", "text": "今天的新闻就到这里。"},
    {"id": "t3", "text": "据报道，两国外长在会谈中同意继续推进经贸合作，并就地区安全问题交换了意见。"},
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lines")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--voice", default="灵心恬_中性")
    ap.add_argument("--seed", type=int, default=1234)
    ap.add_argument("--out")
    ap.add_argument("--timeout", type=float, default=900)
    ap.add_argument("--info", action="store_true", help="最后取一次服务的统计（info）")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd[:1] == ["--"] else a.cmd
    if not cmd:
        ap.error("要在 -- 后面给启动命令")
    lines = json.load(open(a.lines, encoding="utf-8")) if a.lines else TESTS
    reqs = []
    for r in range(a.repeat):
        for ln in lines:
            rid = ln["id"] if a.repeat == 1 else f"{ln['id']}-{r + 1}"
            reqs.append({"id": rid, "op": "synth", "text": ln["text"], "voice": a.voice, "speed": 1.0,
                         "seed": a.seed})
    if a.out:
        os.makedirs(a.out, exist_ok=True)

    t0 = time.time()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    timer = threading.Timer(a.timeout, p.kill)
    timer.start()
    checks = []

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print(f"[自检] {'通过' if ok else '没通过'}：{name}{('（' + detail + '）') if detail else ''}", file=sys.stderr,
              flush=True)

    def send(obj):
        p.stdin.write((json.dumps(obj, ensure_ascii=False) + "\n").encode())
        p.stdin.flush()

    def read():
        line = p.stdout.readline()
        if not line:
            raise EOFError("对端关闭")
        return json.loads(line)

    result = {"passed": False}
    try:
        ready = read()
        result["ready_seconds"] = round(time.time() - t0, 2)
        result["ready"] = {k: v for k, v in ready.items() if k != "voices"}
        check("就绪", ready.get("ready") is True, ready.get("error", ""))
        if not ready.get("ready"):
            raise SystemExit
        check("音色表里有所用音色", a.voice in ready.get("voices", []))
        window = max(1, int(ready.get("window", 1)))
        rate = ready.get("sample_rate")
        t1 = time.time()
        sent, got = 0, {}
        while len(got) < len(reqs):
            while sent < len(reqs) and sent - len(got) < window:
                send(reqs[sent])
                sent += 1
            rep = read()
            if rep.get("id") is None:
                check("回复带 id", False, json.dumps(rep, ensure_ascii=False)[:200])
                break
            rep["_t"] = round(time.time() - t1, 3)
            got[rep["id"]] = rep
        wall = time.time() - t1
        audio = 0.0
        items = []
        for q in reqs:
            rep = got.get(q["id"], {})
            item = {k: v for k, v in rep.items() if k != "audio"}
            if rep.get("ok"):
                raw = base64.b64decode(rep["audio"])
                with wave.open(io.BytesIO(raw)) as w:
                    dur = w.getnframes() / w.getframerate()
                    good = w.getframerate() == rate and w.getnchannels() == 1 and abs(dur - rep["duration"]) < 0.05
                if not good:
                    check(f"{q['id']} 的音频与回复相符", False)
                audio += dur
                if a.out:
                    open(os.path.join(a.out, f"{q['id']}.wav"), "wb").write(raw)
            items.append(item)
        bad = [i for i in items if not i.get("ok")]
        check("每句都合成成功", not bad, "; ".join(f"{i.get('id')}: {i.get('error')}" for i in bad)[:500])
        t1r = got.get("t1") or got.get("t1-1")
        if t1r and t1r.get("ok") and not a.lines:
            subs = t1r.get("substitutions", [])
            check("拼音标注换成同音字", any(s.get("said") == "航" for s in subs) and "[" not in t1r.get("said", "["),
                  t1r.get("said", ""))
        if a.info:
            send({"op": "info", "id": "info"})
            result["info"] = read()
        result.update({"audio_seconds": round(audio, 2), "wall_seconds": round(wall, 2),
                       "rtf": round(audio / wall, 2) if wall > 0 else None, "items": items})
        if a.out:
            json.dump(items, open(os.path.join(a.out, "replies.json"), "w"), ensure_ascii=False, indent=1)
        try:
            send({"op": "quit"})
            p.stdin.close()
        except OSError:
            pass
        p.wait(timeout=60)
    except (EOFError, ValueError, OSError, subprocess.TimeoutExpired, SystemExit) as e:
        if not isinstance(e, SystemExit):
            check("会话正常", False, f"{type(e).__name__}: {e}")
        p.kill()
    finally:
        timer.cancel()
    result["checks"] = checks
    result["passed"] = bool(checks) and all(c["ok"] for c in checks)
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
