#!/usr/bin/env bash
# 部署 Ming 原生配音服务：编译、取权重、自检。可以重复运行；已就绪时只做检查。不需要管理员权限，不用 Python。
#
# 用法：native/ming/deploy.sh [--cuda CUDA目录] [--gpu-host 主机] [--weights-from 目录]
#   --cuda          CUDA 12.x 的安装目录（默认取 PATH 里的 nvcc，或环境变量 ZZ_CUDA）；13.x 不支持 GTX 1080
#   --gpu-host      编译完经 ssh 在这台机器的显卡上合成一句自检（与本机共用文件系统）
#   --weights-from  已有的权重目录（含 model.safetensors 与分词器文件），链接过来，不再下载
#
# 部署目录 $ZZ_TTS_HOME/ming-native（默认 $ZZ_HOME/tts/ming-native）：
#   cuda/        CUDA 的覆盖层（修补 math_functions.h，见 cuda-overlay.sh）
#   build/       编译的中间文件
#   bin/         ming-server、ming-test、test-text
#   weights/     权重与分词器（Hugging Face inclusionAI/Ming-3.0-tts-0.5B，固定版本，MIT 许可）
#   voices.txt homophones.json
set -euo pipefail

HF_REPO=inclusionAI/Ming-3.0-tts-0.5B
HF_REV=ffd36ab5764c39c7e5565dfed66a3aeeced58ab9
FILES=(model.safetensors config.json vocab.json merges.txt added_tokens.json tokenizer.json tokenizer_config.json special_tokens_map.json LICENSE)
ARCHS=${ARCHS:-"61 75 86 89"}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
home=${ZZ_TTS_HOME:-${ZZ_HOME:+$ZZ_HOME/tts}}
[[ -n "$home" ]] || { echo "没有设置 ZZ_TTS_HOME 或 ZZ_HOME" >&2; exit 2; }
m=$home/ming-native
cuda=${ZZ_CUDA:-}
gpu_host="" weights_from=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cuda) cuda=$2; shift 2 ;;
    --gpu-host) gpu_host=$2; shift 2 ;;
    --weights-from) weights_from=$2; shift 2 ;;
    *) echo "不认识的参数：$1" >&2; exit 2 ;;
  esac
done
say() { echo "[ming-deploy] $*" >&2; }
die() { say "$*"; exit 1; }

if [[ -z "$cuda" ]]; then
  nv=$(command -v nvcc || true)
  [[ -n "$nv" ]] || die "找不到 CUDA：用 --cuda 或 ZZ_CUDA 指定 CUDA 12.x 的安装目录"
  cuda=$(cd "$(dirname "$nv")/.." && pwd)
fi
ver=$("$cuda/bin/nvcc" --version | sed -n 's/.*release \([0-9]*\)\..*/\1/p')
[[ "$ver" == 12 ]] || die "要 CUDA 12.x（$cuda 是 $ver.x；13.x 不支持 GTX 1080）"
hostcxx=${HOSTCXX:-}
if [[ -z "$hostcxx" ]]; then
  for c in g++-13 g++-12 g++-11 g++; do command -v "$c" >/dev/null && { hostcxx=$c; break; }; done
fi
mkdir -p "$m/bin"

# 1. CUDA 覆盖层（原安装或版本变了才重做）。
stamp="$cuda $(stat -c %Y "$cuda/targets/x86_64-linux/include/crt/math_functions.h")"
if [[ ! -f "$m/cuda/.stamp" || "$(cat "$m/cuda/.stamp")" != "$stamp" ]]; then
  "$here/cuda-overlay.sh" "$cuda" "$m/cuda" >&2
  echo "$stamp" > "$m/cuda/.stamp"
fi

# 2. 编译。
say "编译（$hostcxx，架构 $ARCHS）"
make -s -C "$here" -j"$(nproc)" CUDA_HOME="$m/cuda" HOSTCXX="$hostcxx" ARCHS="$ARCHS" BUILD="$m/build" all >&2
cp "$m/build/ming-server" "$m/build/ming-test" "$m/build/test-text" "$m/bin/"
cp "$here/voices.txt" "$here/homophones.json" "$m/"

# 3. 权重。
if [[ -n "$weights_from" ]]; then
  [[ -f "$weights_from/model.safetensors" ]] || die "$weights_from 里没有 model.safetensors"
  rm -rf "$m/weights"
  ln -s "$(cd "$weights_from" && pwd)" "$m/weights"
elif [[ ! -f "$m/weights/.rev" || "$(cat "$m/weights/.rev")" != "$HF_REV" ]]; then
  mkdir -p "$m/weights"
  for f in "${FILES[@]}"; do
    say "下载 $f"
    curl -sSfL --retry 3 -o "$m/weights/$f.part" "https://huggingface.co/$HF_REPO/resolve/$HF_REV/$f"
    mv "$m/weights/$f.part" "$m/weights/$f"
  done
  echo "$HF_REV" > "$m/weights/.rev"
fi

# 4. 自检：分词（不要显卡）；有 --gpu-host 时在那台机器的显卡上合成一句。
"$m/bin/test-text" "$m/weights" | tail -1
if [[ -n "$gpu_host" ]]; then
  say "在 $gpu_host 上合成一句自检（冷启动要读 4 GB 权重）"
  out=$(printf '%s\n' '{"id":"t","op":"synth","text":"今天的新闻就到这里。","voice":"灵心恬_中性"}' |
    ssh -T -o BatchMode=yes "$gpu_host" "ZZ_TTS_HOME='$home' timeout 600 '$root/native/ming/run.sh' stdio --slots 4 --no-warmup" 2>/dev/null | tail -1)
  grep -q '"ok":true' <<<"$out" || die "自检失败：${out:0:300}"
  say "自检通过：$(grep -o '"duration":[0-9.]*' <<<"$out")"
fi
say "部署完成：$m"
