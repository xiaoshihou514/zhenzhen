#include "engine.h"

#include <algorithm>
#include <cmath>

#include "common.h"

namespace ming {

Engine::Engine(const std::string& weights, int slots, int chunk, bool dit_half)
    : weights_(weights), slots_(slots), chunk_(chunk), dit_half_(dit_half) {
  running_.resize(slots);
  used_.assign(slots, false);
}

Engine::~Engine() {
  {
    std::lock_guard<std::mutex> g(mu_);
    stop_ = true;
  }
  cv_.notify_all();
  if (th_.joinable()) th_.join();
}

void Engine::start() {
  th_ = std::thread([this] { loop(); });
  std::unique_lock<std::mutex> g(mu_);
  cv_.wait(g, [&] { return loaded_; });
  if (!load_error_.empty()) throw Error(load_error_);
}

void Engine::submit(std::shared_ptr<Job> job) {
  {
    std::lock_guard<std::mutex> g(mu_);
    job->remaining = (int)job->pieces.size();
    job->t0 = now_seconds();
    for (int k = 0; k < (int)job->pieces.size(); k++) queue_.push_back({job, k, 0});
  }
  cv_.notify_all();
}

void Engine::cancel(void* owner) {
  std::lock_guard<std::mutex> g(mu_);
  for (auto& s : queue_)
    if (s.job->owner == owner) s.job->cancelled = true;
  for (auto& s : running_)
    if (s.job && s.job->owner == owner) s.job->cancelled = true;
  queue_.erase(std::remove_if(queue_.begin(), queue_.end(), [&](const Seg& s) { return s.job->cancelled.load(); }),
               queue_.end());
}

int Engine::busy() {
  std::lock_guard<std::mutex> g(mu_);
  int n = (int)queue_.size();
  for (bool u : used_) n += u;
  return n;
}

EngineStats Engine::stats() {
  std::lock_guard<std::mutex> g(mu_);
  return st_;
}

// 漏读：语速异常快的顶层段，在句内标点处拆开重配（子段不再拆）。返回真时这一段已换成子段。
bool Engine::maybe_resplit(Seg& s, const std::vector<float>& wave) {
  Job& j = *s.job;
  Piece& p = j.pieces[s.index];
  double secs = wave.size() / (double)kSampleRate - 0.3;
  if (p.parent >= 0 || !j.resplit || p.chars < 6 || secs <= 0 || p.chars / secs <= kMaxCharsPerSecond) return false;
  auto subs = j.resplit(s.index);
  if (subs.size() < 2) return false;
  log("第 %d 段每秒 %.1f 字，像是漏读，拆成 %zu 段重配", s.index, p.chars / secs, subs.size());
  std::lock_guard<std::mutex> g(mu_);
  for (auto& [ids, chars] : subs) {
    Piece c;
    c.ids = std::move(ids);
    c.chars = chars;
    c.parent = s.index;
    j.pieces[s.index].children.push_back((int)j.pieces.size());
    j.pieces.push_back(std::move(c));
    queue_.push_front({s.job, (int)j.pieces.size() - 1, 0});
  }
  j.remaining += (int)subs.size() - 1;  // 这一段算完，换成子段
  j.resplits++;
  st_.resplit++;
  return true;
}

// 一段结束（或失败）。在引擎线程里、不持锁时调用。
void Engine::finish(Seg& s, std::vector<float>* wave, const std::string& err) {
  Job& j = *s.job;
  if (!err.empty() && j.error.empty()) j.error = err;
  if (wave) j.pieces[s.index].wave = std::move(*wave);
  if (--j.remaining == 0 && !j.cancelled && j.done) j.done(j);
}

void Engine::loop() {
  try {
    model_.load(weights_, slots_, 0, true, dit_half_);
  } catch (const std::exception& e) {
    std::lock_guard<std::mutex> g(mu_);
    load_error_ = e.what();
    loaded_ = true;
    cv_.notify_all();
    return;
  }
  {
    std::lock_guard<std::mutex> g(mu_);
    loaded_ = true;
  }
  cv_.notify_all();

  std::vector<SlotStatus> status;
  while (true) {
    // 1. 把排队的段装进空槽位（低号优先，批尽量小）。
    std::vector<std::pair<int, Seg>> fill;
    {
      std::unique_lock<std::mutex> g(mu_);
      bool any = std::find(used_.begin(), used_.end(), true) != used_.end();
      if (!any && queue_.empty()) cv_.wait_for(g, std::chrono::milliseconds(200), [&] { return stop_ || !queue_.empty(); });
      if (stop_) return;
      for (int b = 0; b < slots_ && !queue_.empty(); b++) {
        if (used_[b]) continue;
        Seg s = std::move(queue_.front());
        queue_.pop_front();
        if (s.job->cancelled) { b--; continue; }
        used_[b] = true;
        fill.push_back({b, std::move(s)});
      }
    }
    for (auto& [b, s] : fill) {
      try {
        uint64_t key = seed_key(s.job->seed + 1000003ull * s.tries, (uint64_t)s.index);
        model_.prefill(b, s.job->pieces[s.index].ids, key);
        std::lock_guard<std::mutex> g(mu_);
        running_[b] = std::move(s);
      } catch (const std::exception& e) {
        Seg bad = std::move(s);
        {
          std::lock_guard<std::mutex> g(mu_);
          used_[b] = false;
        }
        finish(bad, nullptr, fmt("预填充失败：%s", e.what()));
      }
    }
    int top = -1;
    {
      std::lock_guard<std::mutex> g(mu_);
      for (int b = 0; b < slots_; b++)
        if (used_[b]) top = b;
    }
    if (top < 0) continue;
    // 2. 批大小取不小于最高槽位号的 2 的幂（每种大小一张 graph）。
    int n = 1;
    while (n < top + 1) n *= 2;
    n = std::min(n, slots_);
    double t0 = now_seconds();
    try {
      model_.run_steps(n, chunk_);
      model_.read_status(n, status);
    } catch (const std::exception& e) {
      log("显卡出错，停止服务：%s", e.what());
      std::exit(3);
    }
    {
      std::lock_guard<std::mutex> g(mu_);
      st_.replays += chunk_;
      st_.gpu_seconds += now_seconds() - t0;
      for (int b = 0; b < n; b++)
        if (used_[b]) st_.row_steps += chunk_;
    }
    // 3. 收下结束的段。
    for (int b = 0; b < n; b++) {
      if (!used_[b] || !status[b].done) continue;
      Seg s;
      {
        std::lock_guard<std::mutex> g(mu_);
        s = std::move(running_[b]);
        running_[b] = Seg{};
      }
      bool cancelled = s.job->cancelled;
      std::vector<float> wave;
      std::string err;
      bool retry = false;
      if (!cancelled) {
        if (!status[b].stopped) {
          err = fmt("生成到上限（%d 帧）仍没有停止：文字可能太长或读不出来", status[b].nout);
          retry = s.tries == 0;
        } else {
          try {
            wave = model_.decode(b);
          } catch (const std::exception& e) {
            err = fmt("解码失败：%s", e.what());
          }
          // 几乎全是静音也当失败（规格第 10 节）。
          if (err.empty()) {
            size_t frames = wave.size() / 4410, quiet = 0;
            for (size_t f = 0; f < frames; f++) {
              double a = 0;
              for (size_t k = 0; k < 4410; k++) a += std::fabs(wave[f * 4410 + k]);
              if (a / 4410 <= 1e-3) quiet++;
            }
            if (frames > 0 && quiet * 2 > frames) {
              err = "合成结果几乎全是静音";
              retry = s.tries == 0;
            }
          }
        }
      }
      model_.release(b);
      {
        std::lock_guard<std::mutex> g(mu_);
        used_[b] = false;
        if (!cancelled) {
          st_.segments++;
          if (retry) {
            st_.retried++;
            s.tries++;
            queue_.push_front(std::move(s));
            continue;
          }
          if (!err.empty()) st_.failed++;
          st_.audio_samples += (long long)wave.size();
        }
      }
      if (cancelled) {
        if (--s.job->remaining == 0) { /* 会话已经关了，不回复 */ }
        continue;
      }
      s.job->steps += status[b].nout;
      if (err.empty() && maybe_resplit(s, wave)) continue;
      finish(s, err.empty() ? &wave : nullptr, err);
    }
  }
}

}  // namespace ming
