#!/usr/bin/env bash
# Ming 配音服务的一次性部署。可以重复运行：已经就绪的部分只检查不重做。不需要 root；
# 所有文件都在 $ZZ_TTS_HOME/ming 下（放在共享卷上，实验室各机器路径相同）。
#
# 用法：worker/ming/deploy.sh [--weights-from 目录] [--gpu-host 主机 [--gpu N]] [--force]
#   --weights-from  已有的同版本权重目录（例如测评时下载的）：在同一个文件系统上就建硬链接，免得再下 3 GB
#   --gpu-host      部署完经 ssh 在这台 GPU 机上自检（~/.ssh/config 的别名或机房短名；不写进仓库）
#   --gpu           自检用哪块卡（默认 0）
#   --force         重新核对权重散列
#
# 目录布局（$ZZ_TTS_HOME/ming）：
#   venv/     Python 环境（requirements.txt，全部版本固定）
#   src/      官方推理代码 inclusionAI/Ming-3.0-tts，固定提交 SRC_REV
#   weights/  权重 inclusionAI/Ming-3.0-tts-0.5B，固定版本 HF_REV，按散列核对
# 与 Kokoro 工作进程（worker/deploy.sh）共用 $ZZ_TTS_HOME 下的 uv、CPython 与下载缓存。
set -euo pipefail

PY_VERSION=3.12.16
SRC_REPO=https://github.com/inclusionAI/Ming-3.0-tts.git
SRC_REV=c88c023ea6ccc08fd1e7a1d289cb6246c21deff1
HF_REPO=inclusionAI/Ming-3.0-tts-0.5B
HF_REV=ffd36ab5764c39c7e5565dfed66a3aeeced58ab9
# 上面这个版本里三个关键文件的 SHA256
SHA_MODEL=45c4d78d8ad6b1d942e3da86ba035fece02de569f7b2ca7e9d121dfaf18d674c
SHA_CONFIG=2fb0767361b3cd3f41dc9392709fc23fe5b40a39f19d70a38d04acabe991822c
SHA_TOKENIZER=87d54ca3b44ea2f822ba39a0a45cb1b61644bd6606d9d3536dea75367bffb06d

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
say() { echo "[Ming 部署] $*" >&2; }
die() { echo "[Ming 部署] 失败：$*" >&2; exit 1; }

weights_from=""
gpu_host=""
gpu=0
force=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --weights-from) weights_from=${2:?--weights-from 后面要写目录}; shift ;;
    --gpu-host) gpu_host=${2:?--gpu-host 后面要写主机名}; shift ;;
    --gpu) gpu=${2:?--gpu 后面要写卡号}; shift ;;
    --force) force=1 ;;
    -h | --help) sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "不认识的参数：$1" ;;
  esac
  shift
done

home=${ZZ_TTS_HOME:-}
if [[ -z "$home" && -n "${ZZ_HOME:-}" ]]; then home=$ZZ_HOME/tts; fi
[[ -n "$home" ]] || die "没有设置 ZZ_TTS_HOME（也没有 ZZ_HOME）"
mkdir -p "$home/ming"
home=$(cd "$home" && pwd)
m=$home/ming
export UV_CACHE_DIR=$home/uv-cache UV_PYTHON_INSTALL_DIR=$home/python UV_PYTHON_PREFERENCE=only-managed UV_NO_CONFIG=1
unset HF_HUB_OFFLINE TRANSFORMERS_OFFLINE PYTHONPATH PYTHONHOME VIRTUAL_ENV

# ---------------------------------------------------------------- 1. uv 与 Python 环境
uv=""
for c in "$(command -v uv 2>/dev/null || true)" "$home/bin/uv" "${ZZ_HOME:+$ZZ_HOME/tools/bin/uv}"; do
  if [[ -n "$c" && -x "$c" ]]; then uv=$c; break; fi
done
[[ -n "$uv" ]] || die "没有 uv：先运行 worker/deploy.sh（它会装好 uv），或把 uv 放进 PATH"
say "uv：$uv（$("$uv" --version)）"
"$uv" python install --quiet "$PY_VERSION" || die "装不上 CPython $PY_VERSION"
have=""
[[ -x "$m/venv/bin/python" ]] && have=$("$m/venv/bin/python" -c 'import platform; print(platform.python_version())' 2>/dev/null || true)
if [[ "$have" != "$PY_VERSION" ]]; then
  say "建 Python 环境：$m/venv（CPython $PY_VERSION）"
  "$uv" venv --quiet --clear --python "$PY_VERSION" "$m/venv"
fi
say "按 requirements.txt 同步依赖（已一致时只做检查）"
sync=("$uv" pip sync --python "$m/venv/bin/python" --index-strategy unsafe-best-match "$here/requirements.txt")
log=$("${sync[@]}" 2>&1) || { echo "$log" >&2; die "依赖同步失败"; }
if grep -qE '^(Installed|Uninstalled) ' <<<"$log"; then
  say "依赖有变动，预编译字节码"
  "${sync[@]}" --quiet --compile-bytecode || die "字节码编译失败"
fi
py=$m/venv/bin/python

# ---------------------------------------------------------------- 2. 官方推理代码
if [[ "$(cat "$m/src/.zz-rev" 2>/dev/null || true)" != "$SRC_REV" ]]; then
  say "取官方推理代码 $SRC_REV"
  rm -rf "$m/src.tmp"
  git clone --quiet "$SRC_REPO" "$m/src.tmp" || die "取不到 $SRC_REPO"
  git -C "$m/src.tmp" -c advice.detachedHead=false checkout --quiet "$SRC_REV" || die "没有提交 $SRC_REV"
  rm -rf "$m/src.tmp/.git"
  echo "$SRC_REV" > "$m/src.tmp/.zz-rev"
  rm -rf "$m/src"
  mv "$m/src.tmp" "$m/src"
fi
say "推理代码：$SRC_REV"

# ---------------------------------------------------------------- 3. 权重
w=$m/weights
stamp="$HF_REV $SHA_MODEL"
check_weights() {
  [[ -f "$w/model.safetensors" ]] || return 1
  if [[ $force == 0 && "$(cat "$w/.zz-verified" 2>/dev/null || true)" == "$stamp" ]]; then return 0; fi
  say "核对权重散列（约半分钟）"
  local f want got
  for f in model.safetensors:$SHA_MODEL config.json:$SHA_CONFIG tokenizer.json:$SHA_TOKENIZER; do
    want=${f#*:}
    got=$(sha256sum "$w/${f%%:*}" 2>/dev/null | cut -d' ' -f1)
    [[ "$got" == "$want" ]] || { say "${f%%:*} 的散列不符（应为 $want，实为 ${got:-没有文件}）"; return 1; }
  done
  echo "$stamp" > "$w/.zz-verified"
}
if ! check_weights; then
  mkdir -p "$w"
  if [[ -n "$weights_from" ]]; then
    [[ -f "$weights_from/model.safetensors" ]] || die "$weights_from 里没有 model.safetensors"
    say "从 $weights_from 取权重（同一文件系统上建硬链接）"
    cp -al "$weights_from"/. "$w"/ 2>/dev/null || cp -a "$weights_from"/. "$w"/
  else
    say "下载 $HF_REPO@${HF_REV:0:8}（约 3 GB）"
    HF_HOME=$m/hf-home "$m/venv/bin/hf" download "$HF_REPO" --revision "$HF_REV" --local-dir "$w" --quiet \
      || die "下载权重失败"
  fi
  rm -f "$w/.zz-verified"
  check_weights || die "权重与固定版本不符"
fi
say "权重：$HF_REPO@${HF_REV:0:8}，散列核对无误"

# ---------------------------------------------------------------- 4. torch 与 Pascal
"$py" - <<'EOF' || die "torch 检查没通过"
import sys
import torch

flags = torch._C._cuda_getArchFlags().split()
if not torch.version.cuda or not any(f in ("sm_60", "sm_61") for f in flags):
    sys.exit(f"[Ming 部署] 这版 torch（{torch.__version__}，内核 {' '.join(flags)}）不支持 Pascal（sm_61）")
print(f"[Ming 部署] torch {torch.__version__}，CUDA {torch.version.cuda}，内核 {' '.join(flags)}", file=sys.stderr)
EOF

# ---------------------------------------------------------------- 5. 自检（可选，经 ssh 在 GPU 机上）
if [[ -n "$gpu_host" ]]; then
  say "在 $gpu_host 的第 $gpu 块卡上自检（不常驻，加载约半分钟到两分钟）"
  python3 "$here/selftest.py" -- ssh -T -o BatchMode=yes "$gpu_host" \
    "CUDA_VISIBLE_DEVICES=$gpu ZZ_TTS_HOME='$home' exec '$here/run.sh' stdio --slots 8 --max-minutes 10" \
    || die "自检没通过，详情见上"
fi
say "完成：ZZ_TTS_HOME=$home"
