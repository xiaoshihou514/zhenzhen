// 与参考数据逐段对齐（规格第 15 节），并测每步耗时。
//
//   ming_test 权重文件 分词器目录 参考目录…          逐段对齐（每个参考目录一句）
//   ming_test 权重文件 分词器目录 --bench [批大小…]   测稳态每步耗时与实时倍数
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "../src/files.h"
#include "../src/json.h"
#include "../src/model.h"
#include "../src/text.h"
#include "../src/tokenizer.h"

using namespace ming;

static int failures = 0;

static double rel(const float* a, const float* b, size_t n) {
  double md = 0, mx = 0;
  for (size_t k = 0; k < n; k++) {
    md = std::max(md, (double)std::fabs(a[k] - b[k]));
    mx = std::max(mx, (double)std::fabs(b[k]));
  }
  return mx > 0 ? md / mx : md;
}

static void report(const char* what, double r, double tol) {
  bool ok = r <= tol;
  if (!ok) failures++;
  printf("%s %-28s 相对误差 %.3g（容差 %.0e）\n", ok ? "通过" : "失败", what, r, tol);
}

static void check_dir(Model& m, const PromptBuilder& pb, const std::string& dir) {
  Json man = parse_json(read_file(dir + "/manifest.json"));
  std::string text = man.get("text")->s;
  printf("== %s：%s\n", dir.c_str(), text.c_str());
  Npy ids_ref = load_npy(dir + "/input_ids.npy");
  std::vector<int> ids = pb.build(clean_text(text), man.get("voice")->s);
  bool same = ids.size() == ids_ref.i.size();
  for (size_t k = 0; same && k < ids.size(); k++) same = ids[k] == ids_ref.i[k];
  if (!same) failures++;
  printf("%s 提示词元（%zu 个）\n", same ? "通过" : "失败", ids.size());
  std::vector<int> ref_ids(ids_ref.i.begin(), ids_ref.i.end());
  int L = (int)ref_ids.size();

  Npy ph = load_npy(dir + "/prefill_hidden.npy");
  auto h = m.debug_prefill_hidden(ref_ids);
  report("预填充（最后一层、全部位置）", rel(h.data(), ph.f.data() + (size_t)24 * L * 896, h.size()), 1e-4);

  Npy temb = load_npy(dir + "/ode_t_emb.npy");
  auto te = m.debug_t_emb();
  double rt = 0;
  for (int s = 0; s < 10; s++) rt = std::max(rt, rel(te.data() + s * 1024, temb.f.data() + (size_t)s * 2 * 1024, 1024));
  report("时间步嵌入", rt, 1e-5);

  Npy sz = load_npy(dir + "/step_z.npy"), sh = load_npy(dir + "/step_latent_history.npy"),
      sn = load_npy(dir + "/step_noise.npy"), lat = load_npy(dir + "/latents.npy"),
      ag = load_npy(dir + "/step_agg_out.npy");
  int steps = (int)lat.shape[0];
  double rf = 0, ra = 0;
  for (int k = 0; k < steps; k++) {
    std::vector<float> z(sz.f.begin() + k * 896, sz.f.begin() + (k + 1) * 896);
    std::vector<float> hi(sh.f.begin() + k * 64, sh.f.begin() + (k + 1) * 64);
    std::vector<float> no(sn.f.begin() + k * 64, sn.f.begin() + (k + 1) * 64);
    auto y = m.debug_flow(z, hi, no);
    rf = std::max(rf, rel(y.data(), lat.f.data() + k * 64, 64));
    std::vector<float> l(lat.f.begin() + k * 64, lat.f.begin() + (k + 1) * 64);
    auto a = m.debug_agg(l);
    ra = std::max(ra, rel(a.data(), ag.f.data() + k * 896, 896));
  }
  report("流匹配头（逐步注入）", rf, 1e-3);
  report("聚合器（逐步注入）", ra, 1e-4);

  Npy wave = load_npy(dir + "/wave.npy"), wt = load_npy(dir + "/wave_trimmed.npy");
  auto w = m.debug_vae(lat.f, steps, false);
  report("VAE 解码（未裁）", rel(w.data(), wave.f.data(), std::min(w.size(), wave.f.size())), 1e-3);
  auto w2 = m.debug_vae(lat.f, steps, true);
  bool len_ok = w2.size() == wt.f.size();
  if (!len_ok) failures++;
  printf("%s 裁尾部静音后的长度 %zu（参考 %zu）\n", len_ok ? "通过" : "失败", w2.size(), wt.f.size());

  // 端到端：注入官方的噪声，整句跑一遍（CUDA graph）。
  m.prefill(0, ref_ids, seed_key(1234, 0));
  auto z0 = m.debug_slot_z(0);
  report("预填充后的 z", rel(z0.data(), sz.f.data(), 896), 1e-4);
  m.set_noise_override(0, sn.f);
  std::vector<SlotStatus> st;
  for (int guard = 0; guard < 200; guard++) {
    m.run_steps(1, 4);
    m.read_status(1, st);
    if (st[0].done) break;
  }
  auto got = m.debug_latents(0);
  int n = (int)(got.size() / 64);
  // 舍入差在几十步后放大成不同的录音（规格 13 节），步数只要求相近。
  bool steps_ok = std::abs(n - steps) <= std::max(1, steps * 3 / 100) && st[0].stopped;
  if (!steps_ok) failures++;
  printf("%s 端到端步数 %d（参考 %d），%s\n", steps_ok ? "通过" : "失败", n, steps, st[0].stopped ? "停止" : "没有停止");
  int cmp = std::min(n, steps);
  // 舍入差会随步数放大（规格 13 节）：逐步打出误差，看从哪一步开始分叉。
  printf("     逐步误差：");
  for (int k = 0; k < cmp; k++)
    if (k < 4 || k % 10 == 0 || k == cmp - 1) printf("%d:%.2g ", k, rel(got.data() + k * 64, lat.f.data() + k * 64, 64));
  printf("\n");
  report("端到端潜变量（前 20 步）", rel(got.data(), lat.f.data(), (size_t)std::min(cmp, 20) * 64), 0.05);
  m.release(0);
}

static void bench(Model& m, const PromptBuilder& pb, std::vector<int> sizes) {
  auto ids = pb.build(clean_text("日本政府今天公布医疗费分担方案，七十至七十四岁老人的自付比例将从两成提高到三成。"), "灵心恬_中性");
  for (int B : sizes) {
    if (B > m.max_slots()) continue;
    for (int b = 0; b < B; b++) m.prefill(b, ids, seed_key(7, b));
    m.run_steps(B, 3);  // 录图与预热
    std::vector<SlotStatus> st;
    m.read_status(B, st);
    int steps = 40;
    double t0 = now_seconds();
    m.run_steps(B, steps);
    m.read_status(B, st);
    double dt = (now_seconds() - t0) / steps;
    printf("批大小 %3d：每步 %.1f 毫秒，%.1f 倍实时\n", B, dt * 1000, B * 0.08 / dt);
    double v0 = now_seconds();
    auto w = m.decode(0);
    printf("           VAE 解码 %d 帧：%.1f 毫秒\n", st[0].nout, (now_seconds() - v0) * 1000);
    for (int b = 0; b < B; b++) m.release(b);
  }
}

int main(int argc, char** argv) {
  if (argc < 4) {
    fprintf(stderr, "用法：ming_test 权重文件 分词器目录 参考目录… | --bench [批大小…]\n");
    return 2;
  }
  try {
    Tokenizer tok(argv[2]);
    PromptBuilder pb(tok);
    bool half = getenv("MING_DIT_HALF") && *getenv("MING_DIT_HALF") == '1';
    bool is_bench = std::string(argv[3]) == "--bench";
    std::vector<int> sizes;
    for (int k = 4; is_bench && k < argc; k++) sizes.push_back(atoi(argv[k]));
    if (is_bench && sizes.empty()) sizes = {1, 4, 8, 16, 32};
    int slots = is_bench ? *std::max_element(sizes.begin(), sizes.end()) : 2;
    Model m;
    m.load(argv[1], slots, 0, true, half);
    printf("加载 %.1f 秒，%s，权重 %.2f GB%s\n", m.load_seconds(), m.device_name().c_str(), m.weight_bytes() / 1e9,
           m.dit_half() ? "，流匹配头 fp16" : "");
    if (is_bench) {
      bench(m, pb, sizes);
      return 0;
    }
    for (int k = 3; k < argc; k++) check_dir(m, pb, argv[k]);
  } catch (const std::exception& e) {
    fprintf(stderr, "出错：%s\n", e.what());
    return 1;
  }
  printf(failures ? "共 %d 项失败\n" : "全部通过\n", failures);
  return failures ? 1 : 0;
}
