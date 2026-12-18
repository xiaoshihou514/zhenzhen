// Ming-3.0-tts-0.5B 的显卡推理（规格第 3～8、12、13 节）。全部 fp32，矩阵乘用 cuBLAS。
//
// 用法：
//   Model m; m.load(权重文件, 最多几个槽位);
//   m.prefill(槽位, 词元, 种子键);      // 把一句的提示算进槽位（主干预填充、KV 缓存、z、历史清零）
//   m.run_steps(批大小, 步数);          // 对前“批大小”个槽位各走若干步（CUDA graph 重放）
//   m.read_status(...)                  // 读回各槽位的状态（结束没有、生成了几帧、是否停止）
//   m.decode(槽位) → 波形               // 收下一个结束的槽位：VAE 解码、ISTFT、裁尾部静音
//   m.release(槽位)
//
// 槽位之间互不影响：每行有自己的位置、步数、上限与随机数（按种子键与步号生成，与槽位号无关）。
#pragma once

#include <cstdint>
#include <map>
#include <unordered_map>
#include <string>
#include <vector>

#include <cublas_v2.h>
#include <cuda_runtime.h>
#include <cufft.h>

#include "common.h"

#define CUDA_OK(x)                                                                                    \
  do {                                                                                                \
    cudaError_t e_ = (x);                                                                             \
    if (e_ != cudaSuccess)                                                                            \
      throw ::ming::Error(::ming::fmt("CUDA 出错（%s:%d）：%s", __FILE__, __LINE__, cudaGetErrorString(e_))); \
  } while (0)

namespace ming {

constexpr int kHidden = 896;       // 主干与 VAE 解码器的宽度
constexpr int kHeads = 14, kKvHeads = 2, kHeadDim = 64;
constexpr int kQkv = kHidden + 2 * kKvHeads * kHeadDim;  // 1152
constexpr int kInter = 4864;
constexpr int kLayers = 24;
constexpr int kMaxLen = 512;       // 主干的 KV 缓存长度（官方 MAX_CACHE_LEN）
constexpr int kLatent = 64;
constexpr int kDit = 1024, kDitHeads = 16, kDitFf = 4096, kDitDepth = 8;
constexpr int kOdeSteps = 10;
constexpr float kCfg = 2.0f;
constexpr int kFrame = 3528;       // 一帧潜变量 = 3528 个采样（80 毫秒）
constexpr int kHop = 882, kNfft = 3528, kBins = 1765;
constexpr int kSampleRate = 44100;
constexpr int kVaeWindow = 64;     // VAE 解码器的滑动窗口

struct Qwen2Layer {
  float *ln1, *wqkv, *bqkv, *wo, *ln2, *wgu, *wd;
};

struct DitBlock {
  float *n1, *wqkv, *bqkv, *wo, *bo, *n2, *w1, *b1, *w2, *b2;
};

struct SlotStatus {
  bool active, done, stopped;
  int nout, budget;
};

class Model {
 public:
  Model() = default;
  ~Model();
  Model(const Model&) = delete;
  Model& operator=(const Model&) = delete;

  // 加载权重（model.safetensors），分配 max_slots 个槽位。graph=false 时逐个启动内核（调试、对齐用）。
  // dit_half：流匹配头与聚合器的矩阵乘用 fp16 输入、fp32 累加（张量核心，要 sm_70 以上）；残差、归一化与
  // 主干、VAE 仍是 fp32。
  void load(const std::string& weights, int max_slots, int device = 0, bool graph = true, bool dit_half = false);
  bool dit_half() const { return dit_half_; }
  int max_slots() const { return max_b_; }
  std::string device_name() const { return dev_name_; }
  double load_seconds() const { return load_seconds_; }
  size_t weight_bytes() const { return weight_bytes_; }

  // 一句提示进槽位。seed_key 决定这一句的全部随机数。超过缓存长度时抛 Error。
  void prefill(int slot, const std::vector<int>& ids, uint64_t seed_key);
  // 前 n 个槽位各走 steps 步。
  void run_steps(int n, int steps);
  // 读回前 n 个槽位的状态（会同步）。
  void read_status(int n, std::vector<SlotStatus>& out);
  // 一个结束的槽位：VAE 解码、ISTFT、裁尾部静音，返回 44.1 kHz 的波形。
  std::vector<float> decode(int slot);
  void release(int slot);

  // —— 测试用：逐段注入参考数据（规格第 15 节）——
  void set_noise_override(int slot, const std::vector<float>& noise);  // [步数][64]，按步取用
  std::vector<float> debug_prefill_hidden(const std::vector<int>& ids);  // 预填充后最后一层（已 norm）的全部位置
  std::vector<float> debug_slot_z(int slot);
  std::vector<float> debug_latents(int slot);  // 槽位已生成的潜变量 [nout][64]
  std::vector<float> debug_vae(const std::vector<float>& latents, int frames, bool trim);  // 潜变量 → 波形
  std::vector<float> debug_flow(const std::vector<float>& z, const std::vector<float>& hist,
                                const std::vector<float>& noise);  // 一步流匹配头（B=1）
  std::vector<float> debug_agg(const std::vector<float>& latent);    // 聚合器（B=1）
  std::vector<float> debug_t_emb();                                  // [10][1024]

 private:
  // 权重
  uint16_t* emb_ = nullptr;  // 主干嵌入表，bf16 [151936][896]
  int vocab_ = 0;
  Qwen2Layer llm_[kLayers];
  float* llm_norm_ = nullptr;
  float *t_emb_ = nullptr;   // 预先算好的 10 个时间步嵌入 [10][1024]
  float *f_xw_, *f_xb_, *f_cw_, *f_cb_, *f_nf_, *f_fw_, *f_fb_;
  DitBlock fblk_[kDitDepth];
  float *a_word_, *a_xw_, *a_xb_, *a_nf_, *a_fw_, *a_fb_;
  DitBlock ablk_[kDitDepth];
  float *rope3_cos_, *rope3_sin_;  // DiT 与聚合器的交错式 RoPE 表 [3][64]
  float *stop_w_, *stop_b_;
  float *v_fc1w_, *v_fc1b_;
  Qwen2Layer vae_[kLayers];
  float *v_norm_, *v_headw_, *v_headb_, *v_window_;
  float* inv_freq_ = nullptr;  // 主干与 VAE 的 RoPE 频率 [32]
  float ode_t_[kOdeSteps + 1], ode_dt_[kOdeSteps];

  // 槽位状态（设备）
  int max_b_ = 0;
  float *K_ = nullptr, *V_ = nullptr;  // [层][槽][2][512][64]
  float *z_, *hist_, *y_, *emb_in_, *out_;  // out_: [槽][512][64]
  int *pos_, *step_, *nout_, *budget_, *active_, *done_, *stopped_, *adv_;
  unsigned long long* seed_;
  float* noise_ovr_ = nullptr;  // [槽][512][64]，测试注入
  int* use_ovr_ = nullptr;
  int* host_status_ = nullptr;  // 锁页内存 [5][槽]
  cudaEvent_t status_ev_;

  // 工作区
  float *w_x_, *w_n_, *w_qkv_, *w_att_, *w_gu_, *w_h_;       // 通用（主干解码、DiT）
  float *d_cemb_, *d_hemb_, *d_xemb_, *d_seq_, *d_out_, *d_stop_;  // 流匹配头
  float *a_seq_;
  int* arange_ = nullptr;
  int max_rows_ = 0;  // 通用工作区的行数
  // VAE 与预填充的大工作区
  float *p_x_, *p_n_, *p_qkv_, *p_att_, *p_gu_, *p_mid_, *p_head_;
  int p_rows_ = 0;
  cufftComplex* p_spec_ = nullptr;
  float *p_frames_, *p_wave_;
  cufftHandle fft_ = 0;
  int fft_rows_ = 0;
  float* ws_ = nullptr;  // cuBLAS 工作区
  bool dit_half_ = false;
  std::unordered_map<const float*, void*> half_;  // fp32 权重 → fp16 副本
  void* x_half_ = nullptr;                         // 输入转 fp16 的工作区
  size_t x_half_n_ = 0;

  cudaStream_t st_ = nullptr;
  cublasHandle_t blas_ = nullptr;
  bool use_graph_ = true;
  std::map<int, cudaGraphExec_t> graphs_;
  std::string dev_name_;
  double load_seconds_ = 0;
  size_t weight_bytes_ = 0;
  std::vector<void*> allocs_;

  float* dalloc(size_t n);
  void linear(const float* x, int m, int k, const float* w, int n, const float* b, float* y, float beta = 0.f,
              int ldx = -1, int ldy = -1);
  void qwen2_seq(const Qwen2Layer* layers, float* h, int len, int window, int slot);  // 预填充或 VAE
  void llm_decode(int n);
  void dit(const DitBlock* blk, float* x, int nseq, int seq);  // nseq 个长度为 seq 的序列
  void flow(int n);
  void agg(int n);
  void step_once(int n);
  cudaGraphExec_t graph_for(int n);
  void ensure_fft(int rows);
};

uint64_t seed_key(uint64_t seed, uint64_t index);

}  // namespace ming
