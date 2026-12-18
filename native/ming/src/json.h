// 极简 JSON：协议用的逐行请求与回复、safetensors 的文件头、vocab.json。
#pragma once

#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace ming {

struct Json {
  enum Kind { Null, Bool, Num, Str, Arr, Obj } kind = Null;
  bool b = false;
  double num = 0;
  bool integral = false;  // 文字里是整数（没有小数点与指数）
  long long i = 0;
  std::string s;
  std::vector<Json> arr;
  std::vector<std::pair<std::string, Json>> obj;  // 保留键序

  Json() = default;
  static Json null() { return Json(); }
  static Json boolean(bool v) { Json j; j.kind = Bool; j.b = v; return j; }
  static Json number(double v) { Json j; j.kind = Num; j.num = v; return j; }
  static Json integer(long long v) { Json j; j.kind = Num; j.num = (double)v; j.i = v; j.integral = true; return j; }
  static Json string(std::string v) { Json j; j.kind = Str; j.s = std::move(v); return j; }
  static Json array() { Json j; j.kind = Arr; return j; }
  static Json object() { Json j; j.kind = Obj; return j; }

  const Json* get(std::string_view key) const;  // 对象里找键；不是对象或没有时 nullptr
  Json& set(std::string key, Json v);           // 对象：有则替换，没有则追加
  Json& push(Json v) { arr.push_back(std::move(v)); return arr.back(); }

  bool is_str() const { return kind == Str; }
  bool is_num() const { return kind == Num; }
  bool is_int() const { return kind == Num && integral; }
  bool is_obj() const { return kind == Obj; }

  std::string dump() const;  // 紧凑写法，中文原样（不转 \u）
};

// 解析；出错时抛 Error（中文说明）。
Json parse_json(std::string_view text);

// 写出 JSON 字符串字面量（带引号）。
void json_quote(std::string& out, std::string_view s);

}  // namespace ming
