"""连上本机某块卡上的 Ming 常驻服务，把标准输入输出接到它的套接字上；服务没起就先拉起。

用法（由 worker/ming/run.sh 启动）：run.sh connect --gpu 卡号 [拉起服务时的参数 …]
  --gpu N            用第 N 块卡（nvidia-smi 的序号）；套接字是 /tmp/zz-$USER/ming-devN.sock
  其余参数原样交给 server.py serve（--slots、--idle-minutes、--exact 等），只在拉起新服务时用。

调用方（zz 的 command 后端，例如 examples/speech-ming.sh 经 ssh）看到的就是一个讲 worker 协议的进程：
先收到就绪行（服务还在加载时等它加载完），之后按行收发。标准输入关闭时结束这个会话，服务继续常驻，
空闲超过 --idle-minutes 自己退出。拉起与连接用文件锁排队，同一块卡上不会起两个服务。
"""

from __future__ import annotations

import fcntl
import json
import os
import socket
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def say(msg):
    print(f"[ming-connect] {msg}", file=sys.stderr, flush=True)


def not_ready(msg):
    say(msg)
    sys.stdout.write(json.dumps({"ready": False, "error": msg}, ensure_ascii=False) + "\n")
    sys.stdout.flush()
    sys.exit(1)


def try_connect(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.connect(path)
        return s
    except OSError:
        s.close()
        return None


def tail(path, n=5):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return " / ".join(line.strip() for line in f.readlines()[-n:] if line.strip())
    except OSError:
        return ""


def ensure(gpu, rest):
    run_dir = os.environ.get("TMPDIR") or f"/tmp/zz-{os.getuid()}"
    os.makedirs(run_dir, mode=0o700, exist_ok=True)
    path = os.path.join(run_dir, f"ming-dev{gpu}.sock")
    s = try_connect(path)
    if s:
        return s
    lock = open(path + ".lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        s = try_connect(path)
        if s:
            return s
        if os.path.exists(path):
            os.unlink(path)
        logf = os.path.join(run_dir, f"ming-dev{gpu}.log")
        env = dict(os.environ, CUDA_VISIBLE_DEVICES=str(gpu))
        with open(logf, "ab") as lf:
            p = subprocess.Popen([os.path.join(HERE, "run.sh"), "serve", "--socket", path, *rest],
                                 stdin=subprocess.DEVNULL, stdout=lf, stderr=lf, env=env, start_new_session=True,
                                 cwd="/")
        say(f"第 {gpu} 块卡上没有服务，拉起一个（pid {p.pid}，日志 {logf}）")
        deadline = time.time() + 120
        while time.time() < deadline:
            s = try_connect(path)
            if s:
                return s
            if p.poll() is not None:
                not_ready(f"服务没起来（退出码 {p.returncode}）：{tail(logf)}")
            time.sleep(0.3)
        not_ready(f"服务两分钟内没有开始听连接：{tail(logf)}")
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()


def relay(s):
    def up():
        try:
            while True:
                b = os.read(0, 1 << 16)
                if not b:
                    break
                s.sendall(b)
        except OSError:
            pass
        try:
            s.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    threading.Thread(target=up, daemon=True).start()
    try:
        while True:
            b = s.recv(1 << 16)
            if not b:
                break
            view = memoryview(b)
            while view:
                n = os.write(1, view)
                view = view[n:]
    except OSError:
        pass


def main():
    args = sys.argv[1:]
    gpu = None
    rest = []
    i = 0
    while i < len(args):
        if args[i] == "--gpu" and i + 1 < len(args):
            gpu = args[i + 1]
            i += 2
            continue
        rest.append(args[i])
        i += 1
    if gpu is None or not gpu.isdigit():
        not_ready("要用 --gpu 卡号 指定用哪块卡")
    relay(ensure(int(gpu), rest))


if __name__ == "__main__":
    main()
