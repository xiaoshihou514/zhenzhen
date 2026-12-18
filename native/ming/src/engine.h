// 每秒读出的字数超过这个值（扣掉尾部 0.3 秒，至少 6 个字的段），当作漏读：模型提前停止、跳过了后半句
// （实测「灵心恬」正常是每秒 4.2～5.2 字，漏读的一句是 6.5）。
constexpr double kMaxCharsPerSecond = 5.9;

// 批调度：把各会话的句子（按段）装进槽位，同批逐步生成，结束的段解码后交回（规格第 12 节）。
// 所有显卡操作都在引擎线程里做；别的线程只投递任务。
#pragma once

#include <atomic>
#include <condition_variable>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "model.h"

namespace ming {

// 一段：送去生成的提示词元。漏读（语速异常快）时可能被拆成几个子段，结果按子段拼起来。
struct Piece {
  std::vector<int> ids;
  int chars = 0;  // 读出来的字数（汉字、数字、字母），用来判断漏读
  int parent = -1;
  std::vector<int> children;
  std::vector<float> wave;
};

struct Job {
  std::string voice;
  uint64_t seed = 1234;
  std::vector<Piece> pieces;  // 先是顶层各段，拆出来的子段追加在后面
  // 漏读时把第 k 段在句内标点处拆开：返回各子段（提示词元、字数）；拆不开时返回空。在引擎线程里调用。
  std::function<std::vector<std::pair<std::vector<int>, int>>(int)> resplit;
  int resplits = 0;
  // 结果
  int remaining = 0;
  int steps = 0;
  std::string error;
  double t0 = 0;
  std::atomic<bool> cancelled{false};
  std::function<void(Job&)> done;  // 在引擎线程里调用，要快
  void* owner = nullptr;           // 会话，取消用
};

struct EngineStats {
  long long segments = 0, failed = 0, retried = 0, resplit = 0, replays = 0, row_steps = 0, audio_samples = 0;
  double gpu_seconds = 0;
};

class Engine {
 public:
  Engine(const std::string& weights, int slots, int chunk, bool dit_half = false);
  ~Engine();
  // 在引擎线程里加载模型；返回前加载完（失败时抛 Error）。
  void start();
  void submit(std::shared_ptr<Job> job);
  void cancel(void* owner);
  int busy();  // 排队与在算的段数
  EngineStats stats();
  const Model& model() const { return model_; }
  int slots() const { return slots_; }

 private:
  struct Seg {
    std::shared_ptr<Job> job;
    int index = 0;
    int tries = 0;
  };
  std::string weights_;
  int slots_, chunk_;
  bool dit_half_;
  Model model_;
  std::thread th_;
  std::mutex mu_;
  std::condition_variable cv_;
  std::deque<Seg> queue_;
  std::vector<Seg> running_;  // 按槽位
  std::vector<bool> used_;
  bool stop_ = false;
  std::string load_error_;
  bool loaded_ = false;
  EngineStats st_;

  void loop();
  void finish(Seg& s, std::vector<float>* wave, const std::string& err);
  bool maybe_resplit(Seg& s, const std::vector<float>& wave);
};

}  // namespace ming
