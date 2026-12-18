# Ming 参考数据导出（对齐原生实现用）

`dump.py` 用官方推理代码（固定提交 `c88c023`）与权重，在 fp32、关闭 autocast 的条件下对几句文字导出每一段的中间结果，
给 `tests/test_ref.cu`（`ming-test`）逐段注入、比对。这是模型推理的参考，所以留在 Python。

```sh
# 在有显卡的机器上，用评测环境（torch 2.6.0+cu124、transformers 4.46.3）：
HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 python dump.py 输出目录 --src 官方推理代码目录 --model 权重目录 \
    [--texts 句子.json] [--only id,…] [--seed 1234] [--split] [--deep 1,-1] [--no-selfcheck]
```

- 不给 `--texts` 时导内置三句：`short`（短句）、`news40`（约 40 字的新闻句）、`long`（带逗号的长句）。
- 每句一个子目录：`manifest.json` 写明每个张量的含义、形状与维度，张量是同名的 `.npy`；`summary.json` 是全部句子的摘要
  （版本、设备、权重指纹）。主要的张量：`input_ids`、`prefill_hidden`、`step_z`、`step_noise`（每步的起点噪声，测试时注入）、
  `ode_t_emb`、`latents`、`step_agg_out`、`vae_*`、`wave`、`wave_trimmed`；`--deep` 列出的步另有主干、流匹配头、聚合器的逐层细目。
- 默认用官方的 `generate` 再跑一遍，核对导出的潜变量与官方逐位相同（`selfcheck`）。
- `--split` 按官方默认约 24 字在标点处切段，逐段导出。

远程的参考数据在 `$ZZ_TTS_HOME/ming-native/` 下：`ref/`（1080 机器）、`ref-2080ti/`（2080 Ti 机器）、`ref-split/`（切段）。
两张卡的结果不逐位相同（矩阵乘的舍入不同），对齐时用同一张卡的那套。
