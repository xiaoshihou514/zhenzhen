# 真真的常用命令（just 列出全部）。编译、测试、出片都在远程机器上做（经 scripts/remote），
# 本机只做轻量检查。远程设置写在 ~/.config/zhenzhen/remote.env，见 scripts/remote 开头。
#
# 路径参数（分镜、输出目录）都相对远程的仓库副本；out/ 不同步，出片放那里不会被覆盖。

set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

remote := "scripts/remote"

# 列出所有命令
default:
    @just --list --unsorted

# ───────────────────────────── 本机 ─────────────────────────────

# 本机检查：Zig 格式与语法、脚本与 Python 语法（不编译）
check:
    zig fmt --check build.zig src
    for f in build.zig src/*.zig; do zig ast-check "$f"; done
    for f in scripts/remote scripts/e2e.sh worker/run.sh worker/deploy.sh examples/speech-ssh.sh examples/assets/make.sh; do bash -n "$f"; done
    python3 -c 'import ast, sys; [ast.parse(open(f, encoding="utf-8").read(), f) for f in sys.argv[1:]]' worker/*.py data/map/prep/*.py scripts/*.py
    @echo "本机检查通过"

# 格式化 Zig 源码
fmt:
    zig fmt build.zig src

# ───────────────────────────── 远程：编译与测试 ─────────────────────────────

# 把仓库同步到远程
sync:
    {{remote}} sync

# 同步并编译 zz（默认 ReleaseSafe；可加 zig build 的参数）
build *args:
    {{remote}} build "$@"

# 单元测试
test:
    {{remote}} test

# 端到端测试：草稿出片两次、成片检查、Racket 测试、函数后端出片、纸模沙盘风格出片
e2e:
    {{remote}} e2e

# Racket 绑定的测试
rkt-test: sync
    {{remote}} sh 'raco make racket/zhenzhen/main.rkt racket/zhenzhen/catalog.rkt && raco test racket/zhenzhen'

# ───────────────────────────── 远程：运行 ─────────────────────────────

# 在远程仓库目录里执行命令（不同步、不编译）：just sh 'zz catalog --pretty'
sh +cmd:
    {{remote}} sh "$@"

# 运行 Racket 脚本（先同步、重编绑定）：just run examples/minute.rkt validate
run script *args:
    {{remote}} run "$@"

# 调用 zz 的一个命令（先编译）：just zz validate '{"storyboard":"examples/minute.json"}'
zz cmd request="{}": build
    {{just_executable()}} _zz "$1" "$2"

[private]
_zz cmd request:
    req=$(printf '%q' "$2"); {{remote}} sh "printf '%s' $req | zz $1 --pretty"

# 草稿出片（草稿配音、640×360）：just draft [分镜] [输出目录] [原文目录]
draft storyboard="examples/minute.json" out="out/draft" sources="examples/sources": build
    {{just_executable()}} _zz render "$(python3 -c 'import json, sys; s, o, d = sys.argv[1:]; print(json.dumps({"storyboard": s, "out": o, "draft": True, **({"sources_dir": d} if d else {})}))' "$@")"

# 正式出片：just render [分镜] [输出目录] [原文目录] [配音后端 local|draft|external]
render storyboard="examples/minute.json" out="out/render" sources="examples/sources" backend="local": build
    {{just_executable()}} _zz render "$(python3 -c 'import json, sys; s, o, d, b = sys.argv[1:]; print(json.dumps({"storyboard": s, "out": o, "backend": b, **({"sources_dir": d} if d else {})}))' "$@")"

# 配音健康检查，本机工作进程（不查缓存，真的合成一句；冷启动加载模型要一两分钟）
health: build
    {{just_executable()}} _zz health '{"backend":"local"}'

# 配音健康检查，经 examples/speech-ssh.sh 到实验室 GPU：just health-gpu 主机甲 主机乙
health-gpu +hosts: build
    {{just_executable()}} _zz health "$(python3 -c 'import json, sys; print(json.dumps({"backend": "command", "config": {"speech": {"command": ["$ZZ_ROOT/examples/speech-ssh.sh", *sys.argv[1:]]}}}))' "$@")"

# 取回远程文件（相对路径以远程工作目录为根）：just fetch repo/out/draft/minute.mp4 ~/Videos/
fetch path dest=".":
    {{remote}} fetch "$1" "$2"

# ───────────────────────────── 维护 ─────────────────────────────

# 部署或检查配音工作进程（装环境与权重并自检；已就绪时约 5 秒）：just deploy-worker [--gpu-host 主机甲]
deploy-worker *args: sync
    {{remote}} sh worker/deploy.sh "$@"

# 在远程生成示例曲库（片头曲、转场音效、铺底、片尾曲，numpy 合成，CC0）到 $ZZ_HOME/music：just music [--variants 3]
music *args: sync
    {{remote}} sh python3 scripts/make-music.py "$@"

# 重新生成样片的三张示例图并取回 examples/assets/
assets: sync
    {{remote}} sh examples/assets/make.sh
    for n in frontpage harbour small; do {{remote}} fetch "repo/examples/assets/$n.jpg" examples/assets/; done
