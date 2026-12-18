"""生成 homophones.json：带调拼音音节 → 一个读音唯一的常用字。

Ming 只收文字，不认拼音标注 `[行](hang2)`；服务把标注换成同音字（只改送去合成的文字，字幕不变）。
挑字的规矩：一级常用字（GB 2312 一级字库的 3755 字）里只有这一个读音的（pypinyin 的多音字表里只有一项），
在 jieba 词频表里单字出现得最多的那个。没有这样的字的音节（例如 cang2 只有“藏”，ying4 常用的都是多音字）
不收：服务遇到时去掉标注、留原字，并在回复里注明。

用法（要 pypinyin 与 jieba，Kokoro 工作进程的环境里都有）：
  $ZZ_TTS_HOME/venv/bin/python worker/ming/make_homophones.py > worker/ming/homophones.json
"""

import json
import sys

import jieba
from pypinyin import Style, pinyin
from pypinyin.pinyin_dict import pinyin_dict


def level1(c):
    """GB 2312 一级汉字（区位 16～55 区）。"""
    try:
        b = c.encode("gb2312")
    except UnicodeEncodeError:
        return False
    return len(b) == 2 and 0xB0 <= b[0] <= 0xD7


def main():
    jieba.setLogLevel(60)
    jieba.initialize()
    freq = jieba.dt.FREQ
    best = {}
    for cp in pinyin_dict:
        c = chr(cp)
        if not level1(c):
            continue
        reads = set(pinyin(c, style=Style.TONE3, heteronym=True, neutral_tone_with_five=True)[0])
        if len(reads) != 1:
            continue
        syl = reads.pop()
        if not syl[-1:].isdigit():
            continue
        f = freq.get(c, 0)
        if syl not in best or f > best[syl][1]:
            best[syl] = (c, f)
    table = {k: v[0] for k, v in sorted(best.items())}
    json.dump(table, sys.stdout, ensure_ascii=False, indent=0, sort_keys=True)
    sys.stdout.write("\n")
    print(f"{len(table)} 个音节", file=sys.stderr)


if __name__ == "__main__":
    main()
