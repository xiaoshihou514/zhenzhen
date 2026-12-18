// 真真的 Ming 原生配音服务（协议见 docs/设计.md 第 4.2 节；与 worker/ming 的 Python 版相同）。
//
//   ming-server serve --socket 路径 [选项]     常驻：一块卡上加载一次模型，听本机的 Unix 套接字（只有本用户能连），
//                                              每个连接是一个会话，所有会话的句子进同一批；空闲超过 --idle-minutes 退出
//   ming-server stdio [选项]                   不常驻：标准输入输出就是会话，标准输入关闭或超过 --max-minutes 退出
//   ming-server connect --gpu N [选项]         连上第 N 块卡上的常驻服务（没有就拉起），把标准输入输出接过去
// 选项：--weights 目录（model.safetensors 与分词器文件）、--voices 文件、--homophones 文件、--slots 32、--chunk 4、
//       --idle-minutes 30、--max-minutes 0、--no-warmup、--fp32
// 精度：有张量核心的卡（sm_70 以上）上，流匹配头与聚合器的矩阵乘默认用 fp16 输入、fp32 累加，2080 Ti 上吞吐约翻倍，
// 24 句新闻的识别字错率与全 fp32 相同；--fp32 关掉。主干、停止判断与 VAE 一律 fp32。
//
// 协议的扩展（与 Python 版相同）：就绪行有 window（可以同时在途的请求数）、speed: false（内置音色不能调语速，
// 由调用方变速）、pinyin: false（拼音标注换成同音字，回复里有 said 与 substitutions）；不给逐字时间戳。
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "common.h"
#include "engine.h"
#include "json.h"
#include "text.h"
#include "tokenizer.h"

using namespace ming;

namespace {

const char* kModelName = "Ming-3.0-tts-0.5B-cuda";

struct Options {
  std::string mode, socket, weights, voices, homophones;
  int slots = 32, chunk = 4, gpu = -1;
  double idle_minutes = 30, max_minutes = 0;
  bool warmup = true;
  bool dit_half = true;  // 有张量核心的卡（sm_70 以上）默认用；1080 这类卡自动退回 fp32
  std::vector<std::string> pass;  // connect 拉起服务时原样传下去的参数
};

std::string self_dir() {
  char buf[4096];
  ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
  if (n <= 0) return ".";
  std::string p(buf, n);
  return p.substr(0, p.rfind('/'));
}

std::string base64(const std::string& in) {
  static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve((in.size() + 2) / 3 * 4);
  size_t i = 0;
  for (; i + 2 < in.size(); i += 3) {
    unsigned v = ((unsigned char)in[i] << 16) | ((unsigned char)in[i + 1] << 8) | (unsigned char)in[i + 2];
    out += t[v >> 18]; out += t[(v >> 12) & 63]; out += t[(v >> 6) & 63]; out += t[v & 63];
  }
  if (i + 1 == in.size()) {
    unsigned v = (unsigned char)in[i] << 16;
    out += t[v >> 18]; out += t[(v >> 12) & 63]; out += "==";
  } else if (i + 2 == in.size()) {
    unsigned v = ((unsigned char)in[i] << 16) | ((unsigned char)in[i + 1] << 8);
    out += t[v >> 18]; out += t[(v >> 12) & 63]; out += t[(v >> 6) & 63]; out += '=';
  }
  return out;
}

// 16 位 PCM 单声道 WAV。
std::string wav16(const std::vector<float>& x, int rate) {
  std::string w;
  auto u32 = [&](uint32_t v) { w.append((const char*)&v, 4); };
  auto u16 = [&](uint16_t v) { w.append((const char*)&v, 2); };
  uint32_t data = (uint32_t)x.size() * 2;
  w += "RIFF"; u32(36 + data); w += "WAVEfmt "; u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16);
  w += "data"; u32(data);
  for (float v : x) {
    float c = std::max(-1.f, std::min(1.f, v));
    int16_t s = (int16_t)lrintf(c * 32767.f);
    w.append((const char*)&s, 2);
  }
  return w;
}

std::string short_host() {
  char h[256] = {0};
  gethostname(h, sizeof h - 1);
  std::string s(h);
  return s.substr(0, s.find('.'));
}

struct Service;

struct Session : std::enable_shared_from_this<Session> {
  Service* svc;
  int in_fd, out_fd;
  std::mutex wmu;
  std::atomic<bool> closed{false};
  std::atomic<int> inflight{0};
  Session(Service* s, int i, int o) : svc(s), in_fd(i), out_fd(o) {}
  void send(const Json& j) {
    if (closed) return;
    std::string line = j.dump() + "\n";
    std::lock_guard<std::mutex> g(wmu);
    size_t off = 0;
    while (off < line.size()) {
      ssize_t n = write(out_fd, line.data() + off, line.size() - off);
      if (n <= 0) {
        if (n < 0 && errno == EINTR) continue;
        closed = true;
        return;
      }
      off += (size_t)n;
    }
  }
  void serve();
  void synth(const Json& req);
};

struct Service {
  Options opt;
  std::unique_ptr<Tokenizer> tok;
  std::unique_ptr<PromptBuilder> prompts;
  Homophones homo;
  std::set<std::string> voices;
  std::unique_ptr<Engine> engine;
  std::string load_error;
  std::atomic<bool> loaded{false};
  std::mutex mu;
  std::condition_variable cv;
  std::atomic<int> sessions{0};
  std::atomic<double> last_active{0};
  double started = now_seconds();
  int window() const { return std::max(4, 2 * opt.slots); }
  void touch() { last_active = now_seconds(); }

  void load() {
    try {
      std::string dir = opt.weights;
      tok = std::make_unique<Tokenizer>(dir);
      prompts = std::make_unique<PromptBuilder>(*tok);
      homo.load(opt.homophones);
      std::ifstream vf(opt.voices);
      if (!vf) throw Error(fmt("读不了音色表 %s", opt.voices.c_str()));
      for (std::string l; std::getline(vf, l);)
        if (!l.empty() && l[0] != '#') voices.insert(l);
      engine = std::make_unique<Engine>(dir + "/model.safetensors", opt.slots, opt.chunk, opt.dit_half);
      engine->start();
      if (opt.warmup) warm();
      log("就绪：%s，%s，槽位 %d，加载 %.1f 秒", kModelName, engine->model().device_name().c_str(), opt.slots,
          engine->model().load_seconds());
    } catch (const std::exception& e) {
      load_error = fmt("加载失败：%s", e.what());
      log("%s", load_error.c_str());
      engine.reset();
    }
    loaded = true;
    cv.notify_all();
  }

  void warm() {
    auto j = std::make_shared<Job>();
    j->voice = "灵心恬_中性";
    Piece p;
    p.ids = prompts->build(clean_text("预热一下。"), j->voice);
    j->pieces.push_back(std::move(p));
    std::mutex m;
    std::condition_variable c;
    bool done = false;
    j->done = [&](Job&) {
      std::lock_guard<std::mutex> g(m);
      done = true;
      c.notify_all();
    };
    engine->submit(j);
    std::unique_lock<std::mutex> g(m);
    c.wait_for(g, std::chrono::seconds(300), [&] { return done; });
  }

  void wait_loaded() {
    std::unique_lock<std::mutex> g(mu);
    cv.wait(g, [&] { return loaded.load(); });
  }

  Json ready() {
    Json r = Json::object();
    if (!engine) {
      r.set("ready", Json::boolean(false));
      r.set("error", Json::string(load_error.empty() ? "加载失败" : load_error));
      return r;
    }
    r.set("ready", Json::boolean(true));
    r.set("model", Json::string(kModelName));
    Json vs = Json::array();
    for (auto& v : voices) vs.push(Json::string(v));
    r.set("voices", vs);
    r.set("sample_rate", Json::integer(kSampleRate));
    r.set("device", Json::string(engine->model().device_name()));
    r.set("load_seconds", Json::number(std::round(engine->model().load_seconds() * 100) / 100));
    r.set("pinyin", Json::boolean(false));
    r.set("speed", Json::boolean(false));
    r.set("window", Json::integer(window()));
    r.set("slots", Json::integer(opt.slots));
    r.set("precision", Json::string(engine->model().dit_half() ? "dit-fp16" : "fp32"));
    r.set("host", Json::string(short_host()));
    return r;
  }

  Json info() {
    Json r = Json::object();
    r.set("ok", Json::boolean(true));
    r.set("op", Json::string("info"));
    r.set("model", Json::string(kModelName));
    r.set("uptime", Json::number(std::round((now_seconds() - started) * 10) / 10));
    r.set("sessions", Json::integer(sessions));
    if (engine) {
      EngineStats s = engine->stats();
      r.set("device", Json::string(engine->model().device_name()));
      r.set("slots", Json::integer(opt.slots));
      r.set("queued", Json::integer(engine->busy()));
      Json st = Json::object();
      st.set("segments", Json::integer(s.segments));
      st.set("failed", Json::integer(s.failed));
      st.set("retried", Json::integer(s.retried));
      st.set("resplit", Json::integer(s.resplit));
      st.set("replays", Json::integer(s.replays));
      st.set("row_steps", Json::integer(s.row_steps));
      r.set("stats", st);
      r.set("occupancy", Json::number(s.replays ? (double)s.row_steps / ((double)s.replays * opt.slots) : 0));
      r.set("audio_seconds", Json::number(std::round(s.audio_samples / (double)kSampleRate * 10) / 10));
      r.set("gpu_seconds", Json::number(std::round(s.gpu_seconds * 10) / 10));
    }
    return r;
  }
};

void Session::serve() {
  svc->wait_loaded();
  send(svc->ready());
  if (!svc->engine) return;
  FILE* f = fdopen(dup(in_fd), "r");
  char* line = nullptr;
  size_t cap = 0;
  ssize_t n;
  while ((n = getline(&line, &cap, f)) > 0) {
    std::string s(line, n);
    while (!s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ')) s.pop_back();
    if (s.empty()) continue;
    svc->touch();
    Json req;
    try {
      req = parse_json(s);
      if (!req.is_obj()) throw Error("请求要是 JSON 对象");
    } catch (const std::exception& e) {
      Json r = Json::object();
      r.set("ok", Json::boolean(false));
      r.set("error", Json::string(fmt("请求不是合法的 JSON：%s", e.what())));
      send(r);
      continue;
    }
    const Json* op = req.get("op");
    std::string o = op && op->is_str() ? op->s : "";
    if (o == "synth") {
      synth(req);
    } else if (o == "info") {
      Json r = svc->info();
      if (const Json* id = req.get("id")) r.set("id", *id);
      send(r);
    } else if (o == "quit") {
      break;
    } else {
      Json r = Json::object();
      if (const Json* id = req.get("id")) r.set("id", *id);
      r.set("ok", Json::boolean(false));
      r.set("error", Json::string(fmt("不认识的请求类型：%s（只有 synth、info、quit）", o.c_str())));
      send(r);
    }
  }
  free(line);
  fclose(f);
}

void Session::synth(const Json& req) {
  Json id = req.get("id") ? *req.get("id") : Json::null();
  auto fail = [&](const std::string& msg) {
    Json r = Json::object();
    r.set("id", id);
    r.set("ok", Json::boolean(false));
    r.set("error", Json::string(msg));
    send(r);
  };
  const Json* text = req.get("text");
  if (!text || !text->is_str() || text->s.find_first_not_of(" \t\r\n") == std::string::npos)
    return fail("缺少配音文字（text）");
  const Json* voice = req.get("voice");
  if (!voice || !voice->is_str() || !svc->voices.count(voice->s))
    return fail(fmt("没有这个音色：%s；可用的音色见就绪行的 voices（带情感变体的要写全，如 灵心恬_中性）",
                    voice && voice->is_str() ? voice->s.c_str() : "（没有给）"));
  long long seed = 1234;
  if (const Json* s = req.get("seed")) {
    if (!s->is_int()) return fail("种子（seed）要是整数");
    seed = s->i;
  }
  auto job = std::make_shared<Job>();
  job->voice = voice->s;
  job->seed = (uint64_t)seed;
  job->owner = this;
  Json subs = Json::array();
  std::string said;
  std::vector<std::string> job_texts;
  try {
    said = svc->homo.apply(text->s, subs);
    std::string cleaned = clean_text(said);
    for (auto& seg : split_long(cleaned)) {
      Piece p;
      p.ids = svc->prompts->build(clean_text(seg), job->voice);
      p.chars = spoken_chars(seg);
      job->pieces.push_back(std::move(p));
      job_texts.push_back(seg);
    }
  } catch (const std::exception& e) {
    return fail(fmt("文字处理失败：%s", e.what()));
  }
  auto self = shared_from_this();
  size_t nfrag = job->pieces.size();
  {
    Service* svc_ = svc;
    std::string voice_ = job->voice;
    job->resplit = [svc_, voice_, job_texts](int k) {
      std::vector<std::pair<std::vector<int>, int>> out;
      if (k < 0 || k >= (int)job_texts.size()) return out;
      for (auto& c : split_clauses(job_texts[k]))
        out.push_back({svc_->prompts->build(clean_text(c), voice_), spoken_chars(c)});
      return out;
    };
  }
  job->done = [self, id, said, subs, nfrag](Job& j) {
    self->inflight--;
    Json r = Json::object();
    r.set("id", id);
    if (!j.error.empty()) {
      r.set("ok", Json::boolean(false));
      r.set("error", Json::string(j.error));
      r.set("said", Json::string(said));
      self->send(r);
      return;
    }
    std::vector<float> all;
    for (size_t k = 0; k < nfrag; k++) {
      const Piece& p = j.pieces[k];
      if (p.children.empty()) all.insert(all.end(), p.wave.begin(), p.wave.end());
      for (int c : p.children) all.insert(all.end(), j.pieces[c].wave.begin(), j.pieces[c].wave.end());
    }
    r.set("ok", Json::boolean(true));
    r.set("sample_rate", Json::integer(kSampleRate));
    r.set("duration", Json::number(std::round(all.size() * 1000.0 / kSampleRate) / 1000));
    r.set("audio", Json::string(base64(wav16(all, kSampleRate))));
    r.set("said", Json::string(said));
    r.set("fragments", Json::integer((long long)nfrag));
    r.set("steps", Json::integer(j.steps));
    if (j.resplits) r.set("resplit", Json::integer(j.resplits));
    r.set("seconds", Json::number(std::round((now_seconds() - j.t0) * 1000) / 1000));
    if (!subs.arr.empty()) r.set("substitutions", subs);
    self->send(r);
  };
  inflight++;
  svc->engine->submit(job);
}

// ───────────────────────────── serve ─────────────────────────────

ino_t inode_of(const std::string& p) {
  struct stat st;
  return stat(p.c_str(), &st) == 0 ? st.st_ino : 0;
}

int run_serve(Service& svc) {
  const std::string& path = svc.opt.socket;
  std::string dir = path.substr(0, path.rfind('/'));
  mkdir(dir.c_str(), 0700);
  unlink(path.c_str());
  int srv = socket(AF_UNIX, SOCK_STREAM, 0);
  sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  if (path.size() >= sizeof addr.sun_path) throw Error("套接字路径太长");
  strcpy(addr.sun_path, path.c_str());
  mode_t old = umask(0077);
  if (bind(srv, (sockaddr*)&addr, sizeof addr) != 0) throw Error(fmt("绑定不了套接字 %s：%s", path.c_str(), strerror(errno)));
  umask(old);
  listen(srv, 16);
  ino_t ino = inode_of(path);
  log("在 %s 上等连接（pid %d）", path.c_str(), (int)getpid());
  svc.touch();
  std::thread([&svc] { svc.load(); }).detach();
  std::thread([&svc, srv] {
    while (true) {
      int c = accept(srv, nullptr, nullptr);
      if (c < 0) {
        if (errno == EINTR) continue;
        return;
      }
      std::thread([&svc, c] {
        svc.sessions++;
        svc.touch();
        auto s = std::make_shared<Session>(&svc, c, c);
        try {
          s->serve();
        } catch (const std::exception& e) {
          log("会话出错：%s", e.what());
        }
        s->closed = true;
        if (svc.engine) svc.engine->cancel(s.get());
        close(c);
        svc.sessions--;
        svc.touch();
      }).detach();
    }
  }).detach();
  double idle = svc.opt.idle_minutes * 60;
  while (true) {
    sleep(5);
    if (svc.loaded && !svc.engine) {
      sleep(5);  // 让等着的会话收到“没有就绪”
      break;
    }
    if (inode_of(path) != ino) {
      log("套接字被删除或换成了别的服务，退出");
      break;
    }
    if (idle > 0 && svc.sessions == 0 && (!svc.engine || svc.engine->busy() == 0) &&
        now_seconds() - svc.last_active > idle) {
      log("空闲超过 %g 分钟，退出", svc.opt.idle_minutes);
      break;
    }
  }
  if (inode_of(path) == ino) unlink(path.c_str());
  _exit(0);
}

// ───────────────────────────── stdio ─────────────────────────────

int run_stdio(Service& svc) {
  if (svc.opt.max_minutes > 0) {
    double m = svc.opt.max_minutes;
    std::thread([m] {
      std::this_thread::sleep_for(std::chrono::duration<double>(m * 60));
      log("运行超过 %g 分钟，退出", m);
      _exit(3);
    }).detach();
  }
  svc.load();
  auto s = std::make_shared<Session>(&svc, 0, 1);
  s->serve();
  // 标准输入关了：等在途的请求做完（最多 600 秒）再退出。
  double deadline = now_seconds() + 600;
  while (s->inflight > 0 && now_seconds() < deadline && !s->closed) usleep(100000);
  fflush(stdout);
  _exit(svc.engine ? 0 : 2);
}

// ───────────────────────────── connect ─────────────────────────────

void not_ready(const std::string& msg) {
  log("%s", msg.c_str());
  Json r = Json::object();
  r.set("ready", Json::boolean(false));
  r.set("error", Json::string(msg));
  std::string line = r.dump() + "\n";
  if (write(1, line.data(), line.size()) < 0) {}
  _exit(1);
}

int try_connect(const std::string& path) {
  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  strncpy(addr.sun_path, path.c_str(), sizeof addr.sun_path - 1);
  if (connect(s, (sockaddr*)&addr, sizeof addr) == 0) return s;
  close(s);
  return -1;
}

std::string tail_file(const std::string& p, int n = 5) {
  std::ifstream f(p);
  std::vector<std::string> lines;
  for (std::string l; std::getline(f, l);)
    if (!l.empty()) lines.push_back(l);
  std::string out;
  for (size_t k = lines.size() > (size_t)n ? lines.size() - n : 0; k < lines.size(); k++) out += (out.empty() ? "" : " / ") + lines[k];
  return out;
}

int run_connect(Options& o, const char* argv0) {
  if (o.gpu < 0) not_ready("要用 --gpu 卡号 指定用哪块卡");
  const char* tmp = getenv("TMPDIR");
  std::string run_dir = tmp && *tmp ? tmp : fmt("/tmp/zz-%d", (int)getuid());
  mkdir(run_dir.c_str(), 0700);
  std::string path = fmt("%s/ming-native-dev%d.sock", run_dir.c_str(), o.gpu);
  int s = try_connect(path);
  if (s < 0) {
    int lk = open((path + ".lock").c_str(), O_CREAT | O_RDWR, 0600);
    flock(lk, LOCK_EX);
    s = try_connect(path);
    if (s < 0) {
      unlink(path.c_str());
      std::string logf = fmt("%s/ming-native-dev%d.log", run_dir.c_str(), o.gpu);
      pid_t p = fork();
      if (p == 0) {
        setsid();
        int lf = open(logf.c_str(), O_CREAT | O_WRONLY | O_APPEND, 0600);
        int nul = open("/dev/null", O_RDONLY);
        dup2(nul, 0);
        dup2(lf, 1);
        dup2(lf, 2);
        setenv("CUDA_VISIBLE_DEVICES", std::to_string(o.gpu).c_str(), 1);
        if (chdir("/") != 0) {}
        std::vector<std::string> args = {argv0, "serve", "--socket", path};
        args.insert(args.end(), o.pass.begin(), o.pass.end());
        std::vector<char*> av;
        for (auto& a : args) av.push_back((char*)a.c_str());
        av.push_back(nullptr);
        execv("/proc/self/exe", av.data());
        _exit(127);
      }
      log("第 %d 块卡上没有服务，拉起一个（pid %d，日志 %s）", o.gpu, (int)p, logf.c_str());
      double deadline = now_seconds() + 180;
      while (now_seconds() < deadline) {
        s = try_connect(path);
        if (s >= 0) break;
        int st;
        if (waitpid(p, &st, WNOHANG) == p) not_ready(fmt("服务没起来：%s", tail_file(logf).c_str()));
        usleep(300000);
      }
      if (s < 0) not_ready(fmt("服务三分钟内没有开始听连接：%s", tail_file(logf).c_str()));
    }
    flock(lk, LOCK_UN);
    close(lk);
  }
  // 转发：标准输入 → 套接字，套接字 → 标准输出。
  std::thread up([s] {
    char buf[1 << 16];
    while (true) {
      ssize_t n = read(0, buf, sizeof buf);
      if (n <= 0) break;
      ssize_t off = 0;
      while (off < n) {
        ssize_t w = write(s, buf + off, n - off);
        if (w <= 0) return;
        off += w;
      }
    }
    shutdown(s, SHUT_WR);
  });
  up.detach();
  char buf[1 << 16];
  while (true) {
    ssize_t n = read(s, buf, sizeof buf);
    if (n <= 0) break;
    ssize_t off = 0;
    while (off < n) {
      ssize_t w = write(1, buf + off, n - off);
      if (w <= 0) _exit(0);
      off += w;
    }
  }
  _exit(0);
}

void usage() {
  fprintf(stderr,
          "用法：ming-server serve --socket 路径 [选项] | stdio [选项] | connect --gpu N [选项]\n"
          "选项：--weights 目录 --voices 文件 --homophones 文件 --slots 32 --chunk 4 --idle-minutes 30 "
          "--max-minutes 0 --no-warmup --fp32\n");
}

}  // namespace

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  if (argc < 2) {
    usage();
    return 2;
  }
  Options o;
  o.mode = argv[1];
  std::string here = self_dir();
  std::string home = here + "/..";
  o.weights = home + "/weights";
  o.voices = home + "/voices.txt";
  o.homophones = home + "/homophones.json";
  for (int k = 2; k < argc; k++) {
    std::string a = argv[k];
    auto val = [&]() -> std::string {
      if (k + 1 >= argc) {
        usage();
        exit(2);
      }
      return argv[++k];
    };
    if (a == "--socket") o.socket = val();
    else if (a == "--gpu") o.gpu = atoi(val().c_str());
    else if (a == "--weights") { o.weights = val(); o.pass.insert(o.pass.end(), {a, o.weights}); }
    else if (a == "--voices") { o.voices = val(); o.pass.insert(o.pass.end(), {a, o.voices}); }
    else if (a == "--homophones") { o.homophones = val(); o.pass.insert(o.pass.end(), {a, o.homophones}); }
    else if (a == "--slots") { o.slots = atoi(val().c_str()); o.pass.insert(o.pass.end(), {a, std::to_string(o.slots)}); }
    else if (a == "--chunk") { o.chunk = atoi(val().c_str()); o.pass.insert(o.pass.end(), {a, std::to_string(o.chunk)}); }
    else if (a == "--idle-minutes") { o.idle_minutes = atof(val().c_str()); o.pass.insert(o.pass.end(), {a, argv[k]}); }
    else if (a == "--max-minutes") o.max_minutes = atof(val().c_str());
    else if (a == "--no-warmup") { o.warmup = false; o.pass.push_back(a); }
    else if (a == "--fp32") { o.dit_half = false; o.pass.push_back(a); }
    else {
      fprintf(stderr, "不认识的参数：%s\n", a.c_str());
      usage();
      return 2;
    }
  }
  o.slots = std::max(1, std::min(o.slots, 256));
  o.chunk = std::max(1, std::min(o.chunk, 64));
  if (o.mode == "connect") return run_connect(o, argv[0]);
  Service svc;
  svc.opt = o;
  if (o.mode == "serve") {
    if (o.socket.empty()) {
      usage();
      return 2;
    }
    return run_serve(svc);
  }
  if (o.mode == "stdio") return run_stdio(svc);
  usage();
  return 2;
}
