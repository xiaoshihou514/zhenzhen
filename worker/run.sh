#!/usr/bin/env bash
# 配音工作进程的启动脚本（协议见 docs/设计.md 第 4.2 节）。
#
# 用法：worker/run.sh [--device cuda|cpu] [--max-minutes 30] [--memory-fraction 0.8] [--threads N]
#
# 环境变量：
#   ZZ_TTS_HOME  部署目录（默认 $ZZ_HOME/tts），由 worker/deploy.sh 建好：venv/ 是 Python 环境，hf/ 是模型权重
#   CUDA_VISIBLE_DEVICES  用哪块卡由启动方设置（例如 examples/speech-ssh.sh 选好空闲的卡），只用一块（S6）
#
# 运行时不联网：权重只从 $ZZ_TTS_HOME/hf 读。最后 exec 成 Python 进程，不留外壳：ssh 断开、
# 标准输入关闭时工作进程自己退出，远端不留进程（S6）。
#
# 例：
#   ZZ_TTS_HOME=$ZZ_HOME/tts worker/run.sh --device cpu       （zz 的 local 后端就是这样起的）
#   ssh -T -o BatchMode=yes gpu15 "CUDA_VISIBLE_DEVICES=0 exec \$ZZ_HOME/repo/worker/run.sh --device cuda"
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
home=${ZZ_TTS_HOME:-}
if [[ -z "$home" && -n "${ZZ_HOME:-}" ]]; then home=$ZZ_HOME/tts; fi

# 启动前就失败时也按协议回一行，免得 zz 只看到连接断开。
fail() {
  echo "[配音工作进程] $1" >&2
  printf '{"ready":false,"error":"%s"}\n' "$1"
  exit 2
}

[[ -n "$home" ]] || fail "没有设置 ZZ_TTS_HOME（也没有 ZZ_HOME），找不到部署目录"
py=$home/venv/bin/python
[[ -x "$py" ]] || fail "部署目录 $home 里没有 Python 环境，先运行 worker/deploy.sh"
[[ -d "$home/hf/hub" ]] || fail "部署目录 $home 里没有模型权重，先运行 worker/deploy.sh"

# 设备：只用来决定处理器线程数的缺省值，参数原样交给 worker.py。
device=cuda
threads=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --device) device=${args[i + 1]:-cuda} ;;
    --device=*) device=${args[i]#--device=} ;;
    --threads) threads=${args[i + 1]:-} ;;
    --threads=*) threads=${args[i]#--threads=} ;;
  esac
done

if [[ -z "$threads" ]]; then
  if [[ "$device" == cpu ]]; then
    # 处理器合成：用物理核数，最多 8 个（再多几乎不再变快，又挤占共用机器）。
    cores=$(lscpu -p=core,socket 2>/dev/null | grep -v '^#' | sort -u | wc -l)
    [[ "$cores" -gt 0 ]] 2>/dev/null || cores=$(nproc 2>/dev/null || echo 4)
    threads=$((cores > 8 ? 8 : cores))
  else
    # 显卡合成时处理器只做注音与搬运，少占共用机器的核。
    threads=2
  fi
  args+=(--threads "$threads")
fi

export HF_HOME=$home/hf
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_DISABLE_PROGRESS_BARS=1
export OMP_NUM_THREADS=${OMP_NUM_THREADS:-$threads} MKL_NUM_THREADS=${MKL_NUM_THREADS:-$threads}
export TOKENIZERS_PARALLELISM=false
# 分词库 jieba 把词典缓存写在临时目录，而且见到同名缓存就直接用；共用机器上换成本用户自己的目录，
# 免得读到别人留下的缓存。
TMPDIR=/tmp/zz-$(id -un)
mkdir -p -m 700 "$TMPDIR" 2>/dev/null
if [[ ! -O "$TMPDIR" || ! -w "$TMPDIR" ]]; then
  TMPDIR=$home/tmp
  mkdir -p "$TMPDIR"
fi
export TMPDIR
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
# torch 对模型写法的弃用提示与本项目无关，不写进日志
export PYTHONWARNINGS=${PYTHONWARNINGS:-ignore::FutureWarning,ignore::UserWarning}
unset PYTHONPATH PYTHONHOME

exec "$py" "$here/worker.py" "${args[@]}"
