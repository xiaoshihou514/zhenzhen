#include "json.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "common.h"

namespace ming {

const Json* Json::get(std::string_view key) const {
  if (kind != Obj) return nullptr;
  for (auto& [k, v] : obj)
    if (k == key) return &v;
  return nullptr;
}

Json& Json::set(std::string key, Json v) {
  kind = Obj;
  for (auto& [k, old] : obj)
    if (k == key) return old = std::move(v);
  obj.emplace_back(std::move(key), std::move(v));
  return obj.back().second;
}

void json_quote(std::string& out, std::string_view s) {
  out.push_back('"');
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          snprintf(buf, sizeof buf, "\\u%04x", c);
          out += buf;
        } else {
          out.push_back((char)c);
        }
    }
  }
  out.push_back('"');
}

static void dump_to(const Json& j, std::string& out) {
  switch (j.kind) {
    case Json::Null: out += "null"; break;
    case Json::Bool: out += j.b ? "true" : "false"; break;
    case Json::Num: {
      if (j.integral) {
        out += std::to_string(j.i);
      } else if (!std::isfinite(j.num)) {
        out += "null";
      } else {
        char buf[32];
        snprintf(buf, sizeof buf, "%.17g", j.num);
        // 尽量短：先试 6、9、12 位有效数字能否读回同一个值。
        for (int p : {6, 9, 12, 15}) {
          char b2[32];
          snprintf(b2, sizeof b2, "%.*g", p, j.num);
          if (strtod(b2, nullptr) == j.num) { memcpy(buf, b2, sizeof b2); break; }
        }
        out += buf;
      }
      break;
    }
    case Json::Str: json_quote(out, j.s); break;
    case Json::Arr:
      out.push_back('[');
      for (size_t k = 0; k < j.arr.size(); k++) {
        if (k) out.push_back(',');
        dump_to(j.arr[k], out);
      }
      out.push_back(']');
      break;
    case Json::Obj:
      out.push_back('{');
      for (size_t k = 0; k < j.obj.size(); k++) {
        if (k) out.push_back(',');
        json_quote(out, j.obj[k].first);
        out.push_back(':');
        dump_to(j.obj[k].second, out);
      }
      out.push_back('}');
      break;
  }
}

std::string Json::dump() const {
  std::string out;
  dump_to(*this, out);
  return out;
}

namespace {

struct Parser {
  std::string_view t;
  size_t p = 0;

  [[noreturn]] void fail(const char* what) { throw Error(fmt("JSON 有误（第 %zu 个字节）：%s", p, what)); }
  void ws() {
    while (p < t.size() && (t[p] == ' ' || t[p] == '\t' || t[p] == '\n' || t[p] == '\r')) p++;
  }
  bool eat(char c) {
    ws();
    if (p < t.size() && t[p] == c) { p++; return true; }
    return false;
  }
  static void utf8(std::string& o, unsigned cp) {
    if (cp < 0x80) o.push_back((char)cp);
    else if (cp < 0x800) { o.push_back((char)(0xC0 | (cp >> 6))); o.push_back((char)(0x80 | (cp & 0x3F))); }
    else if (cp < 0x10000) { o.push_back((char)(0xE0 | (cp >> 12))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
    else { o.push_back((char)(0xF0 | (cp >> 18))); o.push_back((char)(0x80 | ((cp >> 12) & 0x3F))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
  }
  unsigned hex4() {
    if (p + 4 > t.size()) fail("\\u 后面不足四位");
    unsigned v = 0;
    for (int k = 0; k < 4; k++) {
      char c = t[p++];
      v <<= 4;
      if (c >= '0' && c <= '9') v |= c - '0';
      else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
      else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
      else fail("\\u 后面不是十六进制");
    }
    return v;
  }
  std::string str() {
    if (!eat('"')) fail("应当是字符串");
    std::string o;
    while (true) {
      if (p >= t.size()) fail("字符串没有结束");
      char c = t[p++];
      if (c == '"') break;
      if (c != '\\') { o.push_back(c); continue; }
      if (p >= t.size()) fail("转义没有结束");
      char e = t[p++];
      switch (e) {
        case '"': o.push_back('"'); break;
        case '\\': o.push_back('\\'); break;
        case '/': o.push_back('/'); break;
        case 'b': o.push_back('\b'); break;
        case 'f': o.push_back('\f'); break;
        case 'n': o.push_back('\n'); break;
        case 'r': o.push_back('\r'); break;
        case 't': o.push_back('\t'); break;
        case 'u': {
          unsigned cp = hex4();
          if (cp >= 0xD800 && cp < 0xDC00 && p + 6 <= t.size() && t[p] == '\\' && t[p + 1] == 'u') {
            p += 2;
            unsigned lo = hex4();
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
          }
          utf8(o, cp);
          break;
        }
        default: fail("不认识的转义");
      }
    }
    return o;
  }
  Json value(int depth) {
    if (depth > 200) fail("嵌套太深");
    ws();
    if (p >= t.size()) fail("意外结束");
    char c = t[p];
    if (c == '{') {
      p++;
      Json j = Json::object();
      if (eat('}')) return j;
      do {
        std::string k = str();
        if (!eat(':')) fail("缺少冒号");
        j.obj.emplace_back(std::move(k), value(depth + 1));
      } while (eat(','));
      if (!eat('}')) fail("对象没有结束");
      return j;
    }
    if (c == '[') {
      p++;
      Json j = Json::array();
      if (eat(']')) return j;
      do j.arr.push_back(value(depth + 1));
      while (eat(','));
      if (!eat(']')) fail("数组没有结束");
      return j;
    }
    if (c == '"') return Json::string(str());
    if (t.substr(p, 4) == "true") { p += 4; return Json::boolean(true); }
    if (t.substr(p, 5) == "false") { p += 5; return Json::boolean(false); }
    if (t.substr(p, 4) == "null") { p += 4; return Json::null(); }
    size_t s = p;
    bool integral = true;
    if (t[p] == '-') p++;
    while (p < t.size() && ((t[p] >= '0' && t[p] <= '9') || t[p] == '.' || t[p] == 'e' || t[p] == 'E' || t[p] == '+' || t[p] == '-')) {
      if (t[p] == '.' || t[p] == 'e' || t[p] == 'E') integral = false;
      p++;
    }
    if (s == p) fail("不认识的值");
    std::string num(t.substr(s, p - s));
    Json j = Json::number(strtod(num.c_str(), nullptr));
    if (integral) {
      j.integral = true;
      j.i = strtoll(num.c_str(), nullptr, 10);
    }
    return j;
  }
};

}  // namespace

Json parse_json(std::string_view text) {
  Parser ps{text};
  Json j = ps.value(0);
  ps.ws();
  if (ps.p != text.size()) ps.fail("值后面还有多余的内容");
  return j;
}

}  // namespace ming
