#include "tokenizer.h"

#include <algorithm>
#include <climits>
#include <fstream>

#include "common.h"
#include "files.h"
#include "json.h"

namespace ming {

namespace {

struct UniRange { unsigned lo, hi; };
#include "unicode_tab.inc"

template <size_t N>
bool in_table(const UniRange (&t)[N], unsigned cp) {
  size_t lo = 0, hi = N;
  while (lo < hi) {
    size_t mid = (lo + hi) / 2;
    if (cp < t[mid].lo) hi = mid;
    else if (cp > t[mid].hi) lo = mid + 1;
    else return true;
  }
  return false;
}

bool is_letter(unsigned cp) {
  if (cp < 0x80) return (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z');
  return in_table(kLetters, cp);
}
bool is_number(unsigned cp) {
  if (cp < 0x80) return cp >= '0' && cp <= '9';
  return in_table(kNumbers, cp);
}
// Unicode 的 White_Space。
bool is_space(unsigned cp) {
  return (cp >= 0x09 && cp <= 0x0D) || cp == 0x20 || cp == 0x85 || cp == 0xA0 || cp == 0x1680 ||
         (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 || cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000;
}
bool is_nl(unsigned cp) { return cp == '\r' || cp == '\n'; }
unsigned lower(unsigned cp) { return (cp >= 'A' && cp <= 'Z') ? cp + 32 : cp; }

void put_utf8(std::string& o, unsigned cp) {
  if (cp < 0x80) o.push_back((char)cp);
  else if (cp < 0x800) { o.push_back((char)(0xC0 | (cp >> 6))); o.push_back((char)(0x80 | (cp & 0x3F))); }
  else if (cp < 0x10000) { o.push_back((char)(0xE0 | (cp >> 12))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
  else { o.push_back((char)(0xF0 | (cp >> 18))); o.push_back((char)(0x80 | ((cp >> 12) & 0x3F))); o.push_back((char)(0x80 | ((cp >> 6) & 0x3F))); o.push_back((char)(0x80 | (cp & 0x3F))); }
}

}  // namespace

bool unicode_alnum(unsigned cp) { return is_letter(cp) || is_number(cp); }

std::vector<std::pair<unsigned, size_t>> utf8_decode(std::string_view s) {
  std::vector<std::pair<unsigned, size_t>> out;
  size_t i = 0;
  while (i < s.size()) {
    unsigned char c = s[i];
    unsigned cp;
    int n;
    if (c < 0x80) { cp = c; n = 1; }
    else if ((c >> 5) == 6) { cp = c & 0x1F; n = 2; }
    else if ((c >> 4) == 14) { cp = c & 0x0F; n = 3; }
    else if ((c >> 3) == 30) { cp = c & 0x07; n = 4; }
    else { out.push_back({0xFFFD, i}); i++; continue; }
    if (i + n > s.size()) { out.push_back({0xFFFD, i}); i++; continue; }
    bool ok = true;
    for (int k = 1; k < n; k++) {
      unsigned char d = s[i + k];
      if ((d >> 6) != 2) { ok = false; break; }
      cp = (cp << 6) | (d & 0x3F);
    }
    if (!ok) { out.push_back({0xFFFD, i}); i++; continue; }
    out.push_back({cp, i});
    i += n;
  }
  return out;
}

// (?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
std::vector<std::pair<size_t, size_t>> pretokenize(std::string_view text) {
  auto cps = utf8_decode(text);
  size_t n = cps.size();
  auto cp = [&](size_t k) { return cps[k].first; };
  auto byte = [&](size_t k) { return k < n ? cps[k].second : text.size(); };
  auto other = [&](size_t k) { unsigned c = cp(k); return !is_space(c) && !is_letter(c) && !is_number(c); };
  std::vector<std::pair<size_t, size_t>> out;
  size_t i = 0;
  while (i < n) {
    size_t end = 0;
    // 1. 缩写
    if (cp(i) == '\'' && i + 1 < n) {
      unsigned a = lower(cp(i + 1));
      unsigned b = i + 2 < n ? lower(cp(i + 2)) : 0;
      if (a == 's' || a == 't') end = i + 2;
      else if ((a == 'r' && b == 'e') || (a == 'v' && b == 'e')) end = i + 3;
      else if (a == 'm') end = i + 2;
      else if (a == 'l' && b == 'l') end = i + 3;
      else if (a == 'd') end = i + 2;
    }
    // 2. 可带一个前导字符的字母串
    if (!end) {
      size_t k = i;
      unsigned c = cp(i);
      if (!is_nl(c) && !is_letter(c) && !is_number(c) && i + 1 < n && is_letter(cp(i + 1))) k = i + 1;
      if (is_letter(cp(k))) {
        while (k < n && is_letter(cp(k))) k++;
        end = k;
      }
    }
    // 3. 一个数字
    if (!end && is_number(cp(i))) end = i + 1;
    // 4. 可带一个前导空格的标点串，吞掉后面的换行
    if (!end) {
      size_t k = i;
      if (cp(i) == ' ' && i + 1 < n && other(i + 1)) k = i + 1;
      if (k < n && other(k)) {
        while (k < n && other(k)) k++;
        while (k < n && is_nl(cp(k))) k++;
        end = k;
      }
    }
    if (!end && is_space(cp(i))) {
      size_t j = i;
      while (j < n && is_space(cp(j))) j++;
      // 5. \s*[\r\n]+：到空白串里最后一个换行为止
      size_t last = SIZE_MAX;
      for (size_t k = i; k < j; k++)
        if (is_nl(cp(k))) last = k;
      if (last != SIZE_MAX) end = last + 1;
      // 6. \s+(?!\S)
      else if (j == n) end = j;
      else if (j - 1 > i) end = j - 1;
      // 7. \s+
      else end = j;
    }
    if (!end) end = i + 1;  // 不会发生；保险
    out.push_back({byte(i), byte(end)});
    i = end;
  }
  return out;
}

Tokenizer::Tokenizer(const std::string& dir) {
  Json vocab = parse_json(read_file(dir + "/vocab.json"));
  for (auto& [k, v] : vocab.obj) vocab_[k] = (int)v.i;
  std::ifstream mf(dir + "/merges.txt");
  if (!mf) throw Error(fmt("读不了 %s/merges.txt", dir.c_str()));
  std::string line;
  int rank = 0;
  while (std::getline(mf, line)) {
    if (line.empty() || line.rfind("#version", 0) == 0) continue;
    ranks_[line] = rank++;
  }
  Json added = parse_json(read_file(dir + "/added_tokens.json"));
  for (auto& [k, v] : added.obj) added_.push_back({k, (int)v.i});
  std::sort(added_.begin(), added_.end(), [](auto& a, auto& b) { return a.first.size() > b.first.size(); });
  // GPT-2 的字节 → 可见字符映射。
  int extra = 0;
  for (int b = 0; b < 256; b++) {
    bool keep = (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255);
    unsigned cp = keep ? (unsigned)b : 256u + extra++;
    put_utf8(byte_char_[b], cp);
  }
}

int Tokenizer::special(const std::string& token) const {
  for (auto& [k, v] : added_)
    if (k == token) return v;
  throw Error(fmt("分词器里没有添加词元 %s", token.c_str()));
}

std::string Tokenizer::find_special(std::string_view text) const {
  for (auto& [k, v] : added_)
    if (text.find(k) != std::string_view::npos) return k;
  return "";
}

void Tokenizer::bpe(const std::string& piece, std::vector<int>& out) const {
  {
    std::lock_guard<std::mutex> g(mu_);
    auto it = cache_.find(piece);
    if (it != cache_.end()) {
      out.insert(out.end(), it->second.begin(), it->second.end());
      return;
    }
  }
  std::vector<std::string> sym;
  for (unsigned char b : piece) sym.push_back(byte_char_[b]);
  while (sym.size() > 1) {
    int best = INT_MAX;
    size_t at = 0;
    for (size_t k = 0; k + 1 < sym.size(); k++) {
      auto it = ranks_.find(sym[k] + " " + sym[k + 1]);
      if (it != ranks_.end() && it->second < best) { best = it->second; at = k; }
    }
    if (best == INT_MAX) break;
    // 同一对在这一轮全部合并（与 tokenizers 的做法一致：按秩逐对合并，相同的对从左到右）。
    std::string a = sym[at], b = sym[at + 1];
    std::vector<std::string> next;
    for (size_t k = 0; k < sym.size();) {
      if (k + 1 < sym.size() && sym[k] == a && sym[k + 1] == b) { next.push_back(a + b); k += 2; }
      else next.push_back(sym[k++]);
    }
    sym.swap(next);
  }
  std::vector<int> ids;
  for (auto& s : sym) {
    auto it = vocab_.find(s);
    if (it == vocab_.end()) throw Error("分词：词表里没有合并结果（不应发生）");
    ids.push_back(it->second);
  }
  {
    std::lock_guard<std::mutex> g(mu_);
    if (cache_.size() > 100000) cache_.clear();
    cache_[piece] = ids;
  }
  out.insert(out.end(), ids.begin(), ids.end());
}

std::vector<int> Tokenizer::encode_plain(std::string_view text) const {
  std::vector<int> out;
  for (auto [a, b] : pretokenize(text)) bpe(std::string(text.substr(a, b - a)), out);
  return out;
}

std::vector<int> Tokenizer::encode(std::string_view text) const {
  std::vector<int> out;
  size_t i = 0, start = 0;
  while (i < text.size()) {
    bool hit = false;
    if (text[i] == '<') {
      for (auto& [k, v] : added_) {
        if (text.compare(i, k.size(), k) == 0) {
          auto part = encode_plain(text.substr(start, i - start));
          out.insert(out.end(), part.begin(), part.end());
          out.push_back(v);
          i += k.size();
          start = i;
          hit = true;
          break;
        }
      }
    }
    if (!hit) i++;
  }
  auto part = encode_plain(text.substr(start));
  out.insert(out.end(), part.begin(), part.end());
  return out;
}

}  // namespace ming
