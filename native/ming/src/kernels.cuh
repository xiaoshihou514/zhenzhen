// 显卡内核（都是 fp32；矩阵乘走 cuBLAS，见 model.cu）。
#pragma once

#include <cstdint>

#include <cuda_runtime.h>
#include <cufft.h>

namespace ming {

// 嵌入查表：bf16 表 → fp32。
void embed_bf16(const uint16_t* table, const int* ids, int n, int dim, float* out, cudaStream_t s);
// RMSNorm：y = w ⊙ x·rsqrt(mean(x²)+eps)。x、y 的行距可以不同（只取某些行时用）。
void rmsnorm(const float* x, int ldx, const float* w, float* y, int ldy, int rows, int dim, float eps, cudaStream_t s);
void add_bias(float* y, const float* b, int rows, int n, int ldy, cudaStream_t s);
// 主干与 VAE 的“前后两半”式 RoPE：对 qkv 行里的 14 个查询头与 2 个键头就地旋转。pos[行] 是位置。
void rope_neox(float* qkv, int rows, const int* pos, const float* inv_freq, cudaStream_t s);
// DiT 与聚合器的交错式 RoPE：每 seq 行一个序列，第 r 行的位置是 r % seq。cos、sin 表 [seq][64]。
void rope_interleaved(float* qkv, int rows, int seq, const float* cos_t, const float* sin_t, cudaStream_t s);
// 预填充或 VAE 的注意力（因果；window>0 时只看最近 window 个位置）。qkv [len][1152] → out [len][896]。
void attn_causal(const float* qkv, float* out, int len, int window, cudaStream_t s);
// 把预填充的 K、V 拷进槽位的缓存（每层一次）。Kl、Vl 指向该层、该槽位的 [2][512][64]。
void kv_store_prefill(const float* qkv, int len, float* Kl, float* Vl, cudaStream_t s);
// 解码一步：n 行各写自己位置的 K、V，再对缓存 0…pos 做注意力。K、V 指向该层 [槽][2][512][64]。
void attn_decode(const float* qkv, float* K, float* V, const int* pos, float* out, int n, cudaStream_t s);
// h = silu(gu[:, :inter]) ⊙ gu[:, inter:]
void silu_mul(const float* gu, float* h, int rows, int inter, cudaStream_t s);
void gelu_tanh(float* x, size_t n, cudaStream_t s);
void silu_inplace(float* x, size_t n, cudaStream_t s);
// fp32 → fp16（行距可以不同于列数）。
void to_half(const float* x, int rows, int cols, int ldx, void* out, cudaStream_t s);
// DiT、聚合器的注意力：每个序列 seq 个词元、16 头，无掩码。qkv [行][3072] → out [行][1024]。
void attn_small(const float* qkv, float* out, int nseq, int seq, cudaStream_t s);

// 流匹配头：拼序列 [2n][3][1024]：第 0 个词元 t_emb + c_emb（无条件的一半 c_emb 只是偏置），
// 第 1 个历史的嵌入，第 2 个当前状态的嵌入。
void build_dit_seq(float* seq, const float* temb, const float* cemb, const float* cbias, const float* hemb,
                   const float* xemb, int n, cudaStream_t s);
// y += (pred + (pred - null)·cfg)·dt。out [2n][64]：前 n 行有条件，后 n 行无条件。
void cfg_update(float* y, const float* out, float dt, float cfg, int n, cudaStream_t s);
// 聚合器的序列 [n][2][1024]：类别向量、潜变量的嵌入。
void build_agg_seq(float* seq, const float* word, const float* xemb, int n, cudaStream_t s);

// 每行的起点噪声：Philox4×32-10（键 = 种子键，计数 = 步号）+ Box-Muller，64 个正态数。
// use_ovr[b] 非零时改用注入的噪声 ovr[b][步号][64]（测试用）。
void make_noise(float* y, const unsigned long long* seed, const int* step, const int* use_ovr, const float* ovr,
                int n, cudaStream_t s);
// 一步收尾：停止判断、收下潜变量、更新历史与步数、记下是否推进位置。
void step_update(const float* y, const float* stop_logits, float* hist, float* out, int* step, int* nout,
                 const int* budget, const int* active, int* done, int* stopped, int* adv, int n, cudaStream_t s);
void advance(int* pos, const int* adv, int n, cudaStream_t s);

// VAE：线性上采样 ×4（align_corners=False）。h [N][896] → u [4N][896]。
void upsample4(const float* h, float* u, int frames, cudaStream_t s);
// 头部输出 [T][3530] → 复数谱 [T][1765]：mag = min(exp(x), 100)，phase。
void make_spec(const float* head, cufftComplex* spec, int T, cudaStream_t s);
// 逆变换后的帧 [T][3528]：乘窗与 1/n，重叠相加，裁两端，除以窗平方的包络 → 波形 [T·882]。
void overlap_add(const float* frames, const float* window, float* wave, int T, cudaStream_t s);

}  // namespace ming
