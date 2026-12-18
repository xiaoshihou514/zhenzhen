#!/usr/bin/env bash
# Ming 配音服务的启动脚本（服务见 server.py，协议见 docs/设计.md 第 4.2 节）。
#
# 用法：
#   worker/ming/run.sh connect --gpu N [服务参数…]   连上第 N 块卡上的常驻服务（没有就拉起），标准输入输出即会话；
#                                                  zz 的 command 后端经 ssh 用的就是这个（例见 examples/speech-ming.sh）
#   worker/ming/run.sh stdio [服务参数…]             不常驻：本进程加载模型，标准输入输出即会话
#   worker/ming/run.sh serve --socket 路径 [服务参数…] 常驻服务本身（一般由 connect 拉起）
# 服务参数：--slots 32（同批段数）、--idle-minutes 30、--exact（与官方逐位相同，回归用）、--no-normalize 等，
# 见 server.py --help。
#
# 环境变量 ZZ_TTS_HOME（默认 $ZZ_HOME/tts）：部署目录，由 worker/ming/deploy.sh 建好 ming/ 下的
# venv/（Python 环境）、src/（官方推理代码，固定版本）、weights/（权重，固定版本）。运行时不联网。
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
home=${ZZ_TTS_HOME:-}
if [[ -z "$home" && -n "${ZZ_HOME:-}" ]]; then home=$ZZ_HOME/tts; fi

fail() {
  echo "[Ming] $1" >&2
  printf '{"ready":false,"error":"%s"}\n' "$1"
  exit 2
}

[[ -n "$home" ]] || fail "没有设置 ZZ_TTS_HOME（也没有 ZZ_HOME），找不到部署目录"
m=$home/ming
py=$m/venv/bin/python
[[ -x "$py" ]] || fail "部署目录 $m 里没有 Python 环境，先运行 worker/ming/deploy.sh"
[[ -f "$m/weights/model.safetensors" && -d "$m/src" ]] || fail "部署目录 $m 里没有权重或推理代码，先运行 worker/ming/deploy.sh"

mode=${1:-}
shift || true
# zz 的 local 后端按 Kokoro 工作进程的样子传参（--device cuda --max-minutes N --memory-fraction F）：
# 当作 stdio，处理器不行。
if [[ "$mode" == --* ]]; then
  set -- "$mode" "$@"
  mode=stdio
  args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --device) [[ "${2:-}" == cpu ]] && fail "Ming 只能在显卡上运行（--device cpu 不行）"; shift ;;
      --memory-fraction | --threads) shift ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  set -- "${args[@]}"
fi
case "$mode" in
  connect) script=$here/connect.py ;;
  serve | stdio) script=$here/server.py; set -- "$mode" --src "$m/src" --model "$m/weights" "$@" ;;
  *) fail "用法：run.sh connect|stdio|serve …" ;;
esac

export ZZ_TTS_HOME=$home
export HF_HOME=$m/hf-home HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1
export OMP_NUM_THREADS=${OMP_NUM_THREADS:-2} MKL_NUM_THREADS=${MKL_NUM_THREADS:-2} TOKENIZERS_PARALLELISM=false
# 套接字、日志与各种缓存放在本用户自己的临时目录（共用机器上别人看不到、写不进）。
TMPDIR=/tmp/zz-$(id -un)
mkdir -p -m 700 "$TMPDIR" 2>/dev/null
[[ -O "$TMPDIR" && -w "$TMPDIR" ]] || fail "临时目录 $TMPDIR 不归本用户"
export TMPDIR
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 PYTHONUNBUFFERED=1
export PYTHONWARNINGS=${PYTHONWARNINGS:-ignore::FutureWarning,ignore::UserWarning}
unset PYTHONPATH PYTHONHOME

exec "$py" "$script" "$@"
