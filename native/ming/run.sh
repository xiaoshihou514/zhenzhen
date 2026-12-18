#!/usr/bin/env bash
# Ming 原生配音服务的启动脚本（服务见 src/server.cpp，协议见 docs/设计.md 第 4.2 节）。
#
# 用法：
#   native/ming/run.sh connect --gpu N [服务参数…]   连上第 N 块卡上的常驻服务（没有就拉起），标准输入输出即会话；
#                                                   zz 的 command 后端经 ssh 用的就是这个（例见 examples/speech-ming.sh）
#   native/ming/run.sh stdio [服务参数…]             不常驻：本进程加载模型，标准输入输出即会话
#   native/ming/run.sh serve --socket 路径 [服务参数…] 常驻服务本身（一般由 connect 拉起）
# 服务参数：--slots 32（同批段数）、--chunk 4、--idle-minutes 30、--no-warmup，见 ming-server 的用法。
#
# 环境变量 ZZ_TTS_HOME（默认 $ZZ_HOME/tts）：部署目录，由 native/ming/deploy.sh 建好 ming-native/ 下的
# bin/ming-server、weights/、voices.txt、homophones.json。运行时不联网。
set -u

home=${ZZ_TTS_HOME:-}
if [[ -z "$home" && -n "${ZZ_HOME:-}" ]]; then home=$ZZ_HOME/tts; fi

fail() {
  echo "[Ming] $1" >&2
  printf '{"ready":false,"error":"%s"}\n' "$1"
  exit 2
}

[[ -n "$home" ]] || fail "没有设置 ZZ_TTS_HOME（也没有 ZZ_HOME），找不到部署目录"
m=$home/ming-native
bin=$m/bin/ming-server
[[ -x "$bin" ]] || fail "部署目录 $m 里没有 ming-server，先运行 native/ming/deploy.sh"
[[ -f "$m/weights/model.safetensors" ]] || fail "部署目录 $m 里没有权重，先运行 native/ming/deploy.sh"

mode=${1:-}
shift || true
# zz 的 local 后端按 Kokoro 工作进程的样子传参（--device cuda --max-minutes N --memory-fraction F）：当作 stdio。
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
  connect | stdio | serve) ;;
  *) fail "用法：run.sh connect|stdio|serve …" ;;
esac

# 套接字与日志放在本用户自己的临时目录（共用机器上别人看不到、写不进）。
TMPDIR=/tmp/zz-$(id -un)
mkdir -p -m 700 "$TMPDIR" 2>/dev/null
[[ -O "$TMPDIR" && -w "$TMPDIR" ]] || fail "临时目录 $TMPDIR 不归本用户"
export TMPDIR
exec "$bin" "$mode" "$@"
