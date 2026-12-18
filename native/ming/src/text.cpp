#include "text.h"

#include <algorithm>

#include "common.h"
#include "files.h"

namespace ming {

namespace {

void put(std::string& o, unsigned cp) {
  if (cp < 0x80) o.push_back((char)cp);
  else if (cp < 0x800) { o.push_back((char)(0xC0 | (cp >> 6))); o.push_back((char)(0x80 | (cp & 0x3F))); }
  else if (cp < 0x10000) { o.push_back((char)(0xE0 | (cp >> 12))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
  else { o.push_back((char)(0xF0 | (cp >> 18))); o.push_back((char)(0x80 | ((cp >> 12) & 0x3F))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
}

// Python 的 str.isspace 认的空白。
bool py_space(unsigned c) {
  return (c >= 0x09 && c <= 0x0D) || (c >= 0x1C && c <= 0x20) || c == 0x85 || c == 0xA0 || c == 0x1680 ||
         (c >= 0x2000 && c <= 0x200A) || c == 0x2028 || c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000;
}

bool is_han(unsigned c) {
  return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) || (c >= 0x20000 && c <= 0x2FFFF) ||
         (c >= 0xF900 && c <= 0xFAFF);
}

bool ascii_alnum(unsigned c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

// 标注里拼音的字符：[A-Za-züÜv:0-9 ]
bool mark_char(unsigned c) { return ascii_alnum(c) || c == 0xFC || c == 0xDC || c == ':' || c == ' '; }

std::string lower_ascii(std::string s) {
  for (auto& ch : s)
    if (ch >= 'A' && ch <= 'Z') ch = (char)(ch + 32);
  return s;
}

void replace_all(std::string& s, const std::string& a, const std::string& b) {
  for (size_t p = 0; (p = s.find(a, p)) != std::string::npos; p += b.size()) s.replace(p, a.size(), b);
}

}  // namespace

size_t count_chars(const std::string& s) { return utf8_decode(s).size(); }

int spoken_chars(const std::string& s) {
  int n = 0;
  for (auto [c, _] : utf8_decode(s))
    if (is_han(c) || ascii_alnum(c)) n++;
  return n;
}

std::vector<std::string> split_clauses(const std::string& s) {
  auto cps = utf8_decode(s);
  auto at = [&](size_t k) { return k < cps.size() ? cps[k].second : s.size(); };
  auto punct = [](unsigned c) {
    return c == 0xFF0C || c == 0x3002 || c == 0xFF01 || c == 0xFF1F || c == 0xFF1B || c == 0xFF1A || c == 0x3001 ||
           c == ',' || c == ';' || c == ':' || c == '!' || c == '?';
  };
  std::vector<std::string> out;
  size_t a = 0;
  for (size_t k = 0; k < cps.size(); k++)
    if (punct(cps[k].first)) {
      std::string piece = s.substr(at(a), at(k + 1) - at(a));
      if (spoken_chars(piece) > 0) out.push_back(piece);
      else if (!out.empty()) out.back() += piece;
      a = k + 1;
    }
  if (a < cps.size()) {
    std::string piece = s.substr(at(a));
    if (spoken_chars(piece) > 0) out.push_back(piece);
    else if (!out.empty()) out.back() += piece;
  }
  if (out.empty()) out.push_back(s);
  return out;
}

void Homophones::load(const std::string& path) {
  Json j = parse_json(read_file(path));
  for (auto& [k, v] : j.obj)
    if (v.is_str()) table[k] = v.s;
}

std::string Homophones::apply(const std::string& text, Json& subs) const {
  auto cps = utf8_decode(text);
  size_t n = cps.size();
  auto at = [&](size_t k) { return k < n ? cps[k].second : text.size(); };
  std::string out;
  size_t i = 0;
  while (i < n) {
    // \[([^\[\]()]+)\]\(([A-Za-züÜv:0-9 ]+)\)
    if (cps[i].first == '[') {
      size_t j = i + 1;
      while (j < n && cps[j].first != '[' && cps[j].first != ']' && cps[j].first != '(' && cps[j].first != ')') j++;
      if (j > i + 1 && j < n && cps[j].first == ']' && j + 1 < n && cps[j + 1].first == '(') {
        size_t k = j + 2;
        while (k < n && mark_char(cps[k].first)) k++;
        if (k > j + 2 && k < n && cps[k].first == ')') {
          std::string mark = text.substr(at(i), at(k + 1) - at(i));
          std::vector<std::string> hanzi;
          for (size_t x = i + 1; x < j; x++)
            if (!py_space(cps[x].first)) hanzi.push_back(text.substr(at(x), at(x + 1) - at(x)));
          std::string py = text.substr(at(j + 2), at(k) - at(j + 2));
          std::vector<std::string> sylls;
          for (size_t p = 0; p < py.size();) {
            while (p < py.size() && py[p] == ' ') p++;
            size_t q = p;
            while (q < py.size() && py[q] != ' ') q++;
            if (q > p) sylls.push_back(py.substr(p, q - p));
            p = q;
          }
          if (sylls.size() != hanzi.size())
            throw Error(fmt("拼音标注“%s”的音节数（%zu）与汉字数（%zu）不符", mark.c_str(), sylls.size(), hanzi.size()));
          for (size_t x = 0; x < hanzi.size(); x++) {
            std::string key = lower_ascii(sylls[x]);
            replace_all(key, "\xC3\xBC", "v");  // ü
            replace_all(key, "\xC3\x9C", "v");  // Ü（已小写的 ASCII 之外）
            replace_all(key, "u:", "v");
            if (!key.empty() && key.back() == '0') key.back() = '5';
            auto it = table.find(key);
            Json s = Json::object();
            s.set("mark", Json::string(mark));
            s.set("char", Json::string(hanzi[x]));
            s.set("pinyin", Json::string(sylls[x]));
            if (it != table.end() && it->second != hanzi[x]) {
              s.set("said", Json::string(it->second));
              out += it->second;
            } else {
              s.set("said", Json::string(hanzi[x]));
              s.set("note", Json::string(it != table.end() ? "原字" : "没有读音唯一的常用同音字，去掉标注留原字"));
              out += hanzi[x];
            }
            subs.push(std::move(s));
          }
          i = k + 1;
          continue;
        }
      }
    }
    out += text.substr(at(i), at(i + 1) - at(i));
    i++;
  }
  return out;
}

std::string clean_text(const std::string& text) {
  auto cps = utf8_decode(text);
  std::vector<unsigned> v;
  bool sp = false;
  for (auto [c, _] : cps) {
    if (py_space(c)) { sp = true; continue; }
    if (sp && !v.empty()) v.push_back(' ');
    sp = false;
    v.push_back(c);
  }
  // 官方 frontend/toolkit.py 的 add_period。
  bool has_han = std::any_of(v.begin(), v.end(), [](unsigned c) { return c >= 0x4E00 && c <= 0x9FFF; });
  if (v.empty()) {
    v.push_back('.');
  } else {
    unsigned last = v.back();
    if (last == 0xFF0C || last == ',' || last == 0x3001 || last == ';' || last == 0xFF1B) {
      v.back() = has_han ? 0x3002 : '.';
    } else if (ascii_alnum(last) || is_han(last) || (last > 0x7F && unicode_alnum(last))) {
      bool zh = (last >= 0x4E00 && last <= 0x9FFF) || (last >= 0x3400 && last <= 0x4DBF);
      v.push_back(zh ? 0x3002 : '.');
    }
  }
  std::string out;
  for (unsigned c : v) put(out, c);
  return out;
}

std::vector<std::string> split_long(const std::string& text, size_t max_chars, size_t seg_chars) {
  auto cps = utf8_decode(text);
  if (cps.size() <= max_chars) return {text};
  auto at = [&](size_t k) { return k < cps.size() ? cps[k].second : text.size(); };
  auto punct = [](unsigned c) {
    return c == 0xFF0C || c == 0x3002 || c == 0xFF01 || c == 0xFF1F || c == 0xFF1B || c == 0xFF1A || c == 0x3001 ||
           c == ',' || c == '.' || c == '!' || c == '?' || c == ';' || c == ':';
  };
  // 先按标点切成小句，再把小句贪心地并成不超过 seg_chars 字的段。
  std::vector<std::pair<size_t, size_t>> clauses;
  size_t s = 0;
  for (size_t k = 0; k < cps.size(); k++)
    if (punct(cps[k].first)) { clauses.push_back({s, k + 1}); s = k + 1; }
  if (s < cps.size()) clauses.push_back({s, cps.size()});
  std::vector<std::string> out;
  size_t a = clauses[0].first, b = a;
  for (auto [x, y] : clauses) {
    if (b > a && y - a > seg_chars) {
      out.push_back(text.substr(at(a), at(b) - at(a)));
      a = x;
    }
    b = y;
  }
  if (b > a) out.push_back(text.substr(at(a), at(b) - at(a)));
  return out;
}

std::string PromptBuilder::instruction(const std::string& voice) {
  std::string v;
  json_quote(v, voice);
  return "{\"audio_sequence\": [{\"\xE5\xBA\x8F\xE5\x8F\xB7\": 1, \"\xE8\xAF\xB4\xE8\xAF\x9D\xE4\xBA\xBA\": \"speaker_1\", "
         "\"\xE6\x96\xB9\xE8\xA8\x80\": null, \"\xE9\xA3\x8E\xE6\xA0\xBC\": null, \"\xE8\xAF\xAD\xE9\x80\x9F\": null, "
         "\"\xE5\x9F\xBA\xE9\xA2\x91\": null, \"\xE9\x9F\xB3\xE9\x87\x8F\": null, \"\xE6\x83\x85\xE6\x84\x9F\": null, "
         "\"BGM\": {\"Genre\": null, \"Mood\": null, \"Instrument\": null, \"Theme\": null, \"ENV\": null, \"SNR\": null}, "
         "\"IP\": " + v + "}]}";
}

PromptBuilder::PromptBuilder(const Tokenizer& tok) : tok_(tok) {
  auto add = [&](std::vector<int>& dst, const char* s) {
    auto ids = tok_.encode(s);
    dst.insert(dst.end(), ids.begin(), ids.end());
  };
  add(head_, "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n");
  add(head_, "<|im_start|>user\n");
  add(head_, "Please generate speech based on the following description.\n");
  add(head_, " Text input:\n");
  add(mid_, "<|im_end|>\n");
  add(mid_, "<|im_start|>assistant\n");
  im_end_ = tok_.special("<|im_end|>");
  audio_ = tok_.special("<audio>");
}

std::vector<int> PromptBuilder::build(const std::string& body, const std::string& voice) const {
  std::string bad = tok_.find_special(body);
  if (!bad.empty()) throw Error(fmt("配音文字里有特殊词元的字面“%s”", bad.c_str()));
  std::vector<int> ids = head_;
  auto b = tok_.encode_plain(body);
  ids.insert(ids.end(), b.begin(), b.end());
  ids.insert(ids.end(), mid_.begin(), mid_.end());
  auto ins = tok_.encode_plain(instruction(voice));
  ids.insert(ids.end(), ins.begin(), ins.end());
  ids.push_back(im_end_);
  ids.push_back(audio_);
  return ids;
}

}  // namespace ming
