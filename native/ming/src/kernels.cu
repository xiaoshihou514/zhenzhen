#include "kernels.cuh"

#include <cmath>

#include <cuda_fp16.h>

namespace ming {

namespace {

constexpr int H = 896, NH = 14, NKV = 2, HD = 64, QKV = 1152, ML = 512;

__device__ inline float warp_sum(float v) {
  for (int o = 16; o > 0; o >>= 1) v += __shfl_xor_sync(0xffffffff, v, o);
  return v;
}
__device__ inline float warp_max(float v) {
  for (int o = 16; o > 0; o >>= 1) v = fmaxf(v, __shfl_xor_sync(0xffffffff, v, o));
  return v;
}
// 整个线程块求和（blockDim 是 32 的倍数，不超过 1024）。
__device__ float block_sum(float v) {
  __shared__ float sh[32];
  int lane = threadIdx.x & 31, w = threadIdx.x >> 5;
  v = warp_sum(v);
  __syncthreads();
  if (lane == 0) sh[w] = v;
  __syncthreads();
  int nw = (blockDim.x + 31) >> 5;
  v = (threadIdx.x < nw) ? sh[threadIdx.x] : 0.f;
  if (w == 0) v = warp_sum(v);
  if (threadIdx.x == 0) sh[0] = v;
  __syncthreads();
  float r = sh[0];
  __syncthreads();
  return r;
}
__device__ float block_max(float v) {
  __shared__ float sh[32];
  int lane = threadIdx.x & 31, w = threadIdx.x >> 5;
  v = warp_max(v);
  __syncthreads();
  if (lane == 0) sh[w] = v;
  __syncthreads();
  int nw = (blockDim.x + 31) >> 5;
  v = (threadIdx.x < nw) ? sh[threadIdx.x] : -INFINITY;
  if (w == 0) v = warp_max(v);
  if (threadIdx.x == 0) sh[0] = v;
  __syncthreads();
  float r = sh[0];
  __syncthreads();
  return r;
}

__global__ void k_embed(const uint16_t* t, const int* ids, int dim, float* out) {
  int r = blockIdx.x;
  const uint16_t* row = t + (size_t)ids[r] * dim;
  for (int d = threadIdx.x; d < dim; d += blockDim.x) out[(size_t)r * dim + d] = __uint_as_float((uint32_t)row[d] << 16);
}

__global__ void k_rmsnorm(const float* x, int ldx, const float* w, float* y, int ldy, int dim, float eps) {
  const float* xr = x + (size_t)blockIdx.x * ldx;
  float* yr = y + (size_t)blockIdx.x * ldy;
  float ss = 0.f;
  for (int d = threadIdx.x; d < dim; d += blockDim.x) ss += xr[d] * xr[d];
  ss = block_sum(ss);
  float r = rsqrtf(ss / dim + eps);
  for (int d = threadIdx.x; d < dim; d += blockDim.x) yr[d] = w[d] * (xr[d] * r);
}

__global__ void k_add_bias(float* y, const float* b, int n, int ldy) {
  float* yr = y + (size_t)blockIdx.x * ldy;
  for (int d = threadIdx.x; d < n; d += blockDim.x) yr[d] += b[d];
}

__global__ void k_rope_neox(float* qkv, const int* pos, const float* inv) {
  float* row = qkv + (size_t)blockIdx.x * QKV;
  float p = (float)pos[blockIdx.x];
  // 16 个头（14 查询 + 2 键）× 32 对
  for (int t = threadIdx.x; t < (NH + NKV) * 32; t += blockDim.x) {
    int h = t >> 5, j = t & 31;
    float* x = row + h * HD;
    float a = p * inv[j];
    float c = cosf(a), s = sinf(a);
    float x1 = x[j], x2 = x[j + 32];
    x[j] = x1 * c + (-x2) * s;
    x[j + 32] = x2 * c + x1 * s;
  }
}

__global__ void k_rope_inter(float* qkv, int seq, const float* ct, const float* st) {
  float* row = qkv + (size_t)blockIdx.x * 3072;
  int p = blockIdx.x % seq;
  // q、k 各 16 头 × 32 对
  for (int t = threadIdx.x; t < 2 * 16 * 32; t += blockDim.x) {
    int which = t >> 9, h = (t >> 5) & 15, j = t & 31;
    float* x = row + which * 1024 + h * 64;
    float c = ct[p * 64 + 2 * j], s = st[p * 64 + 2 * j];
    float x1 = x[2 * j], x2 = x[2 * j + 1];
    x[2 * j] = x1 * c + (-x2) * s;
    x[2 * j + 1] = x2 * c + x1 * s;
  }
}

// grid (len, 14)，128 线程。
__global__ void k_attn_causal(const float* qkv, float* out, int window) {
  extern __shared__ float sc[];
  __shared__ float q[HD];
  int i = blockIdx.x, h = blockIdx.y, g = h / (NH / NKV);
  int lo = window > 0 ? max(0, i - window + 1) : 0;
  int nk = i - lo + 1;
  if (threadIdx.x < HD) q[threadIdx.x] = qkv[(size_t)i * QKV + h * HD + threadIdx.x];
  __syncthreads();
  float mx = -INFINITY;
  for (int t = threadIdx.x; t < nk; t += blockDim.x) {
    const float* k = qkv + (size_t)(lo + t) * QKV + H + g * HD;
    float s = 0.f;
#pragma unroll 16
    for (int d = 0; d < HD; d++) s += q[d] * k[d];
    s *= 0.125f;
    sc[t] = s;
    mx = fmaxf(mx, s);
  }
  mx = block_max(mx);
  float sum = 0.f;
  for (int t = threadIdx.x; t < nk; t += blockDim.x) {
    float e = expf(sc[t] - mx);
    sc[t] = e;
    sum += e;
  }
  sum = block_sum(sum);
  // 128 线程：两半各管一半的键，最后相加。
  __shared__ float part[2][HD];
  int d = threadIdx.x & 63, half = threadIdx.x >> 6;
  float acc = 0.f;
  for (int t = half; t < nk; t += 2) acc += sc[t] * qkv[(size_t)(lo + t) * QKV + H + NKV * HD + g * HD + d];
  part[half][d] = acc;
  __syncthreads();
  if (threadIdx.x < HD) out[(size_t)i * H + h * HD + d] = (part[0][d] + part[1][d]) / sum;
}

__global__ void k_kv_prefill(const float* qkv, int len, float* K, float* V) {
  int i = blockIdx.x;
  for (int t = threadIdx.x; t < NKV * HD; t += blockDim.x) {
    int g = t / HD, d = t % HD;
    K[((size_t)g * ML + i) * HD + d] = qkv[(size_t)i * QKV + H + t];
    V[((size_t)g * ML + i) * HD + d] = qkv[(size_t)i * QKV + H + NKV * HD + t];
  }
}

__global__ void k_kv_decode(const float* qkv, float* K, float* V, const int* pos) {
  int b = blockIdx.x, p = pos[b];
  for (int t = threadIdx.x; t < NKV * HD; t += blockDim.x) {
    int g = t / HD, d = t % HD;
    size_t o = (((size_t)b * NKV + g) * ML + p) * HD + d;
    K[o] = qkv[(size_t)b * QKV + H + t];
    V[o] = qkv[(size_t)b * QKV + H + NKV * HD + t];
  }
}

// grid (n, 14)，128 线程。
__global__ void k_attn_decode(const float* qkv, const float* K, const float* V, const int* pos, float* out) {
  __shared__ float sc[ML];
  __shared__ float q[HD];
  int b = blockIdx.x, h = blockIdx.y, g = h / (NH / NKV);
  int nk = pos[b] + 1;
  if (threadIdx.x < HD) q[threadIdx.x] = qkv[(size_t)b * QKV + h * HD + threadIdx.x];
  __syncthreads();
  const float* Kb = K + ((size_t)b * NKV + g) * ML * HD;
  const float* Vb = V + ((size_t)b * NKV + g) * ML * HD;
  float mx = -INFINITY;
  for (int t = threadIdx.x; t < nk; t += blockDim.x) {
    const float* k = Kb + (size_t)t * HD;
    float s = 0.f;
#pragma unroll 16
    for (int d = 0; d < HD; d++) s += q[d] * k[d];
    s *= 0.125f;
    sc[t] = s;
    mx = fmaxf(mx, s);
  }
  mx = block_max(mx);
  float sum = 0.f;
  for (int t = threadIdx.x; t < nk; t += blockDim.x) {
    float e = expf(sc[t] - mx);
    sc[t] = e;
    sum += e;
  }
  sum = block_sum(sum);
  __shared__ float part[2][HD];
  int d = threadIdx.x & 63, half = threadIdx.x >> 6;
  float acc = 0.f;
  for (int t = half; t < nk; t += 2) acc += sc[t] * Vb[(size_t)t * HD + d];
  part[half][d] = acc;
  __syncthreads();
  if (threadIdx.x < HD) out[(size_t)b * H + h * HD + d] = (part[0][d] + part[1][d]) / sum;
}

__global__ void k_silu_mul(const float* gu, float* h, int rows, int inter) {
  size_t n = (size_t)rows * inter;
  for (size_t k = blockIdx.x * (size_t)blockDim.x + threadIdx.x; k < n; k += (size_t)gridDim.x * blockDim.x) {
    size_t r = k / inter, c = k % inter;
    float g = gu[r * 2 * inter + c], u = gu[r * 2 * inter + inter + c];
    h[k] = (g / (1.f + expf(-g))) * u;
  }
}

__global__ void k_gelu(float* x, size_t n) {
  for (size_t k = blockIdx.x * (size_t)blockDim.x + threadIdx.x; k < n; k += (size_t)gridDim.x * blockDim.x) {
    float v = x[k];
    x[k] = 0.5f * v * (1.f + tanhf(0.7978845608028654f * (v + 0.044715f * v * v * v)));
  }
}

__global__ void k_silu(float* x, size_t n) {
  for (size_t k = blockIdx.x * (size_t)blockDim.x + threadIdx.x; k < n; k += (size_t)gridDim.x * blockDim.x) {
    float v = x[k];
    x[k] = v / (1.f + expf(-v));
  }
}

// grid (nseq, 16)，64 线程（一个线程一维）。
__global__ void k_attn_small(const float* qkv, float* out, int seq) {
  __shared__ float sc[4][4];
  __shared__ float red[2];
  int sidx = blockIdx.x, h = blockIdx.y, d = threadIdx.x;
  const float* base = qkv + (size_t)sidx * seq * 3072;
  for (int i = 0; i < seq; i++) {
    float qi = base[(size_t)i * 3072 + h * 64 + d];
    for (int j = 0; j < seq; j++) {
      float v = qi * base[(size_t)j * 3072 + 1024 + h * 64 + d];
      v = warp_sum(v);
      if ((d & 31) == 0) red[d >> 5] = v;
      __syncthreads();
      if (d == 0) sc[i][j] = (red[0] + red[1]) * 0.125f;
      __syncthreads();
    }
  }
  for (int i = 0; i < seq; i++) {
    float mx = -INFINITY;
    for (int j = 0; j < seq; j++) mx = fmaxf(mx, sc[i][j]);
    float sum = 0.f, acc = 0.f;
    for (int j = 0; j < seq; j++) {
      float e = expf(sc[i][j] - mx);
      sum += e;
      acc += e * base[(size_t)j * 3072 + 2048 + h * 64 + d];
    }
    out[((size_t)sidx * seq + i) * 1024 + h * 64 + d] = acc / sum;
  }
}

__global__ void k_build_dit(float* seq, const float* temb, const float* cemb, const float* cbias, const float* hemb,
                            const float* xemb, int n) {
  int r = blockIdx.x;  // 0 … 2n-1
  int b = r % n;
  bool cond = r < n;
  float* s = seq + (size_t)r * 3 * 1024;
  for (int d = threadIdx.x; d < 1024; d += blockDim.x) {
    s[d] = temb[d] + (cond ? cemb[(size_t)b * 1024 + d] : cbias[d]);
    s[1024 + d] = hemb[(size_t)b * 1024 + d];
    s[2048 + d] = xemb[(size_t)b * 1024 + d];
  }
}

__global__ void k_cfg(float* y, const float* out, float dt, float cfg, int n) {
  int b = blockIdx.x, d = threadIdx.x;
  float p = out[(size_t)b * 64 + d], nl = out[(size_t)(b + n) * 64 + d];
  float v = p + (p - nl) * cfg;
  y[(size_t)b * 64 + d] = y[(size_t)b * 64 + d] + v * dt;
}

__global__ void k_build_agg(float* seq, const float* word, const float* xemb) {
  int b = blockIdx.x;
  float* s = seq + (size_t)b * 2 * 1024;
  for (int d = threadIdx.x; d < 1024; d += blockDim.x) {
    s[d] = word[d];
    s[1024 + d] = xemb[(size_t)b * 1024 + d];
  }
}

__device__ inline uint4 philox(uint4 c, uint2 k) {
  for (int r = 0; r < 10; r++) {
    unsigned hi0 = __umulhi(0xD2511F53u, c.x), lo0 = 0xD2511F53u * c.x;
    unsigned hi1 = __umulhi(0xCD9E8D57u, c.z), lo1 = 0xCD9E8D57u * c.z;
    c = make_uint4(hi1 ^ c.y ^ k.x, lo1, hi0 ^ c.w ^ k.y, lo0);
    k.x += 0x9E3779B9u;
    k.y += 0xBB67AE85u;
  }
  return c;
}

// n 行 × 16 线程，每个线程出 4 个数。
__global__ void k_noise(float* y, const unsigned long long* seed, const int* step, const int* use_ovr,
                        const float* ovr, int n) {
  int b = blockIdx.x, t = threadIdx.x;
  if (use_ovr[b]) {
    for (int d = t; d < 64; d += blockDim.x) y[(size_t)b * 64 + d] = ovr[((size_t)b * 512 + step[b]) * 64 + d];
    return;
  }
  unsigned long long s = seed[b];
  uint4 r = philox(make_uint4((unsigned)step[b], (unsigned)t, 0x4D696E67u, 0u), make_uint2((unsigned)s, (unsigned)(s >> 32)));
  const float k = 2.3283064365386963e-10f;  // 2^-32
  float u1 = ((float)r.x + 1.f) * k, u2 = ((float)r.y + 0.5f) * k;
  float u3 = ((float)r.z + 1.f) * k, u4 = ((float)r.w + 0.5f) * k;
  u1 = fminf(u1, 1.f);
  u3 = fminf(u3, 1.f);
  float m1 = sqrtf(-2.f * logf(u1)), m2 = sqrtf(-2.f * logf(u3));
  float* o = y + (size_t)b * 64 + 4 * t;
  o[0] = m1 * cospif(2.f * u2);
  o[1] = m1 * sinpif(2.f * u2);
  o[2] = m2 * cospif(2.f * u4);
  o[3] = m2 * sinpif(2.f * u4);
}

// n 个线程块 × 64 线程。
__global__ void k_step_update(const float* y, const float* logits, float* hist, float* out, int* step, int* nout,
                              const int* budget, const int* active, int* done, int* stopped, int* adv) {
  int b = blockIdx.x, d = threadIdx.x;
  __shared__ int go;
  if (d == 0) go = active[b] && !done[b];
  __syncthreads();
  if (!go) {
    if (d == 0) adv[b] = 0;
    return;
  }
  int k = nout[b];
  float v = y[(size_t)b * 64 + d];
  out[((size_t)b * 512 + k) * 64 + d] = v;
  hist[(size_t)b * 64 + d] = v;
  __syncthreads();
  if (d == 0) {
    float l0 = logits[b * 2], l1 = logits[b * 2 + 1];
    float m = fmaxf(l0, l1);
    float e0 = expf(l0 - m), e1 = expf(l1 - m);
    float p = e1 / (e0 + e1);
    int s = step[b];
    nout[b] = k + 1;
    step[b] = s + 1;
    int fin = 0;
    if (p > 0.5f && s > 3) {
      fin = 1;
      stopped[b] = 1;
    } else if (k + 1 >= budget[b]) {
      fin = 1;
    }
    done[b] = fin;
    adv[b] = fin ? 0 : 1;
  }
}

__global__ void k_advance(int* pos, const int* adv, int n) {
  int b = blockIdx.x * blockDim.x + threadIdx.x;
  if (b < n) pos[b] += adv[b];
}

__global__ void k_upsample4(const float* h, float* u, int frames) {
  int i = blockIdx.x;  // 输出位置 0 … 4N-1
  // align_corners=False：c = (i + 0.5)/4 - 0.5，夹到 ≥ 0
  float c = ((float)i + 0.5f) * 0.25f - 0.5f;
  if (c < 0.f) c = 0.f;
  int i0 = (int)floorf(c);
  if (i0 > frames - 1) i0 = frames - 1;
  int i1 = i0 + (i0 < frames - 1 ? 1 : 0);
  float l1 = c - (float)i0, l0 = 1.f - l1;
  for (int d = threadIdx.x; d < 896; d += blockDim.x)
    u[(size_t)i * 896 + d] = l0 * h[(size_t)i0 * 896 + d] + l1 * h[(size_t)i1 * 896 + d];
}

__global__ void k_spec(const float* head, cufftComplex* spec, int T) {
  int t = blockIdx.x;
  const float* x = head + (size_t)t * 3530;
  for (int f = threadIdx.x; f < 1765; f += blockDim.x) {
    float mag = fminf(expf(x[f]), 100.f);
    float ph = x[1765 + f];
    spec[(size_t)t * 1765 + f] = make_cuFloatComplex(mag * cosf(ph), mag * sinf(ph));
  }
}

// 每个输出采样一个线程：找出覆盖它的帧（最多 4 帧）求和。
__global__ void k_ola(const float* frames, const float* window, float* wave, int T) {
  const int pad = (3528 - 882) / 2;  // 1323
  long long nout = (long long)T * 882;
  long long o = blockIdx.x * (long long)blockDim.x + threadIdx.x;
  if (o >= nout) return;
  long long p = o + pad;  // 在未裁剪的输出里的位置
  long long t_hi = p / 882;
  long long t_lo = (p - 3528) / 882 + 1;
  if (p < 3528) t_lo = 0;
  if (t_hi > T - 1) t_hi = T - 1;
  float acc = 0.f, env = 0.f;
  const float inv_n = 1.f / 3528.f;
  for (long long t = t_lo; t <= t_hi; t++) {
    int k = (int)(p - t * 882);
    if (k < 0 || k >= 3528) continue;
    float w = window[k];
    acc += frames[(size_t)t * 3528 + k] * inv_n * w;
    env += w * w;
  }
  wave[o] = acc / env;
}

__global__ void k_to_half(const float* x, int rows, int cols, int ldx, __half* out) {
  size_t n = (size_t)rows * cols;
  for (size_t k = blockIdx.x * (size_t)blockDim.x + threadIdx.x; k < n; k += (size_t)gridDim.x * blockDim.x) {
    size_t r = k / cols, c = k % cols;
    out[k] = __float2half_rn(x[r * ldx + c]);
  }
}

inline int blocks_for(size_t n, int th) {
  size_t b = (n + th - 1) / th;
  return (int)(b > 65535 ? 65535 : (b == 0 ? 1 : b));
}

}  // namespace

void embed_bf16(const uint16_t* table, const int* ids, int n, int dim, float* out, cudaStream_t s) {
  k_embed<<<n, 256, 0, s>>>(table, ids, dim, out);
}
void rmsnorm(const float* x, int ldx, const float* w, float* y, int ldy, int rows, int dim, float eps, cudaStream_t s) {
  k_rmsnorm<<<rows, 256, 0, s>>>(x, ldx, w, y, ldy, dim, eps);
}
void add_bias(float* y, const float* b, int rows, int n, int ldy, cudaStream_t s) {
  k_add_bias<<<rows, 256, 0, s>>>(y, b, n, ldy);
}
void rope_neox(float* qkv, int rows, const int* pos, const float* inv_freq, cudaStream_t s) {
  k_rope_neox<<<rows, 256, 0, s>>>(qkv, pos, inv_freq);
}
void rope_interleaved(float* qkv, int rows, int seq, const float* ct, const float* st, cudaStream_t s) {
  k_rope_inter<<<rows, 256, 0, s>>>(qkv, seq, ct, st);
}
void attn_causal(const float* qkv, float* out, int len, int window, cudaStream_t s) {
  int maxk = window > 0 ? window : len;
  k_attn_causal<<<dim3(len, NH), 128, maxk * sizeof(float), s>>>(qkv, out, window);
}
void kv_store_prefill(const float* qkv, int len, float* Kl, float* Vl, cudaStream_t s) {
  k_kv_prefill<<<len, 128, 0, s>>>(qkv, len, Kl, Vl);
}
void attn_decode(const float* qkv, float* K, float* V, const int* pos, float* out, int n, cudaStream_t s) {
  k_kv_decode<<<n, 128, 0, s>>>(qkv, K, V, pos);
  k_attn_decode<<<dim3(n, NH), 128, 0, s>>>(qkv, K, V, pos, out);
}
void silu_mul(const float* gu, float* h, int rows, int inter, cudaStream_t s) {
  k_silu_mul<<<blocks_for((size_t)rows * inter, 256), 256, 0, s>>>(gu, h, rows, inter);
}
void gelu_tanh(float* x, size_t n, cudaStream_t s) { k_gelu<<<blocks_for(n, 256), 256, 0, s>>>(x, n); }
void to_half(const float* x, int rows, int cols, int ldx, void* out, cudaStream_t s) {
  k_to_half<<<blocks_for((size_t)rows * cols, 256), 256, 0, s>>>(x, rows, cols, ldx, (__half*)out);
}
void silu_inplace(float* x, size_t n, cudaStream_t s) { k_silu<<<blocks_for(n, 256), 256, 0, s>>>(x, n); }
void attn_small(const float* qkv, float* out, int nseq, int seq, cudaStream_t s) {
  k_attn_small<<<dim3(nseq, 16), 64, 0, s>>>(qkv, out, seq);
}
void build_dit_seq(float* seq, const float* temb, const float* cemb, const float* cbias, const float* hemb,
                   const float* xemb, int n, cudaStream_t s) {
  k_build_dit<<<2 * n, 256, 0, s>>>(seq, temb, cemb, cbias, hemb, xemb, n);
}
void cfg_update(float* y, const float* out, float dt, float cfg, int n, cudaStream_t s) {
  k_cfg<<<n, 64, 0, s>>>(y, out, dt, cfg, n);
}
void build_agg_seq(float* seq, const float* word, const float* xemb, int n, cudaStream_t s) {
  k_build_agg<<<n, 256, 0, s>>>(seq, word, xemb);
}
void make_noise(float* y, const unsigned long long* seed, const int* step, const int* use_ovr, const float* ovr,
                int n, cudaStream_t s) {
  k_noise<<<n, 16, 0, s>>>(y, seed, step, use_ovr, ovr, n);
}
void step_update(const float* y, const float* stop_logits, float* hist, float* out, int* step, int* nout,
                 const int* budget, const int* active, int* done, int* stopped, int* adv, int n, cudaStream_t s) {
  k_step_update<<<n, 64, 0, s>>>(y, stop_logits, hist, out, step, nout, budget, active, done, stopped, adv);
}
void advance(int* pos, const int* adv, int n, cudaStream_t s) { k_advance<<<(n + 63) / 64, 64, 0, s>>>(pos, adv, n); }
void upsample4(const float* h, float* u, int frames, cudaStream_t s) { k_upsample4<<<4 * frames, 256, 0, s>>>(h, u, frames); }
void make_spec(const float* head, cufftComplex* spec, int T, cudaStream_t s) { k_spec<<<T, 256, 0, s>>>(head, spec, T); }
void overlap_add(const float* frames, const float* window, float* wave, int T, cudaStream_t s) {
  long long n = (long long)T * 882;
  k_ola<<<(unsigned)((n + 255) / 256), 256, 0, s>>>(frames, window, wave, T);
}

}  // namespace ming
