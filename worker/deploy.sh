#!/usr/bin/env bash
# 配音工作进程的一次性部署（S7）。可以重复运行：已经就绪的部分只检查不重做，几秒钟完成。
# 不需要 root；所有文件都在 $ZZ_TTS_HOME 下（放在共享卷上，实验室各机器路径相同）。
#
# 用法：worker/deploy.sh [--cpu] [--selftest auto|cpu|cuda|no] [--gpu-host 主机] [--force]
#   --cpu          装不带 CUDA 的 torch（requirements-cpu.txt），给没有显卡、又不想装 CUDA 库的机器；
#                  要另用一个 ZZ_TTS_HOME，不能与显卡版共用。显卡版本身也能用处理器运行。
#   --selftest     部署完用哪种设备自检：auto（默认，本机有显卡用 cuda，否则 cpu）、cpu、cuda、no
#   --gpu-host     另外经 ssh 在这台 GPU 机上自检（~/.ssh/config 的别名或机房短名）
#   --force        不论上次结果，重新校验权重并自检
#
# 环境变量 ZZ_TTS_HOME（默认 $ZZ_HOME/tts）。目录布局：
#   python/    uv 管理的 CPython      uv-cache/  uv 的下载缓存      bin/  没有 uv 时装在这里
#   venv/      工作进程的 Python 环境  hf/        模型权重（HF_HOME）
#   variant    cuda 或 cpu             deployed   上次自检通过时的指纹（指纹没变就不再自检）
#
# 步骤：找 uv（没有就装固定版本）→ 装固定版本的 CPython → 建环境并按锁定文件同步依赖 → 按 worker.py
# 里固定的版本下载模型权重并核对散列 → 确认 torch 带 Pascal（sm_60/sm_61）内核、fp32 试算 → 自检。
set -euo pipefail

UV_VERSION=0.13.16
PY_VERSION=3.12.16
# 模型卡公布的 kokoro-v1_1-zh.pth 的 SHA256
MODEL_SHA256=b1d8410fa44dfb5c15471fd6c4225ea6b4e9ac7fa03c98e8bea47a9928476e2b

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
say() { echo "[部署] $*" >&2; }
die() { echo "[部署] 失败：$*" >&2; exit 1; }

variant=cuda
selftest=auto
gpu_host=""
force=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu) variant=cpu ;;
    --selftest) selftest=${2:?--selftest 后面要写 auto、cpu、cuda 或 no}; shift ;;
    --gpu-host) gpu_host=${2:?--gpu-host 后面要写主机名}; shift ;;
    --force) force=1 ;;
    -h | --help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "不认识的参数：$1" ;;
  esac
  shift
done
case "$selftest" in auto | cpu | cuda | no) ;; *) die "--selftest 只能是 auto、cpu、cuda 或 no" ;; esac
[[ $variant == cpu && ( -n "$gpu_host" || $selftest == cuda ) ]] && die "处理器版不带 CUDA，不能用显卡自检"

home=${ZZ_TTS_HOME:-}
if [[ -z "$home" && -n "${ZZ_HOME:-}" ]]; then home=$ZZ_HOME/tts; fi
[[ -n "$home" ]] || die "没有设置 ZZ_TTS_HOME（也没有 ZZ_HOME）"
mkdir -p "$home"
home=$(cd "$home" && pwd)
export ZZ_TTS_HOME=$home
venv=$home/venv
req=$here/requirements.txt
[[ $variant == cpu ]] && req=$here/requirements-cpu.txt

export UV_CACHE_DIR=$home/uv-cache UV_PYTHON_INSTALL_DIR=$home/python UV_PYTHON_PREFERENCE=only-managed
export UV_NO_CONFIG=1 HF_HOME=$home/hf
unset HF_HUB_OFFLINE TRANSFORMERS_OFFLINE PYTHONPATH PYTHONHOME VIRTUAL_ENV

# ---------------------------------------------------------------- 1. uv
find_uv() {
  local c
  for c in "$(command -v uv 2>/dev/null || true)" "$home/bin/uv" "${ZZ_HOME:+$ZZ_HOME/tools/bin/uv}"; do
    if [[ -n "$c" && -x "$c" ]]; then echo "$c"; return 0; fi
  done
  return 1
}
if ! uv=$(find_uv); then
  say "没有 uv，下载 $UV_VERSION 到 $home/bin"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  url=https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz
  curl -fsSL -o "$tmp/uv.tar.gz" "$url" || die "下载 uv 失败：$url"
  want=$(curl -fsSL "$url.sha256" | cut -d' ' -f1) || die "取不到 uv 的散列：$url.sha256"
  got=$(sha256sum "$tmp/uv.tar.gz" | cut -d' ' -f1)
  [[ "$want" == "$got" ]] || die "uv 安装包的散列不符（应为 $want，实为 $got）"
  tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
  mkdir -p "$home/bin"
  install -m 755 "$tmp"/uv-x86_64-unknown-linux-gnu/uv "$home/bin/uv"
  uv=$home/bin/uv
fi
say "uv：$uv（$("$uv" --version)）"

# ---------------------------------------------------------------- 2. Python 与依赖
if [[ -f "$home/variant" && "$(cat "$home/variant")" != "$variant" ]]; then
  die "$home 已经是 $(cat "$home/variant") 版；$variant 版请另用一个 ZZ_TTS_HOME"
fi
"$uv" python install --quiet "$PY_VERSION" || die "装不上 CPython $PY_VERSION"
have=""
[[ -x "$venv/bin/python" ]] && have=$("$venv/bin/python" -c 'import platform; print(platform.python_version())' 2>/dev/null || true)
if [[ "$have" != "$PY_VERSION" ]]; then
  say "建 Python 环境：$venv（CPython $PY_VERSION）"
  "$uv" venv --quiet --clear --python "$PY_VERSION" "$venv"
fi
echo "$variant" > "$home/variant"
say "按 $(basename "$req") 同步依赖（已一致时只做检查）"
sync_log=$("$uv" pip sync --python "$venv/bin/python" "$req" 2>&1) || { echo "$sync_log" >&2; die "依赖同步失败"; }
if grep -qE '^(Installed|Uninstalled) ' <<<"$sync_log"; then
  grep -E '^ [-+] ' <<<"$sync_log" >&2 || true
  # 预先编译字节码，免得每次启动都在共享卷上现编（每次都编要近一分钟，所以只在有变动时做）
  say "依赖有变动，预编译字节码"
  "$uv" pip sync --quiet --python "$venv/bin/python" --compile-bytecode "$req" || die "字节码编译失败"
fi
py=$venv/bin/python

# ---------------------------------------------------------------- 3. 模型权重
read -r repo rev < <(sed -n -E 's/^MODEL_(REPO|REVISION) = "([^"]+)".*/\2/p' "$here/worker.py" | paste -sd' ')
[[ -n "${repo:-}" && -n "${rev:-}" ]] || die "worker.py 里找不到 MODEL_REPO 与 MODEL_REVISION"
say "模型权重：$repo@$rev"
"$py" - "$repo" "$rev" "$MODEL_SHA256" "$force" <<'EOF' || die "模型权重没有就绪"
import hashlib, os, sys
from huggingface_hub import snapshot_download

repo, rev, want, force = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
need = ["config.json", "kokoro-v1_1-zh.pth"]


def complete(root):
    vs = os.listdir(os.path.join(root, "voices")) if os.path.isdir(os.path.join(root, "voices")) else []
    return all(os.path.isfile(os.path.join(root, f)) for f in need) and sum(v.startswith(("zf_", "zm_")) for v in vs) >= 100


def local():
    # 与 worker.py 的调用相同：离线时 huggingface_hub 要求整个版本的文件都在，所以下载也下整个版本
    #（多出的只有说明与几段示例音频）。
    try:
        root = snapshot_download(repo, revision=rev, local_files_only=True)
        return root if complete(root) else None
    except Exception:
        return None


root = local()
fresh = root is None
if fresh:
    print(f"[部署] 下载 {repo}@{rev[:8]} …", file=sys.stderr, flush=True)
    snapshot_download(repo, revision=rev)
    root = local()
    if root is None:
        sys.exit("[部署] 下载后离线仍读不全这个版本")
pth = os.path.join(root, "kokoro-v1_1-zh.pth")
# 缓存里大文件的实体以 SHA256 命名；刚下载或 --force 时再完整算一遍。
blob = os.path.basename(os.path.realpath(pth))
if fresh or force or blob != want:
    h = hashlib.sha256()
    with open(pth, "rb") as f:
        for b in iter(lambda: f.read(1 << 22), b""):
            h.update(b)
    blob = h.hexdigest()
if blob != want:
    sys.exit(f"[部署] 模型文件散列不符：应为 {want}，实为 {blob}")
nv = sum(v.startswith(("zf_", "zm_")) for v in os.listdir(os.path.join(root, "voices")))
print(f"[部署] 权重就绪：{root}，中文音色 {nv} 个，散列核对无误", file=sys.stderr)
EOF

# ---------------------------------------------------------------- 4. torch 与 Pascal
"$py" - "$variant" <<'EOF' || die "torch 检查没通过"
import sys
import torch

variant = sys.argv[1]
msg = f"torch {torch.__version__}"
if variant == "cuda":
    if not torch.version.cuda:
        sys.exit(f"[部署] 装的是不带 CUDA 的 torch（{torch.__version__}）")
    flags = torch._C._cuda_getArchFlags().split()
    # 同一大版本、不高于 6.1 的内核都能在 GTX 1080（sm_61）上运行
    if not any(f in ("sm_60", "sm_61") for f in flags):
        sys.exit(f"[部署] 这版 torch（{torch.__version__}，内核 {' '.join(flags)}）不支持 Pascal（sm_61）")
    msg += f"，CUDA {torch.version.cuda}，内核 {' '.join(flags)}，支持 sm_61"
x = torch.arange(4, dtype=torch.float32)
assert float((x * 2).sum()) == 12.0
msg += "；处理器 fp32 试算通过"
if torch.cuda.is_available():
    name = torch.cuda.get_device_name(0)
    cap = ".".join(map(str, torch.cuda.get_device_capability(0)))
    y = torch.arange(4, dtype=torch.float32, device="cuda")
    assert float((y * 2).sum().item()) == 12.0
    msg += f"；{name}（算力 {cap}）fp32 试算通过"
print(f"[部署] {msg}", file=sys.stderr)
EOF

# ---------------------------------------------------------------- 5. 自检
if [[ $selftest == no ]]; then
  say "按要求跳过自检"
  exit 0
fi
if [[ $selftest == auto ]]; then
  if [[ $variant == cuda ]] && nvidia-smi -L >/dev/null 2>&1; then selftest=cuda; else selftest=cpu; fi
fi
finger=$(cat "$req" "$here/worker.py" "$here/run.sh" "$here/../src/dev/selftest.zig" <(echo "$rev $variant") | sha256sum | cut -c1-16)
stamp() { echo "$finger $1"; }
passed() { [[ $force == 0 && -f "$home/deployed" ]] && grep -qxF "$(stamp "$1")" "$home/deployed"; }
record() {
  { if [[ -f "$home/deployed" ]]; then awk -v t="$1" '$2 != t' "$home/deployed"; fi; stamp "$1"; } > "$home/deployed.tmp"
  mv "$home/deployed.tmp" "$home/deployed"
}

# 自检用维护工具 zzdev（src/dev/selftest.zig）：要先编译（scripts/remote build 或 zig build）。
zzdev=$here/../zig-out/bin/zzdev
run_selftest() { # 标签 zzdev speech-selftest 的参数…
  local tag=$1 out
  shift
  if passed "$tag"; then
    say "自检（$tag）：上次已通过，之后没有改动，跳过（--force 重做）"
    return 0
  fi
  [[ -x "$zzdev" ]] || die "找不到 $zzdev：自检要用维护工具 zzdev，先在仓库根编译（scripts/remote build 或 zig build）"
  say "自检（$tag）：启动工作进程，走一遍协议 …"
  out=$("$zzdev" speech-selftest --tts-home "$home" "$@") || {
    echo "$out"
    die "自检（$tag）没通过，详情见上"
  }
  field() { grep -o "\"$1\": *[^,}]*" <<<"$out" | head -1 | sed 's/^[^:]*: *//; s/"//g'; }
  say "自检（$tag）通过：$(field device)，加载 $(field load_seconds) 秒，就绪共 $(field ready_seconds) 秒，实时倍数 $(field rtf)"
  record "$tag"
}

run_selftest "$selftest@$(hostname -s)" --device "$selftest"
if [[ -n "$gpu_host" ]]; then
  run_selftest "cuda@$gpu_host" --host "$gpu_host" --worker "$here/run.sh"
fi
say "完成：ZZ_TTS_HOME=$home"
