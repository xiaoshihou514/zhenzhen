// 公用：报错、日志、计时。
#pragma once

#include <chrono>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>

namespace ming {

// 中文报错：抛出的 Error 的说明直接写进回复。
struct Error : std::runtime_error {
  using std::runtime_error::runtime_error;
};

std::string fmt(const char* f, ...) __attribute__((format(printf, 1, 2)));

// 日志写标准错误：[Ming 时:分:秒] 内容
void log(const char* f, ...) __attribute__((format(printf, 1, 2)));

inline double now_seconds() {
  using namespace std::chrono;
  return duration<double>(steady_clock::now().time_since_epoch()).count();
}

}  // namespace ming
