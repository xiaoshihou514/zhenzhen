#!/usr/bin/env bash
# 端到端测试（N6）：手写的一分钟分镜用草稿模式出片两次（第二次应当全部命中缓存），核对产物；
# 再跑 Racket 绑定的测试，最后用函数后端（调用方自己合成配音）出片一次。在远程运行：scripts/remote e2e
set -euo pipefail
out="${1:-out/e2e}"
rm -rf "$out"
mkdir -p "$out"
req=$(printf '{"storyboard":"examples/minute.json","out":"%s","draft":true,"sources_dir":"examples/sources"}' "$out")

echo "== 第一次出片（草稿）" >&2
echo "$req" | zz render > "$out/first.json"
echo "== 第二次出片（应当全部命中缓存）" >&2
echo "$req" | zz render > "$out/second.json"
echo "== 单独的成片检查" >&2
printf '{"video":"%s/minute.mp4","draft":true,"silent":true}' "$out" | zz check > "$out/check.json"

python3 - "$out" <<'PY'
import json, os, sys
out = sys.argv[1]
first = json.load(open(f"{out}/first.json"))
second = json.load(open(f"{out}/second.json"))
check = json.load(open(f"{out}/check.json"))
bad = []
def need(cond, msg):
    if not cond:
        bad.append(msg)
need(first["ok"], f"第一次出片失败：{first.get('problems')}")
for k in ("video", "srt", "cover", "chapters"):
    need(os.path.getsize(first[k]) > 0, f"缺少产物 {k}")
need(55 <= first["duration"] <= 75, f"时长 {first['duration']} 不在 55～75 秒")
need(first["check"]["passed"], "成片检查不合格")
need(first["evidence"]["checked"] > 0, "没有做出处检查")
need(open(first["chapters"]).read().splitlines()[0] == "00:00 片头", "章节清单第一行不对")
need(second["ok"], "第二次出片失败")
sp = second["speech"]
need(sp["cached"] == sp["requested"], f"第二次配音没有全部命中缓存：{sp}")
enc = [t for t in second["timings"] if t["stage"] == "编码"]
need(enc and enc[0]["seconds"] < 1.0, f"第二次仍在编码：{enc}")
need(check["ok"] and check["passed"], f"单独检查不合格：{check.get('problems')}")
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
