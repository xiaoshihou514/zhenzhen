// 由 UnicodeData.txt 生成分词器预切分要用的两张码位表：字母（\p{L}）与数字（\p{N}）。
// 用法：gen_unicode UnicodeData.txt > src/unicode_tab.inc
// 数据：https://www.unicode.org/Public/15.0.0/ucd/UnicodeData.txt（Unicode 许可，可自由使用）。
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <string>
#include <vector>

struct Range { unsigned lo, hi; };

static void add(std::vector<Range>& v, unsigned lo, unsigned hi) {
  if (!v.empty() && v.back().hi + 1 == lo) v.back().hi = hi;
  else v.push_back({lo, hi});
}

int main(int argc, char** argv) {
  if (argc != 2) { fprintf(stderr, "用法：gen_unicode UnicodeData.txt\n"); return 2; }
  std::ifstream f(argv[1]);
  if (!f) { fprintf(stderr, "读不了 %s\n", argv[1]); return 1; }
  std::vector<Range> L, N;
  std::string line;
  unsigned first = 0;
  bool in_range = false;
  while (std::getline(f, line)) {
    std::vector<std::string> col;
    size_t s = 0;
    for (size_t k = 0; k <= line.size(); k++)
      if (k == line.size() || line[k] == ';') { col.push_back(line.substr(s, k - s)); s = k + 1; }
    if (col.size() < 3) continue;
    unsigned cp = strtoul(col[0].c_str(), nullptr, 16);
    const std::string& name = col[1];
    char cat = col[2].empty() ? '?' : col[2][0];
    unsigned lo = cp;
    if (name.find(", First>") != std::string::npos) { first = cp; in_range = true; continue; }
    if (in_range && name.find(", Last>") != std::string::npos) { lo = first; in_range = false; }
    if (cat == 'L') add(L, lo, cp);
    else if (cat == 'N') add(N, lo, cp);
  }
  printf("// 由 tools/gen_unicode.cpp 从 UnicodeData.txt 生成，不要手改。\n");
  printf("static const UniRange kLetters[] = {\n");
  for (auto& r : L) printf("  {0x%X, 0x%X},\n", r.lo, r.hi);
  printf("};\nstatic const UniRange kNumbers[] = {\n");
  for (auto& r : N) printf("  {0x%X, 0x%X},\n", r.lo, r.hi);
  printf("};\n");
  return 0;
}
