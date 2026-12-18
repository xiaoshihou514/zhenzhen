#include "common.h"

#include <ctime>
#include <mutex>

namespace ming {

std::string fmt(const char* f, ...) {
  va_list ap;
  va_start(ap, f);
  char buf[1024];
  int n = vsnprintf(buf, sizeof buf, f, ap);
  va_end(ap);
  if (n < (int)sizeof buf) return std::string(buf, n < 0 ? 0 : n);
  std::string s(n, '\0');
  va_start(ap, f);
  vsnprintf(s.data(), n + 1, f, ap);
  va_end(ap);
  return s;
}

void log(const char* f, ...) {
  static std::mutex mu;
  time_t t = time(nullptr);
  struct tm tm;
  localtime_r(&t, &tm);
  va_list ap;
  va_start(ap, f);
  std::lock_guard<std::mutex> g(mu);
  fprintf(stderr, "[Ming %02d:%02d:%02d] ", tm.tm_hour, tm.tm_min, tm.tm_sec);
  vfprintf(stderr, f, ap);
  fputc('\n', stderr);
  fflush(stderr);
  va_end(ap);
}

}  // namespace ming
