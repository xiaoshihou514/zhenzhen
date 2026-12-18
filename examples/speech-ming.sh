#!/usr/bin/env bash
# 调用方的配音命令示例：经 ssh 用实验室 GPU 上的 Ming 常驻服务配音（zz 的 command 后端）。
# zz 本身不碰 ssh、不选机器；这些都写在这样一条命令里，由调用方决定。
#
# 配置写在本用户自己的 ~/.config/zhenzhen/config.json（不进仓库；主机名只写在那里）：
#   {"speech": {"backend": "command", "command": ["$ZZ_ROOT/examples/speech-ming.sh", "主机甲", "主机乙"]}}
# 模型、音色、语速在仓库的 config/zhenzhen.json 里（speech.worker 指向 native/ming/run.sh）。
#
# 参数是候选主机（~/.ssh/config 里的别名或机房短名），依次用 nvidia-smi 查：
#   1. 哪台机器上已经有本用户的 Ming 服务（/tmp/zz-$USER/ming-native-devN.sock），就连它：不用再加载模型；
#   2. 否则选第一块空闲显存不少于 MIN_FREE_MIB（默认 6000）、利用率不高于 MAX_UTIL（默认 30%）的卡，
#      在上面拉起服务（冷读权重时十几秒到一分钟）。
# 然后 exec ssh，远端是 native/ming/run.sh connect：标准输入输出接到服务的会话上。会话结束（标准输入关闭）
# 服务继续常驻，空闲 IDLE_MINUTES（默认 30）分钟后自己退出，把卡让出来。
# 拉起服务时的槽位数 SLOTS（默认 32；8 GB 的卡也够）。
#
# zz 启动这条命令时给的环境变量：ZZ_WORKER（speech.worker，即 native/ming/run.sh）、ZZ_TTS_HOME、
# ZZ_MAX_MINUTES。GPU 机与这里共用一个文件系统，所以路径原样可用。标准错误进出片目录的 work/speech.log。
set -u
min_free=${MIN_FREE_MIB:-6000}
max_util=${MAX_UTIL:-30}
slots=${SLOTS:-32}
idle=${IDLE_MINUTES:-30}
opts=(-o BatchMode=yes -o ConnectTimeout=15)
mins=${ZZ_MAX_MINUTES:-30}

not_ready() {
  printf '{"ready":false,"error":"%s"}\n' "$1"
  exit 1
}

[[ $# -gt 0 ]] || not_ready "没有给候选主机：在命令后面写主机名"
[[ -n "${ZZ_WORKER:-}" ]] || not_ready "没有 ZZ_WORKER：这条命令应当由 zz 的 command 后端启动"
case "$ZZ_WORKER" in */ming/run.sh) ;; *) not_ready "speech.worker 要指向 native/ming/run.sh（现在是 $ZZ_WORKER）" ;; esac

probe='ls /tmp/zz-$(id -un)/ming-native-dev*.sock 2>/dev/null | sed -n "s/.*ming-native-dev\([0-9]*\)\.sock/sock \1/p"; nvidia-smi --query-gpu=index,memory.free,utilization.gpu --format=csv,noheader,nounits'
pick_host="" pick_gpu=""
declare -A outs=()
for host in "$@"; do
  # -n：查卡的这次 ssh 不读标准输入（标准输入是留给会话的协议）。
  if ! out=$(ssh -n "${opts[@]}" "$host" "$probe" 2>/dev/null) || ! grep -q ',' <<<"$out"; then
    echo "[speech-ming] $host：连不上或查不到显卡，跳过" >&2
    continue
  fi
  outs[$host]=$out
  gpu=$(awk '$1 == "sock" { print $2; exit }' <<<"$out")
  if [[ -n "$gpu" ]]; then
    pick_host=$host pick_gpu=$gpu
    echo "[speech-ming] $host 的第 $gpu 块卡上已有服务，直接连" >&2
    break
  fi
done
if [[ -z "$pick_host" ]]; then
  for host in "$@"; do
    [[ -n "${outs[$host]:-}" ]] || continue
    gpu=$(awk -F', *' -v f="$min_free" -v u="$max_util" '$1 != "sock" && $2 >= f && $3 <= u { print $1; exit }' <<<"${outs[$host]}")
    if [[ -n "$gpu" ]]; then
      pick_host=$host pick_gpu=$gpu
      echo "[speech-ming] 用 $host 的第 $gpu 块卡（拉起服务）" >&2
      break
    fi
    echo "[speech-ming] $host：没有空闲显存 ≥ ${min_free} MiB、利用率 ≤ ${max_util}% 的卡" >&2
  done
fi
[[ -n "$pick_host" ]] || not_ready "候选主机都不可用（试过：$*；原因见配音日志）"
# 远端再套一层 timeout：会话最长 ZZ_MAX_MINUTES 分钟（服务本身另有空闲退出）。
exec ssh -T "${opts[@]}" -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$pick_host" \
  "ZZ_TTS_HOME='${ZZ_TTS_HOME:-}' exec timeout --kill-after=30 $((mins + 1))m '$ZZ_WORKER' connect --gpu $pick_gpu --slots $slots --idle-minutes $idle"
