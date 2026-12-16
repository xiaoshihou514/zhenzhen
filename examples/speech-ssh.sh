#!/usr/bin/env bash
# 调用方的配音命令示例：经 ssh 在实验室 GPU 上起配音工作进程（zz 的 command 后端）。
# zz 本身不碰 ssh、不选机器；这些都写在这样一条命令里，由调用方决定。
#
# 配置（请求里的 config，或 ~/.config/zhenzhen/config.json）：
#   "speech": {"backend": "command", "command": ["$ZZ_ROOT/examples/speech-ssh.sh", "gpu14", "gpu15"]}
# Racket：(render 分镜 #:out 目录 #:backend (list "…/examples/speech-ssh.sh" "gpu14" "gpu15"))
#
# 参数是候选主机（~/.ssh/config 里的别名或机房短名），按先后试：用 nvidia-smi 查每块卡，选第一块
# 空闲显存不少于 MIN_FREE_MIB（默认 3000）、利用率不高于 MAX_UTIL（默认 50%）的，然后 exec ssh。
# 之后标准输入输出就是远端工作进程的；ssh 断开时标准输入关闭，远端工作进程随之退出（S6）。
#
# zz 启动这条命令时给的环境变量：ZZ_WORKER（worker/run.sh 的路径）、ZZ_TTS_HOME、ZZ_MAX_MINUTES、
# ZZ_MEMORY_FRACTION。GPU 机与这里共用一个文件系统，所以路径原样可用。
# 标准错误进 zz 的配音日志（出片目录的 work/speech.log）。
set -u
min_free=${MIN_FREE_MIB:-3000}
max_util=${MAX_UTIL:-50}
opts=(-o BatchMode=yes -o ConnectTimeout=15)
mins=${ZZ_MAX_MINUTES:-30}

not_ready() {
  printf '{"ready":false,"error":"%s"}\n' "$1"
  exit 1
}

[[ $# -gt 0 ]] || not_ready "没有给候选主机：在命令后面写主机名"
[[ -n "${ZZ_WORKER:-}" ]] || not_ready "没有 ZZ_WORKER：这条命令应当由 zz 的 command 后端启动"

errf=$(mktemp)
for host in "$@"; do
  # -n：查卡的这次 ssh 不读标准输入（标准输入是留给工作进程的协议）。
  if ! out=$(ssh -n "${opts[@]}" "$host" nvidia-smi --query-gpu=index,memory.free,utilization.gpu \
    --format=csv,noheader,nounits 2>"$errf"); then
    # nvidia-smi 自己出错时（例如驱动与库版本不符）原因写在标准输出。
    why=$( { cat "$errf"; printf '%s\n' "$out"; } | grep -v '^[[:space:]]*$' | tail -1)
    echo "[speech-ssh] $host：连不上或查不到显卡（${why:-没有说明}），换下一台" >&2
    continue
  fi
  gpu=$(awk -F', *' -v f="$min_free" -v u="$max_util" '$2 >= f && $3 <= u { print $1; exit }' <<<"$out")
  if [[ -z "$gpu" ]]; then
    echo "[speech-ssh] $host：没有空闲显存 ≥ ${min_free} MiB、利用率 ≤ ${max_util}% 的卡，换下一台" >&2
    continue
  fi
  echo "[speech-ssh] 用 $host 的第 $gpu 块卡" >&2
  rm -f "$errf"
  # 远端再套一层 timeout：工作进程自己的看门狗之外，再保证不会无限期占着卡。
  exec ssh -T "${opts[@]}" -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$host" \
    "CUDA_VISIBLE_DEVICES=$gpu ZZ_TTS_HOME='${ZZ_TTS_HOME:-}' exec timeout --kill-after=30 $((mins + 1))m '$ZZ_WORKER' --device cuda --max-minutes $mins --memory-fraction ${ZZ_MEMORY_FRACTION:-0.5}"
done
rm -f "$errf"
not_ready "候选主机都不可用（试过：$*；原因见配音日志）"
