#include "files.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstring>
#include <fstream>
#include <sstream>

#include "common.h"
#include "json.h"

namespace ming {

std::string read_file(const std::string& path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw Error(fmt("读不了文件：%s", path.c_str()));
  std::ostringstream ss;
  ss << f.rdbuf();
  return ss.str();
}

int64_t TensorInfo::numel() const {
  int64_t n = 1;
  for (auto d : shape) n *= d;
  return n;
}

SafeTensors::SafeTensors(const std::string& path) {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) throw Error(fmt("打不开权重文件：%s", path.c_str()));
  struct stat st;
  fstat(fd, &st);
  len_ = (size_t)st.st_size;
  base_ = mmap(nullptr, len_, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (base_ == MAP_FAILED) throw Error(fmt("映射不了权重文件：%s", path.c_str()));
  const uint8_t* p = (const uint8_t*)base_;
  uint64_t hlen;
  memcpy(&hlen, p, 8);
  if (hlen + 8 > len_) throw Error("权重文件头的长度不对");
  Json head = parse_json(std::string_view((const char*)p + 8, hlen));
  const uint8_t* data = p + 8 + hlen;
  for (auto& [name, v] : head.obj) {
    if (name == "__metadata__") continue;
    TensorInfo t;
    t.dtype = v.get("dtype")->s;
    for (auto& d : v.get("shape")->arr) t.shape.push_back(d.i);
    auto& off = v.get("data_offsets")->arr;
    t.data = data + off[0].i;
    t.bytes = (size_t)(off[1].i - off[0].i);
    map_[name] = std::move(t);
  }
}

SafeTensors::~SafeTensors() {
  if (base_ && base_ != MAP_FAILED) munmap(base_, len_);
}

const TensorInfo& SafeTensors::at(const std::string& name) const {
  auto it = map_.find(name);
  if (it == map_.end()) throw Error(fmt("权重里没有张量 %s", name.c_str()));
  return it->second;
}

static std::string shape_str(const std::vector<int64_t>& s) {
  std::string o = "[";
  for (size_t k = 0; k < s.size(); k++) o += (k ? "," : "") + std::to_string(s[k]);
  return o + "]";
}

std::vector<float> SafeTensors::f32(const std::string& name, std::vector<int64_t> expect) const {
  const TensorInfo& t = at(name);
  if (!expect.empty() && expect != t.shape)
    throw Error(fmt("张量 %s 的形状是 %s，应当是 %s", name.c_str(), shape_str(t.shape).c_str(), shape_str(expect).c_str()));
  int64_t n = t.numel();
  std::vector<float> out(n);
  if (t.dtype == "BF16") {
    const uint16_t* s = (const uint16_t*)t.data;
    for (int64_t k = 0; k < n; k++) out[k] = bf16_to_f32(s[k]);
  } else if (t.dtype == "F32") {
    memcpy(out.data(), t.data, n * 4);
  } else {
    throw Error(fmt("张量 %s 的类型 %s 不支持", name.c_str(), t.dtype.c_str()));
  }
  return out;
}

int64_t Npy::numel() const {
  int64_t n = 1;
  for (auto d : shape) n *= d;
  return n;
}

Npy load_npy(const std::string& path) {
  std::string b = read_file(path);
  if (b.size() < 10 || memcmp(b.data(), "\x93NUMPY", 6) != 0) throw Error(fmt("不是 npy 文件：%s", path.c_str()));
  int major = (unsigned char)b[6];
  size_t hl, off;
  if (major == 1) {
    hl = (unsigned char)b[8] | ((unsigned char)b[9] << 8);
    off = 10;
  } else {
    uint32_t v;
    memcpy(&v, b.data() + 8, 4);
    hl = v;
    off = 12;
  }
  std::string h = b.substr(off, hl);
  auto field = [&](const char* key) {
    size_t k = h.find(key);
    if (k == std::string::npos) throw Error(fmt("npy 头里没有 %s：%s", key, path.c_str()));
    return k + strlen(key);
  };
  size_t d = field("'descr':");
  size_t q1 = h.find('\'', d), q2 = h.find('\'', q1 + 1);
  std::string descr = h.substr(q1 + 1, q2 - q1 - 1);
  size_t fo = field("'fortran_order':");
  if (h.compare(h.find_first_not_of(' ', fo), 4, "True") == 0) throw Error("npy 是 Fortran 序，不支持");
  size_t sp = field("'shape':");
  size_t l = h.find('(', sp), r = h.find(')', l);
  Npy n;
  std::string dims = h.substr(l + 1, r - l - 1);
  size_t k = 0;
  while (k < dims.size()) {
    while (k < dims.size() && (dims[k] == ' ' || dims[k] == ',')) k++;
    if (k >= dims.size()) break;
    n.shape.push_back(strtoll(dims.c_str() + k, nullptr, 10));
    while (k < dims.size() && dims[k] != ',') k++;
  }
  const char* data = b.data() + off + hl;
  int64_t cnt = n.numel();
  if (descr == "<f4") {
    n.f.resize(cnt);
    memcpy(n.f.data(), data, cnt * 4);
  } else if (descr == "<f8") {
    n.f.resize(cnt);
    for (int64_t x = 0; x < cnt; x++) { double v; memcpy(&v, data + 8 * x, 8); n.f[x] = (float)v; }
  } else if (descr == "<i8") {
    n.i.resize(cnt);
    memcpy(n.i.data(), data, cnt * 8);
  } else if (descr == "<i4") {
    n.i.resize(cnt);
    for (int64_t x = 0; x < cnt; x++) { int32_t v; memcpy(&v, data + 4 * x, 4); n.i[x] = v; }
  } else if (descr == "|b1" || descr == "|u1") {
    n.i.resize(cnt);
    for (int64_t x = 0; x < cnt; x++) n.i[x] = (unsigned char)data[x];
  } else {
    throw Error(fmt("npy 类型 %s 不支持：%s", descr.c_str(), path.c_str()));
  }
  return n;
}

}  // namespace ming
