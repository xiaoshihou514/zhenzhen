#include "model.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "files.h"
#include "kernels.cuh"

namespace ming {

#define BLAS_OK(x)                                                                \
  do {                                                                            \
    cublasStatus_t s_ = (x);                                                      \
    if (s_ != CUBLAS_STATUS_SUCCESS)                                              \
      throw Error(fmt("cuBLAS 出错（%s:%d）：状态 %d", __FILE__, __LINE__, (int)s_)); \
  } while (0)
#define FFT_OK(x)                                                                 \
  do {                                                                            \
    cufftResult r_ = (x);                                                         \
    if (r_ != CUFFT_SUCCESS)                                                      \
      throw Error(fmt("cuFFT 出错（%s:%d）：状态 %d", __FILE__, __LINE__, (int)r_)); \
  } while (0)

uint64_t seed_key(uint64_t seed, uint64_t index) {
  // splitmix64，把请求的种子与段序号混成一个键。
  uint64_t z = seed * 0x9E3779B97F4A7C15ull + index + 0x632BE59BD9B4E019ull;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
  return z ^ (z >> 31);
}

namespace {
constexpr int kVaeMaxFrames = 512;
}

Model::~Model() {
  for (auto& [n, g] : graphs_) cudaGraphExecDestroy(g);
  if (fft_) cufftDestroy(fft_);
  if (blas_) cublasDestroy(blas_);
  for (void* p : allocs_) cudaFree(p);
  if (host_status_) cudaFreeHost(host_status_);
  if (st_) cudaStreamDestroy(st_);
}

float* Model::dalloc(size_t n) {
  void* p = nullptr;
  CUDA_OK(cudaMalloc(&p, std::max<size_t>(n, 1) * sizeof(float)));
  CUDA_OK(cudaMemset(p, 0, std::max<size_t>(n, 1) * sizeof(float)));
  allocs_.push_back(p);
  return (float*)p;
}

void Model::linear(const float* x, int m, int k, const float* w, int n, const float* b, float* y, float beta, int ldx,
                   int ldy) {
  if (ldx < 0) ldx = k;
  if (ldy < 0) ldy = n;
  const float alpha = 1.f;
  auto h = half_.find(w);
  if (h != half_.end() && (size_t)m * k <= x_half_n_) {
    to_half(x, m, k, ldx, x_half_, st_);
    BLAS_OK(cublasGemmEx(blas_, CUBLAS_OP_T, CUBLAS_OP_N, n, m, k, &alpha, h->second, CUDA_R_16F, k, x_half_, CUDA_R_16F, k,
                         &beta, y, CUDA_R_32F, ldy, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT_TENSOR_OP));
  } else {
    BLAS_OK(cublasSgemm(blas_, CUBLAS_OP_T, CUBLAS_OP_N, n, m, k, &alpha, w, k, x, ldx, &beta, y, ldy));
  }
  if (b) add_bias(y, b, m, n, ldy, st_);
}

void Model::load(const std::string& path, int max_slots, int device, bool graph, bool dit_half) {
  double t0 = now_seconds();
  use_graph_ = graph;
  max_b_ = max_slots;
  CUDA_OK(cudaSetDevice(device));
  cudaDeviceProp prop;
  CUDA_OK(cudaGetDeviceProperties(&prop, device));
  dev_name_ = fmt("cuda:%d %s", device, prop.name);
  CUDA_OK(cudaStreamCreateWithFlags(&st_, cudaStreamNonBlocking));
  BLAS_OK(cublasCreate(&blas_));
  BLAS_OK(cublasSetStream(blas_, st_));
  BLAS_OK(cublasSetMathMode(blas_, CUBLAS_PEDANTIC_MATH));  // 纯 fp32，不用 TF32
  ws_ = dalloc(8 << 20);  // 32 MB
  BLAS_OK(cublasSetWorkspace(blas_, ws_, (size_t)(8 << 20) * sizeof(float)));

  SafeTensors st(path);
  auto up = [&](const std::vector<float>& h) {
    float* d = dalloc(h.size());
    CUDA_OK(cudaMemcpy(d, h.data(), h.size() * sizeof(float), cudaMemcpyHostToDevice));
    weight_bytes_ += h.size() * sizeof(float);
    return d;
  };
  auto W = [&](const std::string& name, std::vector<int64_t> shape = {}) { return up(st.f32(name, shape)); };
  auto cat = [&](std::vector<std::string> names) {
    std::vector<float> all;
    for (auto& n : names) {
      auto v = st.f32(n);
      all.insert(all.end(), v.begin(), v.end());
    }
    return up(all);
  };
  auto qwen = [&](const std::string& pre, Qwen2Layer* L) {
    for (int i = 0; i < kLayers; i++) {
      std::string p = pre + std::to_string(i) + ".";
      L[i].ln1 = W(p + "input_layernorm.weight", {kHidden});
      L[i].wqkv = cat({p + "self_attn.q_proj.weight", p + "self_attn.k_proj.weight", p + "self_attn.v_proj.weight"});
      L[i].bqkv = cat({p + "self_attn.q_proj.bias", p + "self_attn.k_proj.bias", p + "self_attn.v_proj.bias"});
      L[i].wo = W(p + "self_attn.o_proj.weight", {kHidden, kHidden});
      L[i].ln2 = W(p + "post_attention_layernorm.weight", {kHidden});
      L[i].wgu = cat({p + "mlp.gate_proj.weight", p + "mlp.up_proj.weight"});
      L[i].wd = W(p + "mlp.down_proj.weight", {kHidden, kInter});
    }
  };
  auto dit = [&](const std::string& pre, DitBlock* B) {
    for (int i = 0; i < kDitDepth; i++) {
      std::string p = pre + "blocks." + std::to_string(i) + ".";
      B[i].n1 = W(p + "norm1.weight", {kDit});
      B[i].wqkv = cat({p + "attn.to_q.weight", p + "attn.to_k.weight", p + "attn.to_v.weight"});
      B[i].bqkv = cat({p + "attn.to_q.bias", p + "attn.to_k.bias", p + "attn.to_v.bias"});
      B[i].wo = W(p + "attn.to_out.0.weight", {kDit, kDit});
      B[i].bo = W(p + "attn.to_out.0.bias", {kDit});
      B[i].n2 = W(p + "norm2.weight", {kDit});
      B[i].w1 = W(p + "mlp.ff.0.0.weight", {kDitFf, kDit});
      B[i].b1 = W(p + "mlp.ff.0.0.bias", {kDitFf});
      B[i].w2 = W(p + "mlp.ff.2.weight", {kDit, kDitFf});
      B[i].b2 = W(p + "mlp.ff.2.bias", {kDit});
    }
  };

  // 主干：嵌入表按 bf16 放（查表时转 fp32，数值不变）。
  {
    const TensorInfo& e = st.at("model.model.embed_tokens.weight");
    if (e.dtype != "BF16" || e.shape.size() != 2 || e.shape[1] != kHidden) throw Error("嵌入表的类型或形状不对");
    vocab_ = (int)e.shape[0];
    void* p;
    CUDA_OK(cudaMalloc(&p, e.bytes));
    allocs_.push_back(p);
    CUDA_OK(cudaMemcpy(p, e.data, e.bytes, cudaMemcpyHostToDevice));
    emb_ = (uint16_t*)p;
    weight_bytes_ += e.bytes;
  }
  qwen("model.model.layers.", llm_);
  llm_norm_ = W("model.model.norm.weight", {kHidden});

  // 流匹配头
  const std::string F = "flowloss.cfm.model.";
  f_xw_ = W(F + "x_embedder.weight", {kDit, kLatent});
  f_xb_ = W(F + "x_embedder.bias", {kDit});
  f_cw_ = W(F + "c_embedder.cond_embedder.weight", {kDit, kHidden});
  f_cb_ = W(F + "c_embedder.cond_embedder.bias", {kDit});
  dit(F, fblk_);
  f_nf_ = W(F + "final_layer.norm_final.weight", {kDit});
  f_fw_ = W(F + "final_layer.linear.weight", {kLatent, kDit});
  f_fb_ = W(F + "final_layer.linear.bias", {kLatent});
  std::vector<float> rinv = st.f32(F + "rotary_embed.inv_freq", {32});

  // 聚合器
  const std::string A = "linear_proj_audio.";
  a_word_ = W(A + "word_embedder.weight", {1, kDit});
  a_xw_ = W(A + "x_embedder.weight", {kDit, kLatent});
  a_xb_ = W(A + "x_embedder.bias", {kDit});
  dit(A, ablk_);
  a_nf_ = W(A + "final_layer.norm_final.weight", {kDit});
  a_fw_ = W(A + "final_layer.linear.weight", {kHidden, kDit});
  a_fb_ = W(A + "final_layer.linear.bias", {kHidden});

  stop_w_ = W("stop_head.weight", {2, kHidden});
  stop_b_ = W("stop_head.bias", {2});

  // VAE 解码器
  const std::string V = "audio.decoder.";
  v_fc1w_ = W(V + "fc1.weight", {kHidden, kLatent});
  v_fc1b_ = W(V + "fc1.bias", {kHidden});
  qwen(V + "decoder.layers.", vae_);
  v_norm_ = W(V + "decoder.norm.weight", {kHidden});
  v_headw_ = W(V + "head.out.weight", {3530, kHidden});
  v_headb_ = W(V + "head.out.bias", {3530});
  v_window_ = W(V + "head.istft.window", {kNfft});

  // RoPE：主干与 VAE（base 1e6，前后两半式）；DiT 与聚合器（交错式，3 个位置）。
  {
    std::vector<float> inv(32);
    for (int j = 0; j < 32; j++) inv[j] = 1.0f / powf(1000000.0f, (float)(2 * j) / 64.0f);
    inv_freq_ = up(inv);
    std::vector<float> c(3 * 64), s(3 * 64);
    for (int p = 0; p < 3; p++)
      for (int d = 0; d < 64; d++) {
        float a = (float)p * rinv[d / 2];
        c[p * 64 + d] = cosf(a);
        s[p * 64 + d] = sinf(a);
      }
    rope3_cos_ = up(c);
    rope3_sin_ = up(s);
  }

  // ODE 的时间步表（规格 4.4）。
  {
    const int raw[kOdeSteps + 1] = {0, 2, 4, 6, 8, 12, 16, 20, 24, 28, 32};
    const float pi_half = (float)(M_PI / 2);
    for (int k = 0; k <= kOdeSteps; k++) {
      float t = (1.0f / 32.0f) * (float)raw[k];
      float sway = cosf(pi_half * t) - 1.0f + t;
      ode_t_[k] = t + (-1.0f) * sway;
    }
    for (int k = 0; k < kOdeSteps; k++) ode_dt_[k] = ode_t_[k + 1] - ode_t_[k];
  }

  // 槽位与工作区
  int B = max_b_;
  size_t kv = (size_t)kLayers * B * kKvHeads * kMaxLen * kHeadDim;
  K_ = dalloc(kv);
  V_ = dalloc(kv);
  z_ = dalloc((size_t)B * kHidden);
  hist_ = dalloc((size_t)B * kLatent);
  y_ = dalloc((size_t)B * kLatent);
  emb_in_ = dalloc((size_t)B * kHidden);
  out_ = dalloc((size_t)B * kMaxLen * kLatent);
  noise_ovr_ = dalloc((size_t)B * kMaxLen * kLatent);
  auto ialloc = [&](size_t n) { return (int*)dalloc(n); };
  pos_ = ialloc(B); step_ = ialloc(B); nout_ = ialloc(B); budget_ = ialloc(B); active_ = ialloc(B);
  done_ = ialloc(B); stopped_ = ialloc(B); adv_ = ialloc(B); use_ovr_ = ialloc(B);
  seed_ = (unsigned long long*)dalloc((size_t)B * 2);
  CUDA_OK(cudaMallocHost(&host_status_, sizeof(int) * 5 * B));
  CUDA_OK(cudaEventCreateWithFlags(&status_ev_, cudaEventDisableTiming));

  max_rows_ = 6 * B;  // DiT：2B 个序列 × 3 个词元
  w_x_ = dalloc((size_t)max_rows_ * kDit);
  w_n_ = dalloc((size_t)max_rows_ * kDit);
  w_qkv_ = dalloc((size_t)max_rows_ * 3 * kDit);
  w_att_ = dalloc((size_t)max_rows_ * kDit);
  w_gu_ = dalloc(std::max((size_t)max_rows_ * kDitFf, (size_t)B * 2 * kInter));
  w_h_ = dalloc((size_t)B * kInter);
  d_cemb_ = dalloc((size_t)B * kDit);
  d_hemb_ = dalloc((size_t)B * kDit);
  d_xemb_ = dalloc((size_t)B * kDit);
  d_seq_ = dalloc((size_t)2 * B * 3 * kDit);
  d_out_ = dalloc((size_t)2 * B * kLatent);
  d_stop_ = dalloc((size_t)B * 2);
  a_seq_ = dalloc((size_t)B * 2 * kDit);

  p_rows_ = 4 * kVaeMaxFrames;  // VAE 的序列 4N；也够预填充的 512
  p_x_ = dalloc((size_t)p_rows_ * kHidden);
  p_n_ = dalloc((size_t)p_rows_ * kHidden);
  p_qkv_ = dalloc((size_t)p_rows_ * kQkv);
  p_att_ = dalloc((size_t)p_rows_ * kHidden);
  p_gu_ = dalloc((size_t)p_rows_ * 2 * kInter);
  p_mid_ = dalloc((size_t)p_rows_ * kInter);
  p_head_ = dalloc((size_t)p_rows_ * 3530);
  {
    void* p;
    CUDA_OK(cudaMalloc(&p, sizeof(cufftComplex) * (size_t)p_rows_ * kBins));
    allocs_.push_back(p);
    p_spec_ = (cufftComplex*)p;
  }
  p_frames_ = dalloc((size_t)p_rows_ * kNfft);
  p_wave_ = dalloc((size_t)kVaeMaxFrames * kFrame);
  {
    std::vector<int> ar(p_rows_);
    for (int k = 0; k < p_rows_; k++) ar[k] = k;
    arange_ = ialloc(p_rows_);
    CUDA_OK(cudaMemcpy(arange_, ar.data(), sizeof(int) * p_rows_, cudaMemcpyHostToDevice));
  }

  // 时间步嵌入：t 只有 10 个固定值，加载时算好（规格 4.2）。
  {
    std::vector<float> e(kOdeSteps * 256);
    float k = logf(10000.0f) / 127.0f;
    for (int s = 0; s < kOdeSteps; s++) {
      float ts = 1000.0f * ode_t_[s];
      for (int j = 0; j < 128; j++) {
        float a = ts * expf((float)j * -k);
        e[s * 256 + j] = sinf(a);
        e[s * 256 + 128 + j] = cosf(a);
      }
    }
    float* de = up(e);
    float* w1 = W(F + "t_embedder.time_mlp.0.weight", {kDit, 256});
    float* b1 = W(F + "t_embedder.time_mlp.0.bias", {kDit});
    float* w2 = W(F + "t_embedder.time_mlp.2.weight", {kDit, kDit});
    float* b2 = W(F + "t_embedder.time_mlp.2.bias", {kDit});
    t_emb_ = dalloc((size_t)kOdeSteps * kDit);
    linear(de, kOdeSteps, 256, w1, kDit, b1, w_x_);
    silu_inplace(w_x_, (size_t)kOdeSteps * kDit, st_);
    linear(w_x_, kOdeSteps, kDit, w2, kDit, b2, t_emb_);
    CUDA_OK(cudaStreamSynchronize(st_));
  }
  // fp16 模式：DiT 与聚合器各块的四个矩阵做 fp16 副本（要张量核心：sm_70 以上）。
  if (dit_half && prop.major >= 7) {
    dit_half_ = true;
    auto mk = [&](const float* w, size_t n) {
      void* p;
      CUDA_OK(cudaMalloc(&p, n * 2));
      allocs_.push_back(p);
      to_half(w, 1, (int)n, (int)n, p, st_);
      half_[w] = p;
    };
    for (DitBlock* blk : {fblk_, ablk_})
      for (int i = 0; i < kDitDepth; i++) {
        mk(blk[i].wqkv, (size_t)3 * kDit * kDit);
        mk(blk[i].wo, (size_t)kDit * kDit);
        mk(blk[i].w1, (size_t)kDitFf * kDit);
        mk(blk[i].w2, (size_t)kDit * kDitFf);
      }
    x_half_n_ = (size_t)max_rows_ * kDitFf;
    CUDA_OK(cudaMalloc(&x_half_, x_half_n_ * 2));
    allocs_.push_back(x_half_);
    CUDA_OK(cudaStreamSynchronize(st_));
  } else if (dit_half) {
    log("这块卡（sm_%d%d）没有张量核心，流匹配头仍用 fp32", prop.major, prop.minor);
  }
  CUDA_OK(cudaGetLastError());
  load_seconds_ = now_seconds() - t0;
}

void Model::qwen2_seq(const Qwen2Layer* L, float* h, int len, int window, int slot) {
  for (int i = 0; i < kLayers; i++) {
    rmsnorm(h, kHidden, L[i].ln1, p_n_, kHidden, len, kHidden, 1e-6f, st_);
    linear(p_n_, len, kHidden, L[i].wqkv, kQkv, L[i].bqkv, p_qkv_);
    rope_neox(p_qkv_, len, arange_, inv_freq_, st_);
    if (slot >= 0) {
      size_t off = (((size_t)i * max_b_ + slot) * kKvHeads) * kMaxLen * kHeadDim;
      kv_store_prefill(p_qkv_, len, K_ + off, V_ + off, st_);
    }
    attn_causal(p_qkv_, p_att_, len, window, st_);
    linear(p_att_, len, kHidden, L[i].wo, kHidden, nullptr, h, 1.f);
    rmsnorm(h, kHidden, L[i].ln2, p_n_, kHidden, len, kHidden, 1e-6f, st_);
    linear(p_n_, len, kHidden, L[i].wgu, 2 * kInter, nullptr, p_gu_);
    silu_mul(p_gu_, p_mid_, len, kInter, st_);
    linear(p_mid_, len, kInter, L[i].wd, kHidden, nullptr, h, 1.f);
  }
}

void Model::prefill(int slot, const std::vector<int>& ids, uint64_t key) {
  int L = (int)ids.size();
  if (slot < 0 || slot >= max_b_) throw Error("槽位越界");
  if (L < 1 || L >= kMaxLen - 8) throw Error(fmt("提示太长（%d 个词元，缓存只有 %d）", L, kMaxLen));
  for (int id : ids)
    if (id < 0 || id >= vocab_) throw Error("词元编号越界");
  static_assert(sizeof(int) == sizeof(float));
  int* tmp = (int*)p_att_;  // 借用：先把词元拷进一块临时区（嵌入查表之后才会被覆盖）
  CUDA_OK(cudaMemcpyAsync(tmp, ids.data(), sizeof(int) * L, cudaMemcpyHostToDevice, st_));
  embed_bf16(emb_, tmp, L, kHidden, p_x_, st_);
  qwen2_seq(llm_, p_x_, L, 0, slot);
  rmsnorm(p_x_ + (size_t)(L - 1) * kHidden, kHidden, llm_norm_, z_ + (size_t)slot * kHidden, kHidden, 1, kHidden, 1e-6f, st_);
  CUDA_OK(cudaMemsetAsync(hist_ + (size_t)slot * kLatent, 0, sizeof(float) * kLatent, st_));
  int budget = std::min(1000, kMaxLen - L);
  int vals[8] = {L, 0, 0, budget, 1, 0, 0, 0};  // pos step nout budget active done stopped use_ovr
  int* dst[8] = {pos_, step_, nout_, budget_, active_, done_, stopped_, use_ovr_};
  for (int k = 0; k < 8; k++) CUDA_OK(cudaMemcpyAsync(dst[k] + slot, &vals[k], sizeof(int), cudaMemcpyHostToDevice, st_));
  unsigned long long sk = key;
  CUDA_OK(cudaMemcpyAsync(seed_ + slot, &sk, sizeof sk, cudaMemcpyHostToDevice, st_));
  CUDA_OK(cudaStreamSynchronize(st_));  // vals、sk 在栈上
}

void Model::set_noise_override(int slot, const std::vector<float>& noise) {
  size_t n = std::min(noise.size(), (size_t)kMaxLen * kLatent);
  CUDA_OK(cudaMemcpyAsync(noise_ovr_ + (size_t)slot * kMaxLen * kLatent, noise.data(), n * sizeof(float),
                          cudaMemcpyHostToDevice, st_));
  int one = 1;
  CUDA_OK(cudaMemcpyAsync(use_ovr_ + slot, &one, sizeof one, cudaMemcpyHostToDevice, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
}

void Model::llm_decode(int n) {
  float* h = emb_in_;
  for (int i = 0; i < kLayers; i++) {
    const Qwen2Layer& L = llm_[i];
    size_t off = (size_t)i * max_b_ * kKvHeads * kMaxLen * kHeadDim;
    rmsnorm(h, kHidden, L.ln1, w_n_, kHidden, n, kHidden, 1e-6f, st_);
    linear(w_n_, n, kHidden, L.wqkv, kQkv, L.bqkv, w_qkv_);
    rope_neox(w_qkv_, n, pos_, inv_freq_, st_);
    attn_decode(w_qkv_, K_ + off, V_ + off, pos_, w_att_, n, st_);
    linear(w_att_, n, kHidden, L.wo, kHidden, nullptr, h, 1.f);
    rmsnorm(h, kHidden, L.ln2, w_n_, kHidden, n, kHidden, 1e-6f, st_);
    linear(w_n_, n, kHidden, L.wgu, 2 * kInter, nullptr, w_gu_);
    silu_mul(w_gu_, w_h_, n, kInter, st_);
    linear(w_h_, n, kInter, L.wd, kHidden, nullptr, h, 1.f);
  }
  rmsnorm(h, kHidden, llm_norm_, z_, kHidden, n, kHidden, 1e-6f, st_);
}

void Model::dit(const DitBlock* B, float* x, int nseq, int seq) {
  int rows = nseq * seq;
  for (int i = 0; i < kDitDepth; i++) {
    rmsnorm(x, kDit, B[i].n1, w_n_, kDit, rows, kDit, 1e-6f, st_);
    linear(w_n_, rows, kDit, B[i].wqkv, 3 * kDit, B[i].bqkv, w_qkv_);
    rope_interleaved(w_qkv_, rows, seq, rope3_cos_, rope3_sin_, st_);
    attn_small(w_qkv_, w_att_, nseq, seq, st_);
    linear(w_att_, rows, kDit, B[i].wo, kDit, nullptr, x, 1.f);
    add_bias(x, B[i].bo, rows, kDit, kDit, st_);
    rmsnorm(x, kDit, B[i].n2, w_n_, kDit, rows, kDit, 1e-6f, st_);
    linear(w_n_, rows, kDit, B[i].w1, kDitFf, B[i].b1, w_gu_);
    gelu_tanh(w_gu_, (size_t)rows * kDitFf, st_);
    linear(w_gu_, rows, kDitFf, B[i].w2, kDit, nullptr, x, 1.f);
    add_bias(x, B[i].b2, rows, kDit, kDit, st_);
  }
}

void Model::flow(int n) {
  make_noise(y_, seed_, step_, use_ovr_, noise_ovr_, n, st_);
  linear(z_, n, kHidden, f_cw_, kDit, f_cb_, d_cemb_);
  linear(hist_, n, kLatent, f_xw_, kDit, f_xb_, d_hemb_);
  for (int s = 0; s < kOdeSteps; s++) {
    linear(y_, n, kLatent, f_xw_, kDit, f_xb_, d_xemb_);
    build_dit_seq(d_seq_, t_emb_ + (size_t)s * kDit, d_cemb_, f_cb_, d_hemb_, d_xemb_, n, st_);
    dit(fblk_, d_seq_, 2 * n, 3);
    // 只要每个序列最后一个词元的输出。
    rmsnorm(d_seq_ + 2 * kDit, 3 * kDit, f_nf_, w_n_, kDit, 2 * n, kDit, 1e-6f, st_);
    linear(w_n_, 2 * n, kDit, f_fw_, kLatent, f_fb_, d_out_);
    cfg_update(y_, d_out_, ode_dt_[s], kCfg, n, st_);
  }
}

void Model::agg(int n) {
  linear(y_, n, kLatent, a_xw_, kDit, a_xb_, d_xemb_);
  build_agg_seq(a_seq_, a_word_, d_xemb_, n, st_);
  dit(ablk_, a_seq_, n, 2);
  rmsnorm(a_seq_, 2 * kDit, a_nf_, w_n_, kDit, n, kDit, 1e-6f, st_);
  linear(w_n_, n, kDit, a_fw_, kHidden, a_fb_, emb_in_);
}

void Model::step_once(int n) {
  flow(n);
  linear(z_, n, kHidden, stop_w_, 2, stop_b_, d_stop_);
  step_update(y_, d_stop_, hist_, out_, step_, nout_, budget_, active_, done_, stopped_, adv_, n, st_);
  agg(n);
  llm_decode(n);
  advance(pos_, adv_, n, st_);
}

cudaGraphExec_t Model::graph_for(int n) {
  auto it = graphs_.find(n);
  if (it != graphs_.end()) return it->second;
  cudaGraph_t g;
  CUDA_OK(cudaStreamBeginCapture(st_, cudaStreamCaptureModeThreadLocal));
  step_once(n);
  CUDA_OK(cudaStreamEndCapture(st_, &g));
  cudaGraphExec_t ex;
  CUDA_OK(cudaGraphInstantiate(&ex, g, 0));
  cudaGraphDestroy(g);
  graphs_[n] = ex;
  return ex;
}

void Model::run_steps(int n, int steps) {
  if (n < 1 || n > max_b_) throw Error("批大小越界");
  if (!use_graph_) {
    for (int k = 0; k < steps; k++) step_once(n);
  } else {
    cudaGraphExec_t g = graph_for(n);
    for (int k = 0; k < steps; k++) CUDA_OK(cudaGraphLaunch(g, st_));
  }
  CUDA_OK(cudaGetLastError());
}

void Model::read_status(int n, std::vector<SlotStatus>& out) {
  int* h = host_status_;
  CUDA_OK(cudaMemcpyAsync(h, active_, sizeof(int) * n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaMemcpyAsync(h + max_b_, done_, sizeof(int) * n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaMemcpyAsync(h + 2 * max_b_, stopped_, sizeof(int) * n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaMemcpyAsync(h + 3 * max_b_, nout_, sizeof(int) * n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaMemcpyAsync(h + 4 * max_b_, budget_, sizeof(int) * n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaEventRecord(status_ev_, st_));
  CUDA_OK(cudaEventSynchronize(status_ev_));
  out.resize(n);
  for (int b = 0; b < n; b++)
    out[b] = {h[b] != 0, h[max_b_ + b] != 0, h[2 * max_b_ + b] != 0, h[3 * max_b_ + b], h[4 * max_b_ + b]};
}

void Model::release(int slot) {
  CUDA_OK(cudaMemsetAsync(active_ + slot, 0, sizeof(int), st_));
  CUDA_OK(cudaMemsetAsync(done_ + slot, 0, sizeof(int), st_));
  CUDA_OK(cudaMemsetAsync(pos_ + slot, 0, sizeof(int), st_));
  CUDA_OK(cudaMemsetAsync(use_ovr_ + slot, 0, sizeof(int), st_));
}

void Model::ensure_fft(int rows) {
  if (fft_ && fft_rows_ == rows) return;
  if (fft_) cufftDestroy(fft_);
  int n[1] = {kNfft};
  FFT_OK(cufftPlanMany(&fft_, 1, n, nullptr, 1, kBins, nullptr, 1, kNfft, CUFFT_C2R, rows));
  FFT_OK(cufftSetStream(fft_, st_));
  fft_rows_ = rows;
}

static std::vector<float> trim_tail(std::vector<float> w) {
  const size_t frame = 4410, tail = 13230;
  if (w.size() < frame) {
    w.resize(std::min(w.size(), tail));
    return w;
  }
  size_t nf = (w.size() - frame) / frame + 1;
  w.resize(nf * frame);
  long idx = (long)nf - 1;
  while (idx >= 0) {
    double s = 0;
    for (size_t k = 0; k < frame; k++) s += std::fabs(w[idx * frame + k]);
    if (s / frame > 1e-3) break;
    idx--;
  }
  size_t keep = idx < 0 ? tail : (size_t)idx * frame + frame + tail;
  w.resize(std::min(w.size(), keep));
  return w;
}

std::vector<float> Model::debug_vae(const std::vector<float>& lat, int N, bool trim) {
  if (N < 1 || N > kVaeMaxFrames) throw Error("帧数越界");
  float* d = p_qkv_;  // 借用
  CUDA_OK(cudaMemcpyAsync(d, lat.data(), sizeof(float) * N * kLatent, cudaMemcpyHostToDevice, st_));
  int T = 4 * N;
  linear(d, N, kLatent, v_fc1w_, kHidden, v_fc1b_, p_n_);
  upsample4(p_n_, p_x_, N, st_);
  qwen2_seq(vae_, p_x_, T, kVaeWindow, -1);
  rmsnorm(p_x_, kHidden, v_norm_, p_n_, kHidden, T, kHidden, 1e-6f, st_);
  linear(p_n_, T, kHidden, v_headw_, 3530, v_headb_, p_head_);
  make_spec(p_head_, p_spec_, T, st_);
  ensure_fft(T);
  FFT_OK(cufftExecC2R(fft_, p_spec_, p_frames_));
  overlap_add(p_frames_, v_window_, p_wave_, T, st_);
  std::vector<float> w((size_t)N * kFrame);
  CUDA_OK(cudaMemcpyAsync(w.data(), p_wave_, sizeof(float) * w.size(), cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return trim ? trim_tail(std::move(w)) : w;
}

std::vector<float> Model::decode(int slot) {
  std::vector<float> lat = debug_latents(slot);
  int N = (int)(lat.size() / kLatent);
  return debug_vae(lat, N, true);
}

std::vector<float> Model::debug_latents(int slot) {
  int n;
  CUDA_OK(cudaMemcpyAsync(&n, nout_ + slot, sizeof n, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  std::vector<float> v((size_t)n * kLatent);
  CUDA_OK(cudaMemcpyAsync(v.data(), out_ + (size_t)slot * kMaxLen * kLatent, sizeof(float) * v.size(),
                          cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return v;
}

std::vector<float> Model::debug_slot_z(int slot) {
  std::vector<float> v(kHidden);
  CUDA_OK(cudaMemcpyAsync(v.data(), z_ + (size_t)slot * kHidden, sizeof(float) * kHidden, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return v;
}

std::vector<float> Model::debug_prefill_hidden(const std::vector<int>& ids) {
  int L = (int)ids.size();
  int* tmp = (int*)p_att_;
  CUDA_OK(cudaMemcpyAsync(tmp, ids.data(), sizeof(int) * L, cudaMemcpyHostToDevice, st_));
  embed_bf16(emb_, tmp, L, kHidden, p_x_, st_);
  qwen2_seq(llm_, p_x_, L, 0, -1);
  rmsnorm(p_x_, kHidden, llm_norm_, p_n_, kHidden, L, kHidden, 1e-6f, st_);
  std::vector<float> v((size_t)L * kHidden);
  CUDA_OK(cudaMemcpyAsync(v.data(), p_n_, sizeof(float) * v.size(), cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return v;
}

std::vector<float> Model::debug_t_emb() {
  std::vector<float> v((size_t)kOdeSteps * kDit);
  CUDA_OK(cudaMemcpy(v.data(), t_emb_, sizeof(float) * v.size(), cudaMemcpyDeviceToHost));
  return v;
}

std::vector<float> Model::debug_flow(const std::vector<float>& z, const std::vector<float>& hist,
                                     const std::vector<float>& noise) {
  // 用槽位 0 的状态算一步流匹配头（只在没有出片任务时调用）。
  CUDA_OK(cudaMemcpyAsync(z_, z.data(), sizeof(float) * kHidden, cudaMemcpyHostToDevice, st_));
  CUDA_OK(cudaMemcpyAsync(hist_, hist.data(), sizeof(float) * kLatent, cudaMemcpyHostToDevice, st_));
  CUDA_OK(cudaMemcpyAsync(noise_ovr_, noise.data(), sizeof(float) * kLatent, cudaMemcpyHostToDevice, st_));
  int one = 1, zero = 0;
  CUDA_OK(cudaMemcpyAsync(use_ovr_, &one, sizeof one, cudaMemcpyHostToDevice, st_));
  CUDA_OK(cudaMemcpyAsync(step_, &zero, sizeof zero, cudaMemcpyHostToDevice, st_));
  flow(1);
  std::vector<float> v(kLatent);
  CUDA_OK(cudaMemcpyAsync(v.data(), y_, sizeof(float) * kLatent, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return v;
}

std::vector<float> Model::debug_agg(const std::vector<float>& latent) {
  CUDA_OK(cudaMemcpyAsync(y_, latent.data(), sizeof(float) * kLatent, cudaMemcpyHostToDevice, st_));
  agg(1);
  std::vector<float> v(kHidden);
  CUDA_OK(cudaMemcpyAsync(v.data(), emb_in_, sizeof(float) * kHidden, cudaMemcpyDeviceToHost, st_));
  CUDA_OK(cudaStreamSynchronize(st_));
  return v;
}

}  // namespace ming
