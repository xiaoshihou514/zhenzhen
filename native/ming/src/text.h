// 文字 → 提示词元（规格第 2、10、11 节）：拼音标注换同音字、清理、长句切段、按 IP 任务的模板拼提示。
#pragma once

#include <string>
#include <unordered_map>
#include <vector>

#include "json.h"
#include "tokenizer.h"

namespace ming {

// 拼音标注 `[行](hang2)` → 读音唯一的同音字（只改送去合成的文字）。
struct Homophones {
  std::unordered_map<std::string, std::string> table;  // "hang2" → "航"
  void load(const std::string& path);
  // 返回送去合成的文字；subs 追加每个字的处理（与 Python 版的 substitutions 相同）。
  // 音节数与字数不符时抛 Error。
  std::string apply(const std::string& text, Json& subs) const;
};

// 官方不做规范化时的清理（规格 2.1）：空白折叠、去首尾空白、句末补句号。
std::string clean_text(const std::string& text);

// 超过 max_chars 个字的句子在标点处切成每段不超过 seg_chars 个字的几段（规格 10 节）；否则原样一段。
std::vector<std::string> split_long(const std::string& text, size_t max_chars = 80, size_t seg_chars = 40);

size_t count_chars(const std::string& s);  // 码位数
// 读出来的字数：汉字、数字与字母各算一个（判断漏读用）。
int spoken_chars(const std::string& s);
// 在句内的标点（逗号、顿号、分号、冒号、句号等）处切成小句；只有一个小句时原样返回一项。
std::vector<std::string> split_clauses(const std::string& s);

// 内置音色（IP 任务）的完整提示词元：固定模板 + 正文 + 音色说明 + <audio>（规格 2.2）。
class PromptBuilder {
 public:
  explicit PromptBuilder(const Tokenizer& tok);
  std::vector<int> build(const std::string& body, const std::string& voice) const;
  static std::string instruction(const std::string& voice);

 private:
  const Tokenizer& tok_;
  std::vector<int> head_, mid_;  // 正文之前、正文与音色说明之间
  int im_end_, audio_;
};

}  // namespace ming
