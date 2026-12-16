#!/usr/bin/env python3
"""真真的配音工作进程。

协议见 docs/设计.md 第 4.2 节：按行传 JSON。就绪后先写一行 {"ready": true, …}，之后逐条处理
synth、info、quit 请求，回复与请求同序。标准输入关闭或收到 quit 时立即退出，合成中途也一样；
超过 --max-minutes 由看门狗结束进程。

模型：Kokoro-82M-v1.1-zh（Apache-2.0），选型理由见 docs/配音选型.md。

本进程只做模型自身需要的文字处理（分词、注音、变调、标点映射、过长句子的切分），不做数字转汉字等
读法处理（那由 zz 的读法处理负责）。另外支持拼音标注：配音文字里写 “[行](hang2)”、
“[银行](yin2 hang2)” 这样的片段，方括号里的汉字按圆括号里的拼音（数字标调，5 为轻声，
一个汉字一个音节，用空格分开）去读。

标准输出只留给协议；所有日志与第三方库的输出都改到标准错误。
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import queue
import re
import signal
import socket
import sys
import threading
import time
import wave

# 第三方库在导入时可能往标准输出打印东西，所以最先把标准输出接管下来。
_PROTO_FD = os.dup(1)
os.dup2(2, 1)
sys.stdout = sys.stderr

MODEL_REPO = "hexgrad/Kokoro-82M-v1.1-zh"
MODEL_REVISION = "01e7505bd6a7a2ac4975463114c3a7650a9f7218"
MODEL_NAME = "Kokoro-82M-v1.1-zh"
SAMPLE_RATE = 24000
FRAME_SAMPLES = 600  # 时长预测的一帧对应的采样点数（24000 / 40）
MAX_PHONEMES = 400  # 模型上限 510，留出余量；超过时在标点处切开
DEFAULT_SEED = 1234
EXIT_WATCHDOG = 3
EXIT_LOAD_FAILED = 2

_write_lock = threading.Lock()


def log(msg: str) -> None:
    print(f"[配音工作进程] {msg}", file=sys.stderr, flush=True)


def send(obj: dict) -> None:
    """向协议通道写一行 JSON。对方已经断开时直接退出。"""
    data = (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    with _write_lock:
        try:
            view = memoryview(data)
            while view:
                n = os.write(_PROTO_FD, view)
                view = view[n:]
        except (BrokenPipeError, OSError):
            os._exit(0)


# ---------------------------------------------------------------- 退出保障


def install_exit_guards(max_minutes: float) -> None:
    def watchdog() -> None:
        log(f"运行超过 {max_minutes:g} 分钟，看门狗结束进程")
        os._exit(EXIT_WATCHDOG)

    if max_minutes > 0:
        t = threading.Timer(max_minutes * 60, watchdog)
        t.daemon = True
        t.start()

    def on_signal(signum, _frame):
        log(f"收到信号 {signum}，退出")
        os._exit(0)

    for s in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT, signal.SIGPIPE):
        signal.signal(s, on_signal)

    # 父进程（ssh 会话里的外壳）没了也跟着退出，作为标准输入关闭之外的第二道保障。
    try:
        import ctypes

        libc = ctypes.CDLL("libc.so.6", use_errno=True)
        PR_SET_PDEATHSIG = 1
        libc.prctl(PR_SET_PDEATHSIG, signal.SIGKILL)
        if os.getppid() == 1:
            os._exit(0)
    except Exception:
        pass


def start_reader(requests: "queue.Queue[dict]") -> None:
    """在单独的线程里读标准输入：读到结束或 quit 立即退出整个进程。"""

    def run() -> None:
        stdin = sys.stdin.buffer
        while True:
            line = stdin.readline()
            if not line:
                log("标准输入已关闭，退出")
                os._exit(0)
            line = line.strip()
            if not line:
                continue
            try:
                req = json.loads(line.decode("utf-8"))
                if not isinstance(req, dict):
                    raise ValueError("请求必须是 JSON 对象")
            except Exception as e:
                requests.put({"op": "_bad", "error": f"请求不是合法的 JSON 对象：{e}"})
                continue
            if req.get("op") == "quit":
                log("收到 quit，退出")
                os._exit(0)
            requests.put(req)

    threading.Thread(target=run, name="读标准输入", daemon=True).start()


# ---------------------------------------------------------------- 设备


def pick_device(kind: str, memory_fraction: float):
    import torch

    if kind == "cpu":
        return torch.device("cpu"), "cpu"
    if not torch.cuda.is_available():
        raise RuntimeError("要求用 CUDA，但这台机器上 PyTorch 找不到可用的显卡")
    dev = torch.device("cuda:0")
    name = torch.cuda.get_device_name(0)
    major, minor = torch.cuda.get_device_capability(0)
    arches = torch.cuda.get_arch_list()
    # 同一大版本、不高于本卡小版本的内核都能运行（例如 sm_60 的内核可在 sm_61 上运行）。
    ok = any(a.startswith("sm_") and len(a) >= 5 and int(a[3:-1]) == major and int(a[-1]) <= minor for a in arches)
    if not ok:
        raise RuntimeError(f"这版 PyTorch（{torch.__version__}，内核 {' '.join(arches)}）不支持本卡 {name}（算力 {major}.{minor}）")
    try:
        x = torch.arange(4, device=dev, dtype=torch.float32)
        assert float((x * 2).sum().item()) == 12.0
    except Exception as e:
        raise RuntimeError(f"显卡 {name}（算力 {major}.{minor}）上的试算失败：{e}") from e
    if 0 < memory_fraction < 1:
        torch.cuda.set_per_process_memory_fraction(memory_fraction, 0)
    return dev, f"cuda:0 {name}"


# ---------------------------------------------------------------- 注音（G2P）

_PINYIN_MARK = re.compile(r"\[([^\[\]()]+)\]\(([A-Za-züÜv:0-9 ]+)\)")
_DIGIT = re.compile(r"\d")
# 与 misaki 的 ZHG2P.map_punctuation 相同的替换，但逐字进行，以便保留字符对应关系
_PUNCT = {"、": ", ", "，": ", ", "。": ". ", "．": ". ", "！": "! ", "：": ": ", "；": "; ", "？": "? ",
          "«": " “", "»": "” ", "《": " “", "》": "” ", "「": " “", "」": "” ", "【": " “", "】": "” ",
          "（": " (", "）": ") "}
_LATIN = re.compile(r"([A-Za-z][A-Za-z'\-]*(?:[ ]+[A-Za-z][A-Za-z'\-]*)*)")
_HAN = re.compile(r"[\u3400-\u9fff]")


class ChunkPlan:
    """一段送进模型的音素串，以及每个音素（按输入编号计）对应的配音文字字符序号。"""

    def __init__(self) -> None:
        self.ps = ""  # 音素串（含模型词表外、会被丢掉的符号）
        self.owner: list[int] = []  # 与 ps 逐个对应：所属字符序号，-1 表示不属于任何字符（停顿、空格）

    def add(self, phonemes: str, owners: list[int]) -> None:
        assert len(phonemes) == len(owners)
        self.ps += phonemes
        self.owner.extend(owners)


class KokoroZh:
    """Kokoro 中文模型的封装：注音、切分、合成、逐字时间戳。"""

    def __init__(self, device, home_hint: str | None = None) -> None:
        import torch
        from huggingface_hub import snapshot_download
        from kokoro import KModel, KPipeline
        from misaki.zh_frontend import ZH_MAP, ZHFrontend
        from pypinyin.contrib.tone_convert import to_finals_tone3, to_initials
        import cn2an

        self.cn2an = cn2an
        self.chars_valid = True

        self.torch = torch
        self.device = device
        root = snapshot_download(MODEL_REPO, revision=MODEL_REVISION, local_files_only=True)
        self.root = root
        self.model = KModel(repo_id=MODEL_REPO, config=os.path.join(root, "config.json"),
                            model=os.path.join(root, "kokoro-v1_1-zh.pth")).to(device).eval()
        self.vocab = self.model.vocab
        vdir = os.path.join(root, "voices")
        self.voice_files = {f[:-3]: os.path.join(vdir, f) for f in sorted(os.listdir(vdir))
                            if f.endswith(".pt") and f.startswith(("zf_", "zm_"))}
        self._packs: dict[str, object] = {}
        self.frontend = ZHFrontend(unk="")
        self.ZH_MAP = ZH_MAP
        self._to_initials = to_initials
        self._to_finals = to_finals_tone3
        # 拉丁字母词用英文注音（misaki 英文部分，内含 espeak-ng 兜底）。
        self.en = KPipeline(lang_code="a", repo_id=MODEL_REPO, model=False)

    # -- 音色

    def voices(self) -> list[str]:
        return list(self.voice_files)

    def pack(self, voice: str):
        if voice not in self._packs:
            f = self.voice_files.get(voice)
            if f is None:
                raise KeyError(voice)
            self._packs[voice] = self.torch.load(f, weights_only=True).to(self.device)
        return self._packs[voice]

    # -- 注音

    def _en_phonemes(self, word: str) -> str:
        try:
            return next(self.en(word)).phonemes or ""
        except StopIteration:
            return ""

    def _pinyin_phonemes(self, syllable: str) -> str:
        s = syllable.strip().lower().replace("ü", "v").replace("u:", "v")
        if not re.fullmatch(r"[a-z]+[1-5]", s):
            raise ValueError(f"拼音“{syllable}”要写成字母加声调数字（1～5，5 为轻声），例如 hang2")
        ini = self._to_initials(s, strict=True)
        fin = self._to_finals(s, strict=True, neutral_tone_with_five=True)
        if not fin:
            raise ValueError(f"无法识别的拼音“{syllable}”")
        if re.match(r"i\d", fin):
            if ini in ("z", "c", "s"):
                fin = "ii" + fin[1:]
            elif ini in ("zh", "ch", "sh", "r"):
                fin = "iii" + fin[1:]
        parts = ([ini] if ini else []) + [fin[:-1], fin[-1]]
        out = ""
        for p in parts:
            m = self.ZH_MAP.get(p)
            if m is None:
                raise ValueError(f"无法识别的拼音“{syllable}”")
            out += m
        return out

    @staticmethod
    def _split_syllables(ph: str) -> list[str]:
        """把一个词的音素按声调数字切成音节（每个音节以 1～5 结尾）。"""
        out, cur = [], ""
        for c in ph:
            cur += c
            if c in "12345":
                out.append(cur)
                cur = ""
        if cur:
            if out:
                out[-1] += cur
            else:
                out.append(cur)
        return out

    def _zh_piece(self, text: str, idx: list[int], plan: ChunkPlan) -> None:
        """中文片段（不含拉丁字母）：标点映射后交给 misaki 的中文前端。idx 是每个字符的序号（空白为 -1）。"""
        mapped, owners = "", []
        for c, i in zip(text, idx):
            m = _PUNCT.get(c, c)
            for mc in m:
                mapped += mc
                owners.append(i if not mc.isspace() else -1)
        # 去掉首尾空白，与 misaki 的做法一致
        lead = len(mapped) - len(mapped.lstrip())
        mapped, owners = mapped.strip(), owners[lead:lead + len(mapped.strip())]
        if not mapped:
            return
        _, tokens = self.frontend(mapped)
        pos = 0  # tokens 在 mapped 里的位置
        for tk in tokens:
            word = tk.text
            start = mapped.find(word, pos) if word else pos
            if start < 0:
                start = pos
            chars = [owners[k] for k in range(start, min(start + len(word), len(owners))) if owners[k] >= 0]
            pos = start + len(word)
            ph = tk.phonemes or ""
            if ph:
                sylls = self._split_syllables(ph) if _HAN.search(word) else [ph]
                if len(sylls) == len(chars) and chars:
                    for s, ci in zip(sylls, chars):
                        plan.add(s, [ci] * len(s))
                elif chars:
                    # 音节数与字数对不上（儿化等）：整词平均分给各字
                    n = len(ph)
                    owners_ph = [chars[min(len(chars) - 1, k * len(chars) // n)] for k in range(n)]
                    plan.add(ph, owners_ph)
                else:
                    plan.add(ph, [-1] * len(ph))
            ws = tk.whitespace or ""
            if ws:
                plan.add(ws, [-1] * len(ws))

    def _plain_piece(self, text: str, idx: list[int], plan: ChunkPlan) -> None:
        """一段不含拼音标注的文字：拉丁字母词与中文分开注音。"""
        if _DIGIT.search(text):
            # 模型的注音前端（misaki）自带 cn2an 数字转换；这里照它的做法，免得数字被读成乱码。
            # 正常情况下 zz 的读法处理已经把数字换成汉字，走不到这里。转换后字数会变，逐字时间戳作废。
            text = self.cn2an.transform(text, "an2cn")
            idx = [-1] * len(text)
            self.chars_valid = False
        pos = 0
        for m in _LATIN.finditer(text):
            if m.start() > pos:
                self._zh_piece(text[pos:m.start()], idx[pos:m.start()], plan)
            word = m.group(0)
            chars = [i for c, i in zip(word, idx[m.start():m.end()]) if not c.isspace() and i >= 0]
            ph = self._en_phonemes(word).strip()
            if ph:
                if plan.ps and not plan.ps.endswith(" "):
                    plan.add(" ", [-1])
                n = len(ph)
                plan.add(ph, [chars[min(len(chars) - 1, k * len(chars) // n)] if chars else -1 for k in range(n)])
                plan.add(" ", [-1])
            pos = m.end()
        if pos < len(text):
            self._zh_piece(text[pos:], idx[pos:], plan)

    def plan(self, text: str) -> list[ChunkPlan]:
        """把配音文字变成若干段音素串。字符序号按配音文字的非空白字符计。"""
        # 非空白字符的序号
        idx, n = [], 0
        for c in text:
            if c.isspace():
                idx.append(-1)
            else:
                idx.append(n)
                n += 1
        full = ChunkPlan()
        pos = 0
        for m in _PINYIN_MARK.finditer(text):
            if m.start() > pos:
                self._plain_piece(text[pos:m.start()], idx[pos:m.start()], full)
            hanzi = m.group(1)
            sylls = m.group(2).split()
            han_idx = [idx[m.start(1) + k] for k, c in enumerate(hanzi) if not c.isspace()]
            if len(sylls) != len(han_idx):
                raise ValueError(f"拼音标注“{m.group(0)}”的音节数（{len(sylls)}）与汉字数（{len(han_idx)}）不符")
            if full.ps and not full.ps.endswith(("/", " ")):
                full.add("/", [-1])
            for s, ci in zip(sylls, han_idx):
                ph = self._pinyin_phonemes(s)
                full.add(ph, [ci] * len(ph))
            if m.end() < len(text) and _HAN.match(text[m.end()]):
                full.add("/", [-1])
            # 标注里的方括号、圆括号与拼音本身也算配音文字的字符，但不发音
            pos = m.end()
        if pos < len(text):
            self._plain_piece(text[pos:], idx[pos:], full)
        self.nonspace_chars = n
        return self._cut(full)

    def _prepare(self, text: str) -> list[ChunkPlan]:
        self.chars_valid = True
        return self.plan(text)

    def _cut(self, full: ChunkPlan) -> list[ChunkPlan]:
        """音素串过长时在句末标点处切开，仍过长再在逗号处切开。"""
        ps = full.ps.strip()
        if not ps:
            return []
        if len(full.ps) <= MAX_PHONEMES:
            return [full]
        chunks, start = [], 0
        while start < len(full.ps):
            end = min(start + MAX_PHONEMES, len(full.ps))
            if end < len(full.ps):
                cut = -1
                for marks in (".!?;", ":,", " /"):
                    for k in range(end - 1, start + MAX_PHONEMES // 4, -1):
                        if full.ps[k] in marks:
                            cut = k + 1
                            break
                    if cut > 0:
                        break
                end = cut if cut > 0 else end
            c = ChunkPlan()
            c.add(full.ps[start:end], full.owner[start:end])
            if c.ps.strip():
                chunks.append(c)
            start = end
        return chunks

    # -- 合成

    @staticmethod
    def length_factor(n: int) -> float:
        """Kokoro 训练数据里长句少，长音素串会读得偏快；按官方示例的分段线性办法放慢。"""
        if n <= 83:
            return 1.0
        if n < 183:
            return 1.0 - (n - 83) / 500
        return 0.8

    def synth(self, text: str, voice: str, speed: float, seed: int, want_chars: bool):
        import numpy as np

        torch = self.torch
        chunks = self._prepare(text)
        want_chars = want_chars and self.chars_valid
        if not chunks:
            raise ValueError("配音文字里没有可以读出的内容")
        pack = self.pack(voice)
        torch.manual_seed(seed)
        if self.device.type == "cuda":
            torch.cuda.manual_seed_all(seed)
        audio_parts = []
        char_times: list[list[float] | None] = [None] * self.nonspace_chars
        offset = 0  # 已有音频的采样点数
        for ch in chunks:
            # 去掉模型词表外的符号，同时保留每个输入编号对应的字符
            ids_owner = [o for p, o in zip(ch.ps, ch.owner) if p in self.vocab]
            ps = "".join(p for p in ch.ps if p in self.vocab).strip()
            if not ps:
                continue
            # strip 可能去掉首尾空格，对应地去掉 owner
            raw = "".join(p for p in ch.ps if p in self.vocab)
            lead = len(raw) - len(raw.lstrip())
            ids_owner = ids_owner[lead:lead + len(ps)]
            factor = self.length_factor(len(ps)) * speed
            ref_s = pack[len(ps) - 1]
            out = self.model(ps, ref_s, factor, return_output=True)
            wav = out.audio.detach().cpu().numpy().astype(np.float32)
            dur = out.pred_dur.detach().cpu().numpy().astype(np.int64)
            if want_chars and len(dur) == len(ids_owner) + 2:
                # dur[0] 与 dur[-1] 是首尾标记
                t = offset + int(dur[0]) * FRAME_SAMPLES
                for d, o in zip(dur[1:-1], ids_owner):
                    t2 = t + int(d) * FRAME_SAMPLES
                    if o >= 0:
                        s0, s1 = t / SAMPLE_RATE, t2 / SAMPLE_RATE
                        if char_times[o] is None:
                            char_times[o] = [s0, s1]
                        else:
                            char_times[o][1] = s1
                    t = t2
            audio_parts.append(wav)
            offset += len(wav)
        if not audio_parts:
            raise ValueError("配音文字里没有可以读出的内容")
        wav = np.concatenate(audio_parts)
        chars = None
        if want_chars:
            # 不发音的字符（标点、标注符号）记为与前一个字符末尾重合的零长区间
            chars = []
            last = 0.0
            for ct in char_times:
                if ct is None:
                    chars.append({"start": round(last, 3), "end": round(last, 3)})
                else:
                    chars.append({"start": round(ct[0], 3), "end": round(ct[1], 3)})
                    last = ct[1]
        return wav, chars


# ---------------------------------------------------------------- 主循环


def to_wav_b64(wav) -> str:
    import numpy as np

    pcm = (np.clip(wav, -1.0, 1.0) * 32767.0).round().astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def handle_synth(engine: KokoroZh, req: dict) -> dict:
    rid = req.get("id")
    text = req.get("text")
    if not isinstance(text, str) or not text.strip():
        return {"id": rid, "ok": False, "error": "缺少配音文字（text）"}
    voice = req.get("voice")
    if not isinstance(voice, str) or voice not in engine.voice_files:
        return {"id": rid, "ok": False, "error": f"没有这个音色：{voice!r}；可用的音色见就绪行的 voices"}
    speed = req.get("speed", 1.0)
    if not isinstance(speed, (int, float)) or isinstance(speed, bool) or not (0.5 <= speed <= 2.0):
        return {"id": rid, "ok": False, "error": f"语速（speed）要在 0.5 到 2.0 之间，收到 {speed!r}"}
    seed = req.get("seed", DEFAULT_SEED)
    if not isinstance(seed, int) or isinstance(seed, bool):
        return {"id": rid, "ok": False, "error": f"种子（seed）要是整数，收到 {seed!r}"}
    want_chars = req.get("chars", True) is not False
    t0 = time.time()
    try:
        wav, chars = engine.synth(text, voice, float(speed), seed, want_chars)
    except ValueError as e:
        return {"id": rid, "ok": False, "error": str(e)}
    except Exception as e:  # 显存不足等
        msg = str(e).strip().splitlines()[0] if str(e).strip() else type(e).__name__
        if "out of memory" in msg.lower():
            msg = f"显存不足：{msg}"
        return {"id": rid, "ok": False, "error": f"合成失败：{msg}"}
    reply = {"id": rid, "ok": True, "sample_rate": SAMPLE_RATE,
             "duration": round(len(wav) / SAMPLE_RATE, 3), "audio": to_wav_b64(wav)}
    if chars is not None:
        reply["chars"] = chars
    reply["seconds"] = round(time.time() - t0, 3)
    return reply


def main() -> int:
    ap = argparse.ArgumentParser(description="真真的配音工作进程（协议见 docs/设计.md 第 4.2 节）")
    ap.add_argument("--device", choices=["cuda", "cpu"], default="cuda", help="用显卡还是处理器（默认 cuda）")
    ap.add_argument("--max-minutes", type=float, default=30.0, help="最长运行分钟数，超过就退出（默认 30，0 表示不限）")
    ap.add_argument("--memory-fraction", type=float, default=0.8, help="最多占用显存的比例（默认 0.8）")
    ap.add_argument("--threads", type=int, default=0, help="处理器线程数（默认由 PyTorch 决定）")
    args = ap.parse_args()

    install_exit_guards(args.max_minutes)
    requests: "queue.Queue[dict]" = queue.Queue()
    start_reader(requests)

    t0 = time.time()
    try:
        import torch

        if args.threads > 0:
            torch.set_num_threads(args.threads)
        torch.backends.cudnn.benchmark = False
        torch.backends.cudnn.deterministic = True
        device, device_desc = pick_device(args.device, args.memory_fraction)
        engine = KokoroZh(device)
        # 预热一次，让首条请求的耗时正常
        engine.synth("你好。", engine.voices()[0], 1.0, DEFAULT_SEED, False)
    except Exception as e:
        msg = str(e).strip() or type(e).__name__
        log(f"加载失败：{msg}")
        send({"ready": False, "error": f"加载失败：{msg}"})
        return EXIT_LOAD_FAILED
    load_seconds = round(time.time() - t0, 2)
    send({"ready": True, "model": MODEL_NAME, "voices": engine.voices(), "sample_rate": SAMPLE_RATE,
          "device": device_desc, "load_seconds": load_seconds, "pinyin": True,
          "host": socket.gethostname().split(".")[0]})
    log(f"就绪：{MODEL_NAME}，{device_desc}，加载 {load_seconds} 秒")

    started = time.time()
    served = 0
    while True:
        req = requests.get()
        op = req.get("op")
        if op == "synth":
            reply = handle_synth(engine, req)
            served += 1
        elif op == "info":
            reply = {"ok": True, "op": "info", "model": MODEL_NAME, "revision": MODEL_REVISION,
                     "voices": engine.voices(), "sample_rate": SAMPLE_RATE, "device": device_desc,
                     "load_seconds": load_seconds, "uptime": round(time.time() - started, 1),
                     "served": served, "pinyin": True, "max_minutes": args.max_minutes}
            if device.type == "cuda":
                import torch

                reply["memory_mb"] = round(torch.cuda.max_memory_allocated() / 2**20)
        elif op == "_bad":
            reply = {"ok": False, "error": req["error"]}
        else:
            reply = {"ok": False, "error": f"不认识的请求类型：{op!r}（只有 synth、info、quit）"}
        if "id" in req and "id" not in reply:
            reply = {"id": req["id"], **reply}
        send(reply)


if __name__ == "__main__":
    sys.exit(main())
