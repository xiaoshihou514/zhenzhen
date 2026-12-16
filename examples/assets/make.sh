#!/usr/bin/env bash
# 重新生成样片的三张示例图（见 placeholders.typ）。在远程运行：scripts/remote sh examples/assets/make.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
typst compile --font-path "${ZZ_HOME:?}/fonts" --ignore-system-fonts --format png --ppi 72 \
  "$here/placeholders.typ" "$tmp/p{p}.png"
i=1
for name in frontpage harbour small; do
  ffmpeg -nostdin -v error -y -i "$tmp/p$i.png" -q:v 3 "$here/$name.jpg"
  echo "$name.jpg：$(ffprobe -v error -show_entries stream=width,height -of csv=p=0:s=x "$here/$name.jpg")"
  i=$((i + 1))
done
