// Qwen2 的字节级 BPE 分词器（与 tokenizers 库读 tokenizer.json 的结果一致，见 docs/规格.md 2.3 节）。
#pragma once

#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace ming {

class Tokenizer {
 public:
  // 目录里要有 vocab.json、merges.txt、added_tokens.json。
  explicit Tokenizer(const std::string& dir);

  // 分词：添加词元（<|im_start|>、<audio> 等）在文字里精确匹配，各自成一个词元；其余按 BPE。
  // 不加 BOS、EOS。
  std::vector<int> encode(std::string_view text) const;
  // 不认添加词元（把它们也当普通文字切）。
  std::vector<int> encode_plain(std::string_view text) const;

  int special(const std::string& token) const;  // 添加词元的编号；没有时抛 Error
  // 文字里有没有添加词元的字面（例如 "<audio>"）；有时返回它，否则空串。
  std::string find_special(std::string_view text) const;

 private:
  std::unordered_map<std::string, int> vocab_;
  std::unordered_map<std::string, int> ranks_;  // "a b" → 合并的先后
  std::vector<std::pair<std::string, int>> added_;  // 按长度从长到短
  std::string byte_char_[256];
  mutable std::mutex mu_;
  mutable std::unordered_map<std::string, std::vector<int>> cache_;

  void bpe(const std::string& piece, std::vector<int>& out) const;
};

// 预切分（GPT-2 的正则，规格 2.3 节），返回每段的字节范围。测试用也导出。
std::vector<std::pair<size_t, size_t>> pretokenize(std::string_view text);

// 码位是不是字母或数字（Unicode 的 L、N 类，同 Python 的 isalnum 的大部分情形）。
bool unicode_alnum(unsigned cp);

// UTF-8 解码成码位（坏字节按 U+FFFD）。
std::vector<std::pair<unsigned, size_t>> utf8_decode(std::string_view s);  // (码位, 起始字节)

}  // namespace ming
