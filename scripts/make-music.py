#!/usr/bin/env python3
"""真真的起步曲库（H1）：用 numpy 合成新闻类、节奏克制的片头曲、转场音效、铺底与片尾曲，
写成 48 kHz 立体声 WAV，连同 music.json 放进音乐库目录（默认 $ZZ_HOME/music，不进仓库）。

    python3 scripts/make-music.py [--out 目录] [--variants 2] [--bed-seconds 64] [--no-measure]

听感：柔和的和弦铺垫（多个略微失谐的谐波合成音，高次谐波递减，没有纯正弦或方波）、慢起慢收、
电钢琴似的短旋律、低音与很轻的拨弦律动；转场音效是一个短促上扬的过渡音；铺底很素、可以无缝循环
（音符与混响都按环形处理）。都是程序合成的示例，许可写“自制，CC0”，待人试听后替换。

有 ffmpeg 时顺便量出每首的响度（LUFS）写进 music.json；--no-measure 时不写，由 zz 混音前自己量并缓存。
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import wave
import zlib

import numpy as np

SR = 48000
TAU = 2 * np.pi
LICENSE = "自制，CC0"
AUTHOR = "真真示例曲库"
NOTE = "程序合成的示例，待人试听替换"


def hz(midi):
    return 440.0 * 2.0 ** ((midi - 69) / 12.0)


def rng_for(name):
    return np.random.default_rng(zlib.crc32(name.encode("utf-8")))


def envelope(n, attack, release, sustain_until=None, curve=2.0):
    """升余弦起音、指数般的收尾；sustain_until 之后开始收（秒，默认到末尾前 release 秒）。"""
    t = np.arange(n) / SR
    total = n / SR
    rel_start = total - release if sustain_until is None else sustain_until
    env = np.ones(n)
    if attack > 0:
        a = np.clip(t / attack, 0, 1)
        env *= 0.5 - 0.5 * np.cos(np.pi * a)
    if release > 0:
        r = np.clip((t - rel_start) / release, 0, 1)
        env *= (1 - r) ** curve
    return env


def pan2(sig, pan):
    """等功率声像：pan 0 左、0.5 中、1 右。"""
    return np.stack([sig * np.cos(pan * np.pi / 2), sig * np.sin(pan * np.pi / 2)], axis=1)


def pad_note(rng, midi, dur, amp, attack=1.2, release=2.0, bright=7.0, detune=7.0):
    """铺垫音：三个略微失谐的谐波合成音（谐波按 1/k^1.15 与指数递减），分在左中右，带很慢的起伏。"""
    n = int((dur + release) * SR)
    t = np.arange(n) / SR
    out = np.zeros((n, 2))
    f0 = hz(midi)
    for cents, pan in ((-detune, 0.15), (0.0, 0.5), (detune, 0.85)):
        f = f0 * 2 ** (cents / 1200)
        sig = np.zeros(n)
        k = 1
        while k <= 14 and k * f < 9000:
            w = k**-1.15 * np.exp(-(k - 1) / bright)
            sig += w * np.sin(TAU * f * k * t + rng.uniform(0, TAU))
            k += 1
        out += pan2(sig, pan)
    lfo = 1 + 0.06 * np.sin(TAU * rng.uniform(0.12, 0.22) * t + rng.uniform(0, TAU))
    env = envelope(n, attack, release, sustain_until=dur)
    return out * (env * lfo * amp / 3)[:, None]


def ep_note(rng, midi, dur, amp, decay=1.4, pan=0.5, index=1.6):
    """电钢琴似的音（调频合成：调制深度随时间减小，另有一点钟声泛音）。"""
    n = int(dur * SR)
    t = np.arange(n) / SR
    f = hz(midi)
    idx = index * np.exp(-t / 0.3) + 0.25
    sig = np.sin(TAU * f * t + idx * np.sin(TAU * f * t))
    sig += 0.12 * np.exp(-t / 0.15) * np.sin(TAU * f * 4.0 * t + 0.6 * np.sin(TAU * f * 7.0 * t))
    env = np.minimum(t / 0.004, 1) * np.exp(-t / decay)
    env *= envelope(n, 0, min(0.3, dur / 3))
    return pan2(sig * env * amp, pan)


def bass_note(rng, midi, dur, amp, attack=0.08, release=0.6):
    n = int((dur + release) * SR)
    t = np.arange(n) / SR
    f = hz(midi)
    sig = np.sin(TAU * f * t) + 0.3 * np.sin(TAU * 2 * f * t + 0.3) + 0.08 * np.sin(TAU * 3 * f * t + 0.7)
    env = envelope(n, attack, release, sustain_until=dur)
    return pan2(sig * env * amp, 0.5)


def fft_band(x, lo, hi):
    """频域里的带通（两头平滑过渡），整段一次做完。"""
    n = len(x)
    spec = np.fft.rfft(x, axis=0)
    f = np.fft.rfftfreq(n, 1 / SR)
    g = np.ones_like(f)
    if lo > 0:
        g *= 1 / (1 + (lo / np.maximum(f, 1e-3)) ** 4)
    if hi > 0:
        g *= 1 / (1 + (f / hi) ** 4)
    if spec.ndim == 2:
        g = g[:, None]
    return np.fft.irfft(spec * g, n=n, axis=0)


def riser(rng, dur, f0, f1, amp):
    """短促上扬：频率按指数滑升的柔和谐波音，加一层滤过的噪声，越来越响，到头收住。"""
    n = int(dur * SR)
    t = np.arange(n) / SR
    freq = f0 * (f1 / f0) ** (t / dur)
    phase = TAU * np.cumsum(freq) / SR
    tone = np.sin(phase) + 0.35 * np.sin(2 * phase + 0.4) + 0.12 * np.sin(3 * phase + 1.1)
    noise = fft_band(rng.standard_normal((n, 2)), 1500, 7000)
    noise /= np.max(np.abs(noise)) + 1e-9
    grow = (t / dur) ** 2.2
    cut = np.clip((dur - t) / 0.04, 0, 1)
    env = grow * cut
    out = pan2(tone * 0.6, 0.5) + noise * 0.25
    return out * (env * amp)[:, None]


def reverb(rng, x, seconds=2.2, wet=0.28, circular=False):
    """卷积混响：左右各一段按指数衰减、高频衰减更快的噪声。circular 时按环形卷积（循环的铺底用）。"""
    n_ir = int(seconds * SR)
    t = np.arange(n_ir) / SR
    ir = rng.standard_normal((n_ir, 2)) * np.exp(-6.9 * t / seconds)[:, None]
    ir = fft_band(ir, 150, 6000)
    ir[: int(0.015 * SR)] = 0
    ir /= np.sqrt(np.sum(ir**2, axis=0, keepdims=True)) + 1e-12
    n = len(x)
    if circular:
        size = n
        if n_ir > n:
            ir = ir[:n]
    else:
        size = n + n_ir
    X = np.fft.rfft(x, n=size, axis=0)
    H = np.fft.rfft(ir, n=size, axis=0)
    y = np.fft.irfft(X * H, n=size, axis=0)
    if circular:
        return x + wet * y
    out = np.zeros((size, 2))
    out[:n] += x
    return out + wet * y


class Buffer:
    """按秒放音符的立体声缓冲；loop 时超出末尾的部分绕回开头（无缝循环）。"""

    def __init__(self, seconds, loop=False):
        self.n = int(round(seconds * SR))
        self.loop = loop
        self.x = np.zeros((self.n + (0 if loop else 10 * SR), 2))

    def add(self, sig, at):
        i = int(round(at * SR))
        if self.loop:
            i %= self.n
            while len(sig) > 0:
                k = min(len(sig), self.n - i)
                self.x[i : i + k] += sig[:k]
                sig = sig[k:]
                i = 0
        else:
            self.x[i : i + len(sig)] += sig

    def take(self):
        return self.x[: self.n] if self.loop else self.x


def finish(x, peak_db=-3.0, fade_in=0.02, fade_out=0.5, trim=True):
    x = fft_band(x, 30, 0)
    if trim:
        # 去掉末尾几乎无声的部分。
        level = np.max(np.abs(x), axis=1)
        idx = np.nonzero(level > 10 ** (-70 / 20) * np.max(level))[0]
        if len(idx):
            x = x[: idx[-1] + 1]
    n = len(x)
    if fade_in > 0:
        k = min(n, int(fade_in * SR))
        x[:k] *= (0.5 - 0.5 * np.cos(np.pi * np.arange(k) / k))[:, None]
    if fade_out > 0:
        k = min(n, int(fade_out * SR))
        x[n - k :] *= (0.5 + 0.5 * np.cos(np.pi * np.arange(k) / k))[:, None]
    peak = np.max(np.abs(x)) + 1e-12
    return x * (10 ** (peak_db / 20) / peak)


def write_wav(path, x, rng):
    dither = (rng.random(x.shape) - rng.random(x.shape)) / 32768
    pcm = np.clip(np.round((x + dither) * 32767), -32768, 32767).astype("<i2")
    tmp = path + ".part"
    with wave.open(tmp, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())
    os.replace(tmp, path)


# ───────────────────────────── 曲子 ─────────────────────────────
# 和弦按 D 大调写（MIDI 音高），别的调整体移调。


def chords_d():
    return {
        "I": [57, 62, 64, 66],  # D（加九）：A3 D4 E4 F#4
        "vi": [59, 62, 66, 69],  # Bm7
        "IV": [55, 59, 62, 66],  # Gmaj7
        "V": [57, 62, 64, 67],  # A7sus4
        "Vs2": [57, 59, 64, 69],  # A（挂二）
        "Iend": [57, 62, 66, 69],  # D
    }


BASS = {"I": 38, "vi": 35, "IV": 43, "V": 45, "Vs2": 45, "Iend": 38}


def theme(name, shift):
    """片头曲（约 9 秒，最后 1.5 秒淡出）：和弦铺垫慢起，上扬的短旋律，很轻的拨弦律动，收在主和弦上。"""
    rng = rng_for(name)
    beat = 0.5
    ch = chords_d()
    buf = Buffer(8.0)
    prog = [("I", 0), ("vi", 4), ("IV", 8), ("V", 12), ("Iend", 14)]
    for i, (c, b) in enumerate(prog):
        end = prog[i + 1][1] if i + 1 < len(prog) else 18
        dur = (end - b) * beat
        last = c == "Iend"
        for k, m in enumerate(ch[c]):
            buf.add(pad_note(rng, m + shift, dur + 0.25, 0.16, attack=1.4 if b == 0 else 0.35, release=1.6 if last else 0.6), b * beat)
        buf.add(bass_note(rng, BASS[c] + shift, dur, 0.12, attack=0.6 if b == 0 else 0.06), b * beat)
    # 拨弦律动：八分音符的分解和弦，渐强进来，最后一小节变稀。
    for step in range(4, 28):
        b = step * 0.5
        c = [c for c, s in prog if s <= b][-1]
        notes = ch[c] + [ch[c][1] + 12]
        m = notes[[0, 2, 1, 3, 4, 2][step % 6]] + 12
        vel = 0.05 * min(1.0, (step - 3) / 6) * (0.6 if step >= 24 else 1.0)
        if step >= 24 and step % 2:
            continue
        buf.add(ep_note(rng, m + shift, 0.45, vel, decay=0.18, pan=0.3 + 0.4 * ((step % 4) / 3), index=0.9), b * beat)
    # 旋律：上扬的短句，最后一个音落在主和弦的三音上。
    motif = [(2, 66, 1.2), (3, 69, 1.0), (4, 71, 2.0), (6, 69, 1.0), (7, 66, 1.0), (8, 67, 1.6), (10, 66, 1.0), (11, 64, 1.0), (12, 64, 2.0), (14, 66, 4.0)]
    for b, m, d in motif:
        buf.add(ep_note(rng, m + shift + 12, d * beat + 1.0, 0.11, decay=1.1, pan=0.55), b * beat)
    x = reverb(rng, buf.take(), seconds=2.4, wet=0.3)
    x = x[: int(9.0 * SR)]
    return finish(x, fade_in=0.05, fade_out=1.5, trim=False)


def sting(name, shift):
    """转场音效（约 1.8 秒）：0.7 秒的上扬过渡音，落在一个轻的和弦与两个钟声似的音上。"""
    rng = rng_for(name)
    buf = Buffer(1.0)
    land = 0.7
    buf.add(riser(rng, land, hz(57 + shift), hz(81 + shift), 0.22), 0.0)
    for i, m in enumerate([69, 74, 78]):
        buf.add(ep_note(rng, m + shift, 0.4, 0.05 + 0.02 * i, decay=0.15, pan=0.35 + 0.15 * i, index=0.8), 0.25 + 0.15 * i)
    for m in chords_d()["Iend"]:
        buf.add(pad_note(rng, m + shift, 0.25, 0.2, attack=0.03, release=0.8, bright=3.0), land)
    buf.add(ep_note(rng, 78 + shift, 1.1, 0.16, decay=0.5, pan=0.4), land)
    buf.add(ep_note(rng, 81 + shift, 1.1, 0.11, decay=0.5, pan=0.6), land + 0.02)
    buf.add(bass_note(rng, 38 + shift, 0.2, 0.12, attack=0.01, release=0.7), land)
    x = reverb(rng, buf.take(), seconds=1.4, wet=0.25)
    x = x[: int(1.85 * SR)]
    return finish(x, fade_in=0.005, fade_out=0.35, trim=False)


def bed(name, shift, seconds):
    """铺底（可以无缝循环）：四个和弦各 8 秒的铺垫，偶尔一个很轻的电钢琴音，音符与混响都按环形处理。"""
    rng = rng_for(name)
    bar = 8.0
    bars = max(2, int(round(seconds / bar)))
    buf = Buffer(bars * bar, loop=True)
    ch = chords_d()
    prog = ["I", "vi", "IV", "Vs2"]
    for i in range(bars):
        c = prog[i % 4]
        for m in ch[c]:
            buf.add(pad_note(rng, m + shift, bar + 0.5, 0.12, attack=2.5, release=3.0, bright=4.5, detune=5.0), i * bar)
        buf.add(bass_note(rng, BASS[c] + 12 + shift, bar, 0.08, attack=2.0, release=2.5), i * bar)
        for j, off in enumerate((2.0, 6.0)):
            m = ch[c][(i + j) % 4] + 12
            buf.add(ep_note(rng, m + shift, 3.0, 0.035, decay=1.6, pan=0.3 + 0.4 * j), i * bar + off)
    x = reverb(rng, buf.take(), seconds=3.0, wet=0.35, circular=True)
    x = fft_band(x, 30, 0)
    return x * (10 ** (-3 / 20) / (np.max(np.abs(x)) + 1e-12))


def outro(name, shift):
    """片尾曲（约 12 秒）：放慢的和弦进行，旋律下行，回到主和弦，慢慢收。"""
    rng = rng_for(name)
    ch = chords_d()
    buf = Buffer(12.0)
    prog = [("IV", 0.0, 2.0), ("V", 2.0, 2.0), ("vi", 4.0, 2.0), ("IV", 6.0, 2.0), ("Iend", 8.0, 4.0)]
    for c, t0, d in prog:
        last = c == "Iend"
        for m in ch[c]:
            buf.add(pad_note(rng, m + shift, d + 0.3, 0.15, attack=1.2 if t0 == 0 else 0.5, release=3.5 if last else 0.8), t0)
        buf.add(bass_note(rng, BASS[c] + shift, d, 0.12, attack=0.5 if t0 == 0 else 0.1, release=2.5 if last else 0.4), t0)
    motif = [(0.5, 74, 1.5), (2.0, 73, 1.0), (3.0, 71, 1.0), (4.0, 69, 1.5), (5.5, 66, 0.5), (6.0, 67, 2.0), (8.0, 66, 4.0)]
    for t0, m, d in motif:
        buf.add(ep_note(rng, m + shift + 12, d + 1.2, 0.1, decay=1.4, pan=0.55), t0)
    for i, t0 in enumerate((8.0, 8.5, 9.0, 9.75)):
        m = [62, 66, 69, 74][i] + 12
        buf.add(ep_note(rng, m + shift, 2.5, 0.04, decay=1.0, pan=0.3 + 0.13 * i, index=0.8), t0)
    x = reverb(rng, buf.take(), seconds=2.8, wet=0.32)
    x = x[: int(13.0 * SR)]
    return finish(x, fade_in=0.3, fade_out=3.0, trim=False)


VARIANTS = [
    # (调，移调，片头曲、转场音效、铺底、片尾曲的标题)
    ("d", 0, "晨光", "翻页", "静水", "归途"),
    ("f", 3, "远帆", "启程", "长河", "晚钟"),
    ("e", 2, "清晨", "掠影", "微风", "余晖"),
]


def measure(path):
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return None
    r = subprocess.run([ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-i", path, "-af", "ebur128=framelog=verbose", "-f", "null", "-"], capture_output=True, text=True)
    m = re.search(r"Summary:.*?I:\s*(-?[\d.]+) LUFS", r.stderr, re.S)
    return float(m.group(1)) if m else None


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    home = os.environ.get("ZZ_HOME")
    ap.add_argument("--out", default=os.path.join(home, "music") if home else None, help="音乐库目录（默认 $ZZ_HOME/music）")
    ap.add_argument("--variants", type=int, default=2, help="每种用途几首（1～3，选曲按日期轮换）")
    ap.add_argument("--bed-seconds", type=float, default=64, help="铺底的长度（秒，取 8 的倍数）")
    ap.add_argument("--no-measure", action="store_true", help="不量响度（由 zz 混音前自己量）")
    args = ap.parse_args()
    if not args.out:
        sys.exit("没有 $ZZ_HOME：用 --out 指定音乐库目录")
    os.makedirs(args.out, exist_ok=True)
    tracks = []
    for key, shift, t_theme, t_sting, t_bed, t_outro in VARIANTS[: max(1, min(3, args.variants))]:
        for use, title, make in (
            ("theme", t_theme, lambda n, s=shift: theme(n, s)),
            ("sting", t_sting, lambda n, s=shift: sting(n, s)),
            ("bed", t_bed, lambda n, s=shift: bed(n, s, args.bed_seconds)),
            ("outro", t_outro, lambda n, s=shift: outro(n, s)),
        ):
            name = f"{use}-{key}"
            x = make(name)
            path = os.path.join(args.out, name + ".wav")
            write_wav(path, x, rng_for(name + "-dither"))
            entry = {"file": name + ".wav", "use": use, "title": title, "author": AUTHOR, "license": LICENSE, "source": "scripts/make-music.py", "note": NOTE, "seconds": round(len(x) / SR, 3)}
            if not args.no_measure:
                lufs = measure(path)
                if lufs is not None:
                    entry["lufs"] = lufs
            tracks.append(entry)
            print(f"{path}：{title}（{use}），{len(x) / SR:.1f} 秒" + (f"，{entry['lufs']} LUFS" if "lufs" in entry else ""), file=sys.stderr)
    lib = {"note": "真真 scripts/make-music.py 合成的示例曲库：" + NOTE, "tracks": tracks}
    tmp = os.path.join(args.out, "music.json.part")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(lib, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, os.path.join(args.out, "music.json"))
    print(f"音乐库：{args.out}（{len(tracks)} 首）", file=sys.stderr)


if __name__ == "__main__":
    main()
