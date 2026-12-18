#!/usr/bin/env bash
# 端到端测试（N6）：手写的一分钟分镜用草稿模式出片两次（第二次应当全部命中缓存），核对产物与声音
# （片头曲、停顿处的底噪、底噪算静音）；再跑 Racket 绑定的测试，用函数后端（调用方自己合成配音）
# 出片一次；最后用纸模沙盘风格再出一次草稿。在远程运行：scripts/remote e2e
set -euo pipefail
out="${1:-out/e2e}"
rm -rf "$out"
mkdir -p "$out"
echo "== 生成小的示例曲库（不量响度，由 zz 自己量）" >&2
zzdev make-music --out "$out/music" --variants 1 --bed-seconds 16 --no-measure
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

echo "== 核对两次出片的结果、缓存命中、成片检查与声音（片头曲的响度、停顿处的底噪）" >&2
zzdev e2e-check "$out"

echo "== Racket：分镜程序写出的 JSON 与手写的相同" >&2
raco make racket/zhenzhen/main.rkt racket/zhenzhen/catalog.rkt racket/zhenzhen/tests/minute.rkt
racket examples/minute.rkt > "$out/minute-from-racket.json"
zzdev json eq examples/minute.json "$out/minute-from-racket.json" --ignore root \
  && echo "Racket 分镜：相同" || { echo "失败：Racket 分镜与 minute.json 不同"; exit 1; }
raco test racket/zhenzhen 2>&1 | tail -1
echo "== 函数后端（external）出片" >&2
racket scripts/e2e-external.rkt "$out/external"
echo "== 纸模沙盘风格（look: diorama）草稿出片：各模板的立体画法都能排出来，成片检查（含版式）通过" >&2
zzdev json obj --json "storyboard=$(cat examples/minute.json)" storyboard.look=diorama "root=$PWD/examples" "out=$out/diorama" draft=true "config.audio.music_dir=$music" \
  | zz render > "$out/diorama.json"
if zzdev json all "$out/diorama.json" ok check.passed; then echo "纸模沙盘：通过"; else echo "纸模沙盘：失败"; exit 1; fi
