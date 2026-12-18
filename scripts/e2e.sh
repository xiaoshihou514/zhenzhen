#!/usr/bin/env bash
# 端到端测试（N6）：手写的一分钟分镜用草稿模式出片两次（第二次应当全部命中缓存），核对产物与声音
# （片头曲、停顿处的底噪、底噪算静音）；再跑 Racket 绑定的测试，用函数后端（调用方自己合成配音）
# 出片一次；最后用纸模沙盘风格再出一次草稿。在远程运行：scripts/remote e2e
set -euo pipefail
out="${1:-out/e2e}"
rm -rf "$out"
mkdir -p "$out"
echo "== 生成小的示例曲库（不量响度，由 zz 自己量）" >&2
python3 scripts/make-music.py --out "$out/music" --variants 1 --bed-seconds 16 --no-measure
music="$(cd "$out/music" && pwd)"
req=$(printf '{"storyboard":"examples/minute.json","out":"%s","draft":true,"sources_dir":"examples/sources","config":{"audio":{"music_dir":"%s"}}}' "$out" "$music")

echo "== 第一次出片（草稿）" >&2
echo "$req" | zz render > "$out/first.json"
echo "== 第二次出片（应当全部命中缓存）" >&2
echo "$req" | zz render > "$out/second.json"
echo "== 单独的成片检查" >&2
printf '{"video":"%s/minute.mp4","draft":true,"silent":true}' "$out" | zz check > "$out/check.json"
echo "== 底噪算静音：把静音草稿当作有声的查，配音处（只有底噪）应当查出静音，但没有数字静音" >&2
printf '{"video":"%s/minute.mp4","draft":true}' "$out" | zz check > "$out/check-noise.json" || true

python3 - "$out" <<'PY'
import json, os, re, subprocess, sys
out = sys.argv[1]
first = json.load(open(f"{out}/first.json"))
second = json.load(open(f"{out}/second.json"))
check = json.load(open(f"{out}/check.json"))
noise_check = json.load(open(f"{out}/check-noise.json"))
bad = []
def need(cond, msg):
    if not cond:
        bad.append(msg)
need(first["ok"], f"第一次出片失败：{first.get('problems')}")
for k in ("video", "srt", "cover", "chapters"):
    need(os.path.getsize(first[k]) > 0, f"缺少产物 {k}")
need(55 <= first["duration"] <= 80, f"时长 {first['duration']} 不在 55～80 秒")
need(first["check"]["passed"], "成片检查不合格")
need(first["evidence"]["checked"] > 0, "没有做出处检查")
need(open(first["chapters"]).read().splitlines()[0] == "00:00 片头", "章节清单第一行不对")
# 第二版：转场、烧进画面的字幕、两种尺寸的封面、版式检查。
need(first.get("transitions", 0) > 0, "没有转场")
need(first.get("subtitles_burned"), "字幕没有烧进画面")
c720 = first.get("cover_720") or ""
need(os.path.exists(c720) and os.path.getsize(c720) > 0, "缺少 1280×720 的封面")
need(any(i["name"] == "版式" for i in first["check"]["items"]), "成片检查没有版式一项")
need(second["ok"], "第二次出片失败")
sp = second["speech"]
need(sp["cached"] == sp["requested"], f"第二次配音没有全部命中缓存：{sp}")
enc = [t for t in second["timings"] if t["stage"] == "编码"]
need(enc and enc[0]["seconds"] < 1.0, f"第二次仍在编码：{enc}")
need(check["ok"] and check["passed"], f"单独检查不合格：{check.get('problems')}")
# 声音（H1、H2、H5）：选了曲、片头曲在，停顿处是底噪（约 −62 dBFS），底噪算静音、但不是数字静音。
need(any(c.startswith("片头曲：") for c in first.get("music", [])), f"没有选片头曲：{first.get('music')}")
def level(start, dur):
    r = subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-ss", str(start), "-t", str(dur), "-i", first["video"], "-vn",
                        "-af", "ebur128=framelog=verbose,astats=measure_overall=RMS_level:measure_perchannel=none", "-f", "null", "-"], capture_output=True, text=True)
    i = re.search(r"Summary:.*?I:\s*(-?[\d.]+) LUFS", r.stderr, re.S)
    rms = re.findall(r"RMS level dB: (-?[\d.]+|-inf)", r.stderr)
    return (float(i.group(1)) if i else None), (float(rms[-1]) if rms else None)
theme_i, _ = level(0.3, 3)
need(theme_i is not None and -21 <= theme_i <= -15, f"片头曲单独出现时的响度 {theme_i} LUFS，应约 −18")
_, noise_rms = level(20, 4)
need(noise_rms is not None and -66 <= noise_rms <= -58, f"停顿处的底噪 {noise_rms} dBFS，应约 −62")
items = {i["name"]: i for i in noise_check.get("items", [])}
need("静音" in items and not items["静音"]["passed"], f"底噪没有被当作静音：{items.get('静音')}")
need("底噪" in items and items["底噪"]["passed"], f"停顿处有数字静音：{items.get('底噪')}")
for b in bad:
    print("失败：" + b)
print("端到端：" + ("通过" if not bad else f"{len(bad)} 项失败"))
sys.exit(1 if bad else 0)
PY

echo "== Racket：分镜程序写出的 JSON 与手写的相同" >&2
raco make racket/zhenzhen/main.rkt racket/zhenzhen/catalog.rkt racket/zhenzhen/tests/minute.rkt
racket examples/minute.rkt > "$out/minute-from-racket.json"
python3 -c "import json,sys; a=json.load(open('examples/minute.json')); b=json.load(open(sys.argv[1])); a.pop('root',None); b.pop('root',None); sys.exit(0 if a==b else 1)" "$out/minute-from-racket.json" \
  && echo "Racket 分镜：相同" || { echo "失败：Racket 分镜与 minute.json 不同"; exit 1; }
raco test racket/zhenzhen 2>&1 | tail -1
echo "== 函数后端（external）出片" >&2
racket scripts/e2e-external.rkt "$out/external"
echo "== 纸模沙盘风格（look: diorama）草稿出片：各模板的立体画法都能排出来，成片检查（含版式）通过" >&2
python3 - "$out" "$music" <<'PY' | zz render > "$out/diorama.json"
import json, os, sys
sb = json.load(open("examples/minute.json"))
sb["look"] = "diorama"
print(json.dumps({"storyboard": sb, "root": os.path.abspath("examples"), "out": sys.argv[1] + "/diorama", "draft": True,
                  "config": {"audio": {"music_dir": sys.argv[2]}}}, ensure_ascii=False))
PY
python3 -c "import json,sys; r=json.load(open(sys.argv[1])); ok=r['ok'] and r['check']['passed']; print('纸模沙盘：' + ('通过' if ok else '失败')); sys.exit(0 if ok else 1)" "$out/diorama.json"
