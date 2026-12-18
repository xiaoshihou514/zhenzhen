#!/usr/bin/env bash
# 给 CUDA 12.x 做一个“覆盖层”安装目录：其余文件都链接到原安装，只修补 crt/math_functions.h。
#
# 原因：glibc 2.41 起，<math.h> 里 cospi、sinpi、rsqrt 等的声明带 noexcept，CUDA 12.x 的 math_functions.h
# 不带，nvcc 编译时报“exception specification is incompatible”。CUDA 13 修了，但 13 不再支持 GTX 1080（sm_61），
# 所以用 12.x 加这处修补。不改原安装，不需要管理员权限。
#
# 用法：cuda-overlay.sh 原CUDA目录 覆盖层目录      之后用 make CUDA_HOME=覆盖层目录
set -euo pipefail
src=$(cd "${1:?要给原 CUDA 目录}" && pwd)
dst=${2:?要给覆盖层目录}
[[ -x "$src/bin/nvcc" ]] || { echo "$src 下没有 bin/nvcc" >&2; exit 2; }
rm -rf "$dst"
mkdir -p "$dst"
dst=$(cd "$dst" && pwd)

link_all() {  # 源目录 目标目录 [不链接的名字…]：逐项链接
  local from=$1 to=$2
  shift 2
  mkdir -p "$to"
  local e name skip x
  for e in "$from"/* "$from"/.[!.]*; do
    [[ -e "$e" || -L "$e" ]] || continue
    name=$(basename "$e")
    skip=0
    for x in "$@"; do [[ "$name" == "$x" ]] && skip=1; done
    ((skip)) && continue
    ln -s "$e" "$to/$name"
  done
}

link_all "$src" "$dst" bin targets include
# bin：nvcc 按自己所在的位置找 nvcc.profile 与头文件，所以这两个复制过来，其余链接。
link_all "$src/bin" "$dst/bin" nvcc nvcc.profile
cp "$src/bin/nvcc" "$src/bin/nvcc.profile" "$dst/bin/"
arch=x86_64-linux
link_all "$src/targets" "$dst/targets" "$arch"
link_all "$src/targets/$arch" "$dst/targets/$arch" include
link_all "$src/targets/$arch/include" "$dst/targets/$arch/include" crt
link_all "$src/targets/$arch/include/crt" "$dst/targets/$arch/include/crt" math_functions.h
sed -E 's/^(extern __DEVICE_FUNCTIONS_DECL__ __device_builtin__ (double|float) +(rsqrt|rsqrtf|sinpi|sinpif|cospi|cospif)\((double|float) x\));/\1 noexcept (true);/' \
  "$src/targets/$arch/include/crt/math_functions.h" > "$dst/targets/$arch/include/crt/math_functions.h"
n=$(grep -c 'noexcept (true);' "$dst/targets/$arch/include/crt/math_functions.h" || true)
[[ "$n" -ge 6 ]] || { echo "修补没有生效（只改了 $n 处），CUDA 版本可能不同" >&2; exit 1; }
ln -s "targets/$arch/include" "$dst/include"
echo "覆盖层：$dst（修补了 $n 处声明）"
