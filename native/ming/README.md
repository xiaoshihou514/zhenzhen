# Ming 原生配音服务（CUDA C++）

真真的主配音：Ming-3.0-tts-0.5B 的内置音色「灵心恬_中性」（引语用「灵嘉肴_中性」）。不依赖 PyTorch：
权重从 safetensors 直接读，矩阵乘用 cuBLAS，其余是自写内核；每一步录成 CUDA graph，多句同批生成。
协议与原先的 Python 版相同（`docs/设计.md` 4.2 节），`zz` 不用区分。算子级的规格见 `docs/规格.md`。

## 组成

| 文件 | 内容 |
| --- | --- |
| `src/tokenizer.*`、`src/unicode_tab.inc` | Qwen2 字节级 BPE 分词（码位表由 `tools/gen_unicode.cpp` 从 UnicodeData.txt 生成） |
| `src/text.*` | 拼音标注换同音字、清理、长句切段、按 IP 任务的模板拼提示词元 |
| `src/kernels.*`、`src/model.*` | 主干（Qwen2 24 层）、流匹配头（DiT 8 层、10 步 ODE、CFG）、聚合器、停止判断、VAE 解码与 ISTFT |
| `src/engine.*` | 批调度：槽位、CUDA graph 重放、收下结束的段、重试与漏读后的拆句重配 |
| `src/server.cpp` | `serve`（Unix 套接字常驻）、`stdio`、`connect`（按卡拉起并转发） |
| `tests/test_ref.cu` | 与官方参考数据逐段对齐（`ref/dump.py` 导出）、测每步耗时 |
| `tests/test_text.cpp` | 分词与提示的测试向量（不要显卡） |
| `deploy.sh`、`run.sh`、`cuda-overlay.sh` | 部署、启动、CUDA 12 与新 glibc 的头文件修补 |
| `voices.txt`、`homophones.json` | 中文内置音色表；拼音 → 读音唯一的同音字（`zzdev homophones` 生成：数据取自 Unicode 的 Unihan 数据库，Unicode License V3，© Unicode, Inc.；字频取自 jieba 的词典，MIT 许可） |

## 部署与运行

```sh
scripts/remote sh 'native/ming/deploy.sh --cuda CUDA12目录 [--weights-from 已有权重目录] [--gpu-host 主机甲]'
```

部署目录是 `$ZZ_TTS_HOME/ming-native`（`bin/`、`weights/`、`voices.txt`、`homophones.json`）。要 CUDA 12.x：
13.x 不再支持 GTX 1080（sm_61）；默认编 sm_61、75、86、89。新版 glibc（2.41 起）与 CUDA 12 的 `math_functions.h`
冲突，`cuda-overlay.sh` 在部署目录里做一个只修补这一个文件的覆盖层，不改原安装。

`zz` 经 `command` 后端用它：调用方配置里写 `examples/speech-ming.sh` 与候选主机（主机名不进仓库），脚本选好卡后
`ssh` 起 `native/ming/run.sh connect --gpu N`，连上那块卡上的常驻服务（没有就拉起；套接字
`/tmp/zz-用户/ming-native-devN.sock`，只有本用户能连）。服务空闲 30 分钟自己退出。

## 精度与速度

- **对齐**：逐段注入官方的输入时，预填充、流匹配头、聚合器、VAE 解码与官方 PyTorch 实现的相对误差都在
  1e-6～1e-5，分词与提示逐个词元相同；整句生成时舍入差会在几十步后放大成不同的录音（同一实现换卡也是这样），
  步数与官方相同或差一两步（`ming-test 权重 分词器目录 参考目录…`）。
- **随机数**：每段的起点噪声由“请求种子、段序号、步号”经 Philox 生成，与槽位、批大小无关，同一张卡上可重复。
  与官方代码同种子不会出同一份录音（噪声序列不同），所以模型名是 `Ming-3.0-tts-0.5B-cuda`，缓存与 Python 版分开。
- **精度**：主干、停止判断与 VAE 一律 fp32。有张量核心的卡（sm_70 以上）上，流匹配头与聚合器的矩阵乘默认用
  fp16 输入、fp32 累加（残差与归一化仍是 fp32），`--fp32` 关掉。24 句新闻经识别模型回读，两种精度的字错率相同
  （6.35%，错的几乎都是识别模型不认识的人名）。
- **速度**（稳态，不计加载；一步出 80 毫秒音频；“倍实时”是同批的总吞吐）：

  | 批大小 | 1080，fp32 | 2080 Ti，fp32 | 2080 Ti，流匹配头 fp16（默认） |
  | --- | --- | --- | --- |
  | 1 | 32 毫秒/步，2.5 倍 | 20 毫秒，3.9 倍 | 13 毫秒，6.1 倍 |
  | 8 | 51 毫秒，12.7 倍 | 28 毫秒，22.9 倍 | 17 毫秒，37.8 倍 |
  | 32 | 122 毫秒，21.1 倍 | 58 毫秒，44.2 倍 | 28 毫秒，92.7 倍 |
  | 64 | 181 毫秒，28.3 倍 | 101 毫秒，50.8 倍 | 49 毫秒，104 倍 |
  | 128 | — | 190 毫秒，53.8 倍 | 87 毫秒，118 倍 |

  对照：PyTorch 录图版在 1080 上批 64 是 16.7 倍、2080 Ti 上 36 倍。加载约 3～5 秒（权重在页缓存里时）。
- **漏读**：模型偶尔在句中提前停止、跳过后半句（例如“配音没有做完时，不出成片，保留分镜。”，官方代码同样如此，
  换种子也一样）。服务按每秒读出的字数判断（超过 5.9 字，正常是 4.2～5.2），把这一段在句内标点处拆开重配，
  回复里 `resplit` 记次数。

## 测试

```sh
make CUDA_HOME=覆盖层目录 HOSTCXX=g++-11 BUILD=目录             # 编译
目录/test-text 权重目录                                          # 分词（不要显卡）
目录/ming-test 权重/model.safetensors 权重目录 参考目录…         # 逐段对齐（参考数据由 ref/dump.py 导出）
目录/ming-test 权重/model.safetensors 权重目录 --bench 1 8 32 64 # 测速；MING_DIT_HALF=1 时流匹配头用 fp16
```
