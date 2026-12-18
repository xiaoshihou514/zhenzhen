// 分词与提示的测试向量（规格 2.2、2.4 节）。用法：test_text 分词器目录
#include <cstdio>
#include <string>
#include <vector>
#include "../src/common.h"
#include "../src/json.h"
#include "../src/text.h"
#include "../src/tokenizer.h"
using namespace ming;
static int bad = 0;
static void expect(const char* what, const std::vector<int>& got, const std::vector<int>& want) {
  if (got == want) { printf("通过：%s\n", what); return; }
  bad++;
  printf("失败：%s\n  得到：", what);
  for (int x : got) printf("%d,", x);
  printf("\n  应为：");
  for (int x : want) printf("%d,", x);
  printf("\n");
}
int main(int argc, char** argv) {
  if (argc < 2) { fprintf(stderr, "用法：test_text 分词器目录\n"); return 2; }
  Tokenizer t(argv[1]);
  expect("短句", t.encode_plain("今天的新闻就到这里。"), {106560, 100014, 80158, 109987, 1773});
  expect("新闻句", t.encode_plain("日本政府今天公布医疗费分担方案，七十至七十四岁老人的自付比例将从两成提高到三成。"),
         {101059, 99563, 100644, 101274, 100182, 80268, 17177, 99693, 100389, 3837, 110473, 56137, 99612, 100977, 92015, 102032, 9370, 35926, 45900, 102136, 44063, 45181, 77540, 12857, 100627, 26939, 44991, 12857, 1773});
  expect("数字", t.encode_plain("GDP增长5.3%，约3成企业营收超过1200万元。"), {38, 10298, 100023, 20, 13, 18, 69982, 94237, 18, 12857, 99304, 106462, 100381, 16, 17, 15, 15, 91455, 1773});
  expect("英文", t.encode_plain("iPhone 17 Pro Max售价1299美元"), {44740, 220, 16, 22, 1298, 7487, 107249, 16, 17, 24, 24, 101237});
  expect("符号", t.encode_plain("气温-5℃到8℃"), {106447, 12, 20, 144105, 26939, 23, 144105});
  expect("电话", t.encode_plain("010-12345678"), {15, 16, 15, 12, 16, 17, 18, 19, 20, 21, 22, 23});
  expect("C++", t.encode_plain("C++ 与 C#"), {34, 1027, 220, 57218, 356, 2});
  expect("空白", t.encode_plain("  你好，  世界 "), {220, 220, 108386, 3837, 220, 220, 99489, 220});
  expect("AI", t.encode_plain("AI"), {15469});
  expect("hello", t.encode_plain("hello, world!"), {14990, 11, 1879, 0});
  expect("系统前缀", t.encode("<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n"), {151644, 8948, 198, 2610, 525, 264, 10950, 17847, 13, 151645, 198});
  expect("正文前缀", t.encode(" Text input:\n"), {2918, 1946, 510});
  PromptBuilder pb(t);
  auto ins = t.encode_plain(PromptBuilder::instruction("灵心恬_中性"));
  expect("音色说明", ins, {4913, 16736, 23735, 788, 61753, 32044, 17992, 788, 220, 16, 11, 330, 104283, 17340, 788, 330, 64476, 62, 16, 497, 330,
114413, 788, 845, 11, 330, 104040, 788, 845, 11, 330, 72881, 94299, 788, 845, 11, 330, 74046, 64952, 788, 845, 11, 330,
78685, 32757, 788, 845, 11, 330, 104934, 788, 845, 11, 330, 33, 20637, 788, 5212, 37525, 788, 845, 11, 330, 44, 1386, 788,
845, 11, 330, 56324, 788, 845, 11, 330, 12594, 788, 845, 11, 330, 30360, 788, 845, 11, 330, 18966, 49, 788, 845, 2137, 330,
3298, 788, 330, 99677, 63109, 118252, 62, 15946, 33071, 9207, 13989});
  auto full = pb.build(clean_text("今天的新闻就到这里。"), "灵心恬_中性");
  printf("提示长度 %zu（应为 139）\n", full.size());
  if (full.size() != 139) bad++;
  if (argc >= 3) {  // 与参考数据的 input_ids 比较（tokens.json）
    for (int k = 2; k + 1 < argc; k += 2) {
      Json j = parse_json(std::string(argv[k + 1]));
      std::vector<int> want;
      for (auto& x : j.arr) want.push_back((int)x.i);
      expect(argv[k], pb.build(clean_text(argv[k]), "灵心恬_中性"), want);
    }
  }
  printf("清理：%s|%s|%s|%s\n", clean_text("  你好， 世界，").c_str(), clean_text("hello world").c_str(), clean_text("好").c_str(), clean_text("好！").c_str());
  auto seg = split_long("报道说，反对党批评称，物价持续上涨、老年人的生活负担已经很重；政府“不应在这个时候”增加他们的开支——这项调整将于明年四月起实施，涉及约三千五百万人。这是第二句很长很长的话，用来凑够八十个字以上的长度，看看切段的结果。", 80, 40);
  for (auto& s : seg) printf("段：%s（%zu 字）\n", s.c_str(), count_chars(s));
  Homophones h;
  h.table["hang2"] = "航";
  Json subs = Json::array();
  printf("标注：%s %s\n", h.apply("银[行](hang2)与[重庆](chong2 qing4)", subs).c_str(), subs.dump().c_str());
  printf(bad ? "共 %d 项失败\n" : "全部通过\n", bad);
  return bad ? 1 : 0;
}
