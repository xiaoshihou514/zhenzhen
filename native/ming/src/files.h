// 文件：safetensors 权重（mmap）、npy 参考数据（测试用）、整份读入。
#pragma once

#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace ming {

std::string read_file(const std::string& path);

struct TensorInfo {
  std::string dtype;  // "BF16"、"F32"……
  std::vector<int64_t> shape;
  const uint8_t* data = nullptr;
  size_t bytes = 0;
  int64_t numel() const;
};

class SafeTensors {
 public:
  explicit SafeTensors(const std::string& path);
  ~SafeTensors();
  SafeTensors(const SafeTensors&) = delete;
  SafeTensors& operator=(const SafeTensors&) = delete;

  const TensorInfo& at(const std::string& name) const;  // 没有时抛 Error
  bool has(const std::string& name) const { return map_.count(name) > 0; }
  size_t size() const { return map_.size(); }
  // 读成 fp32（BF16、F16、F32 都行）；形状不符 expect 时抛 Error（expect 为空不查）。
  std::vector<float> f32(const std::string& name, std::vector<int64_t> expect = {}) const;

 private:
  void* base_ = nullptr;
  size_t len_ = 0;
  std::map<std::string, TensorInfo> map_;
};

// npy（只支持小端 f4、i8、i4，C 序）。
struct Npy {
  std::vector<int64_t> shape;
  std::vector<float> f;     // 浮点数据转成 fp32
  std::vector<int64_t> i;   // 整数数据
  int64_t numel() const;
};
Npy load_npy(const std::string& path);

// bf16 → fp32（精确）。
inline float bf16_to_f32(uint16_t h) {
  uint32_t u = (uint32_t)h << 16;
  float f;
  __builtin_memcpy(&f, &u, 4);
  return f;
}

}  // namespace ming
