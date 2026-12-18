---
name: zhenzhen
description: 用真真做新闻视频：用 Racket 的 zhenzhen 库写分镜程序，在远程机器上校验、查播音稿、预览画面、出草稿与成片。凡是要生成、修改或排查真真视频（分镜脚本、画面模板、配音、zz 命令报错）时使用。
---

# 真真：用 Racket 写分镜、出视频

## 真真是什么

真真把一份**分镜脚本**做成成片：配音、画面、合成、字幕、封面、章节与成片检查。核心是命令行程序
`zz`（每个命令都是 JSON 进、JSON 出）。你的工作是写一个 Racket 程序：用 `zhenzhen` 库描述片子，
再用同一个库调用 `zz` 校验、预览、出片。

- 字段、字数上限、步数、最短秒数等规则**全在 zz 的模板目录里**，Racket 只负责把分镜拼出来。
  不要凭记忆写字段，先看目录；有错 `validate` 会逐条告诉你。
- 本机内存与处理器不够：编译、预览、配音、出片都在**远程机器**上做。本机只编辑文件，用
  `scripts/remote` 同步与运行。
- 完整的函数说明见同目录的 [reference.md](reference.md)；例子是 `examples/minute.rkt`（与手写的
  `examples/minute.json` 一一对应，两份对照着看最快）。

## 开工前

```sh
scripts/remote build                      # 远程编译 zz（zz 源码变了才需要）
scripts/remote sh 'racket -l zhenzhen/catalog'     # 模板目录：每个模板的字段、上限、步数
```

库已用 `raco pkg install --auto --link racket/zhenzhen` 装在远程（只需装一次）。库的源码改了要重新编译：
`scripts/remote run` 每次运行前会自动 `raco make`；用 `scripts/remote sh` 直接跑时先 `raco make racket/zhenzhen/main.rkt`，
否则会报 `instantiate-linklet: mismatch`。
提示 `collection not found` 时重装一次；或不装，直接按相对路径引用：
`(require (file "/…/repo/racket/zhenzhen/main.rkt"))`、`(require "../../racket/zhenzhen/main.rkt")`。

## 工作流程

程序放在仓库的 `work/<片名>/<片名>.rkt`，配图放在同一目录下（相对路径按 .rkt 所在目录解析）。
程序末尾写 `(module+ main (storyboard-main sb))`，它就有了下面这些子命令。`scripts/remote run`
先同步再在远程仓库根目录运行，所以输出目录写 `out/…`（**不要**写进 `work/`：每次同步都会删掉远程多出来的文件，
`out/` 不受影响）。

1. **校验**，直到通过：
   `scripts/remote run work/x/x.rkt validate`
   结果里的 `estimated_seconds` 要落在目标时长内；`warnings` 也要看。通过以后再看 `hints`（带代码的质量提示，
   见下面“质量提示”）与 `metrics`（按估计时长算的节奏指标，`targets` 里写着哪项没达到）。
2. **逐句查播音稿**：`scripts/remote run work/x/x.rkt check-speech`
   列出读不出来的符号、太长的句子、一句里太多数字、多音字等；改到没有“问题”，“提醒”酌情处理。
3. **查出处**（有原文时）：`scripts/remote run work/x/x.rkt evidence --sources-dir work/x/sources`
   原文按编号放成 `<编号>.txt`；`mismatch` 必须为 0，`unknown` 逐条看原因。
4. **预览几个画面**（文字多的、图表、第一次用的模板）：
   `scripts/remote run work/x/x.rkt preview s03 s07 --out out/x/preview`
   再 `scripts/remote fetch repo/out/x/preview /tmp/x-preview` 取回 PNG 亲眼看。`overflowed` 为真就删短文字。
5. **草稿出片**（草稿配音、640×360，几十秒）：`scripts/remote run work/x/x.rkt render out/x --draft --sources-dir work/x/sources`
   带上原文时 render 先查出处，有对不上的（`mismatch`）就停在“出处检查”，不出片。
   看结果里的 `check` 与 `warnings`（删减的画面、无法判断的出处、文字溢出都在这里）；`hints`、`metrics` 这时是按
   实际时间线算的。
   再出**联络表**亲眼看一遍：`scripts/remote run work/x/x.rkt sheet out/x`，结果的 `pages` 是几页 PNG
   （每个画面每一步一格，标着画面编号、时间码与模板），`scripts/remote fetch` 取回来看；只看几个画面加
   `--scenes s03,s07`。
   草稿配音是静音时 render 会跳过静音与响度两项；单独用 `check-video` 查时要加 `#:silent #t`。
6. **正式出片**（默认在远程机器上用处理器配音；要用实验室 GPU 等别处配音，见 reference.md 的 `#:backend`）：
   `scripts/remote run work/x/x.rkt render out/x --sources-dir work/x/sources`
   取回：`scripts/remote fetch repo/out/x/x.mp4 ~/Videos/`（另有 `.srt`、`.jpg`、`.chapters.txt`）。

改了分镜就从第 1 步重来；`render` 只重做变了的部分（配音、画面、片段都有缓存）。

## 分镜语言

```racket
#lang racket/base
(require zhenzhen)

(define harbour (image 'img-a05 "images/a05.jpg" #:credit "日本经济新闻"))

(define sb
  (storyboard #:id "briefing-2026-12-16" #:title "東亞視界 · 晨间简报" #:date "2026-12-16"
              #:program "晨间简报" #:target 600 #:tolerance 0.1 #:max-scene-seconds 15
    (chapter "片头")
    (opening #:program "晨间简报"
      (say "各位观众好，这里是东亚视界晨间简报。")
      (say "本节目由人工智能生成。"))
    (chapter "要闻")
    (story #:title "日本拟提高七旬老人自付比例" #:place "东京" #:image harbour
      (say "日本政府15日公布医疗费分担方案。" #:refs '(A05))
      (step)
      (say "70至74岁老人的自付比例将提高到2成。" #:refs '(A05)))
    ;; ……
    (outro #:text "感谢收看" #:notes '("配音与画面由程序合成")
      (say "本节目由人工智能生成，感谢收看。"))))

(module+ main (storyboard-main sb))
```

**分镜** `(storyboard #:id #:title #:date [#:program #:look #:target 秒 #:tolerance 比例 #:max-scene-seconds 秒
#:voices 散列表 #:width #:height #:fps #:root] 内容 …)`。内容是素材、章节标记、画面，或它们的列表。
结果是分镜的 jsexpr（键为符号的 hasheq），可以直接 `hash-ref` 查看。`#:look` 是画面风格：`'flat`（平面）或
`'diorama`（纸模沙盘：桌面上的纸板、立柱、厚卡片，入场是长出与落下）；不写时用配置的默认风格。一期节目用一种
风格，不要逐个画面换；模板与字段两种风格完全相同，只是画法不同。

**画面** `(scene '模板名 关键字 … 句子与步 …)`，或用与模板同名的快捷写法：
`opening` `front-page` `teasers` `anchor` `segment` `story` `figures` `chart` `timeline` `voices` `brief-list`
`commentary` `outro`；与 Racket 或本库重名的四个加了 `-card`：`quote-card`（quote）、`map-card`（map）、
`chapter-card`（chapter；`chapter` 是章节标记）、`sources-card`（sources）。

- 画面选项：`#:id`（默认按顺序 s01、s02……）、`#:steps`（默认取句子用到的最大步号）、`#:motion`（不写时自动轮换）、
  `#:transition`（`'cut` `'dissolve` `'wipe` `'push`，不写时按前后模板自动选）、
  `#:min-seconds`（没有配音的画面必须写；`segment` 这类本来就没有配音的模板除外，用模板自带的最短秒数）、`#:priority`（时长超了先删数字大的）、`#:item`（同一条稿件的
  几个画面写同一个值）、`#:reserve #t`（候补，时长不够时才用）、`#:data 散列表`。
- **其余关键字都是模板的 data 字段**：`#:title "…"` 写成 `"title": "…"`，`#:foo-bar` 写成 `"foo_bar"`。
- 对象数组用 `obj`：`#:items (list (obj #:text "…" #:place "首尔") (obj #:text "…"))`；
  文字数组直接写列表：`#:notes '("…" "…")`。
- 素材字段（`#:image` `#:page` `#:chart` 等）写素材值或素材编号符号；写素材值时分镜自动收进 `assets`。

**句子** `(say 显示文字 [#:voice 'anchor #:speech 配音文字 #:refs '(编号 …) #:pause 秒 #:step n])`。
角色有 `anchor`（主持）、`narrator`（旁白）、`quote`（引语）。停顿由真真按上下文自动定（句末标点、句长、
换画面、换条目、换章节、引语前后），一般不用写 `#:pause`；写了就是这一句说完到下一句开口的秒数。
片头曲、转场音效、铺底与片尾曲由真真按画面自动配，分镜里不用写。

**步** `(step)`：之后的句子进入下一步；`(step n)` 或 `say` 的 `#:step n`：进入第 n 步。第一句在第 1 步，
步号不能往回走，每一步都要有一句切进去（`(step)` 后面一定要跟 `say`）。几步、每步显示什么由模板决定
（例如逐项出现的模板第 k 步显示前几项），看目录。

**章节** `(chapter "要闻")`：从下一个画面开始一章。

**素材**：`(image 编号 文件 #:credit 媒体名)`（文件也可以是 `find-images` 结果里的一项）；图表先
`(make-chart …)` 当场核对出处，再 `(result->asset 结果)` 得到素材值；`map-asset` 留给地图启用以后。

**写法约定**：关键字参数给 `#f` 等于不写；符号变字符串；列表会摊平，`#f` 与 `(void)` 会被跳过，
所以可以用 `for/list`、`when`、`and` 生成画面与句子。

**画面上的文字**：模板自己排版（数字与单位不拆行、末行不只剩一个字、放不下先缩字号），不要为了排版手工加
空格或换行。几个常用的写法：

- 段落开头（简报的“要闻”“快讯”“国际视野”等）用 `(segment #:name "要闻" #:headlines '("…" "…"))`：
  2～3 秒的转场，不写 `say`、不必写 `#:min-seconds`；`#:headlines` 可以不写，最多 4 条。
- `anchor` 的 `#:text` 是大字要点（不小于 64 磅），一两句即可；配音超过 15 秒时程序按句分步“跟读”。
- `figures` 的 `#:value` 只写“数字 + 单位”（可带“约、近、超过”等），例如 `"约360万千瓦"`、`"3000至3500公里"`；
  程序拆成数字与单位排版。
- `sources-card` 的条目可以加 `#:note`（外文标题的中文说明）；本报的稿件会自动合并成一行；条目多时
  用 `#:steps` 分页（每页约 7 条、最多 14 条）。
- `story` 的竖幅图自动改成左图右文；下三分之一字幕条在 6 秒后自动收成地点小标签。

## 硬规则

zz 会检查其中大部分，但写的时候就要做到：

1. **片头片尾**（J7）：第一个画面是 `opening`，最后一个是 `outro`，两者的配音里各有一句说明
   “本节目由人工智能生成”。画面上的提示文字由程序加，不用写。
2. **时长**（J1）：简报 9 到 11 分钟（`#:target 600 #:tolerance 0.1`），深度报告 18 到 22 分钟
   （`#:target 1200 #:tolerance 0.1`）。
3. **画面节奏**（J5）：每一步的配音不超过 `#:max-scene-seconds`（简报 15 秒，深度报告 20 秒）；
   超了就加 `(step)` 拆步，或换一个画面。同一张图片全片最多用两次。
4. **显示文字与配音文字**：`say` 的文字是字幕，按出版规范写，数字一律用阿拉伯数字（“15日”“70至74岁”
   “1.2万亿日元”）；配音文字由读法处理自动生成，`#:speech` 只在读错时才写。画面上的数据字段同样写阿拉伯数字。
5. **没有链接**：字幕和画面文字里不出现网址；图片署名、图表来源写媒体或机构名。
6. **出处**：含事实（数字、日期、人名、引语）的句子带 `#:refs`；数字卡、引语卡、大事记、各方说法的
   条目带 `#:evidence`（原文里逐字出现的片段）。事实只能来自当期报纸和读过的原文（J8）。
7. **地图停用**：`map` 模板在与标准地图人工比对之前停用；没有配图时用 `anchor`、`figures` 等文字卡。
8. **新闻与评论分开**（J6）：评论只在简报的“本报评论”一段用 `commentary`，只转述本报评论的论点；
   深度报告不加评论。
9. **称谓与立场**（J9）：与报纸相同，例如“中国台湾”“中国香港”“朝鲜”；不用人设口吻。
10. 译成中文的引语，`quote-card` 写 `#:translated #t`。

## 播音稿写法（I7）

写给耳朵听，不是给眼睛看：

- **听得懂**：口语化但不用口语词；一句一个意思，长定语拆开；避免同音歧义（如“期中”与“期终”）；
  不用括号、注释，不说“上述”“如下”“见下图”。
- **来源先说**：先说谁表示，再说内容；同一来源只交代一次。
- **人名先说职务**：“日本首相高市早苗表示”；外国人名、地名用新华社译名；能用中文名称的，不用外文缩写。
- **数字**：能约则约，大数用“万”“亿”，一句不超过两个数字；日期写“15日”，国外的事加“当地时间”。
- **结构**：主持人导语一两句，正文按倒金字塔，最重要的先说；串词承上启下，不重复导语。
- 一句话在 40 字以内要有停顿；不要照读报纸原文，按听的习惯重写。

## 质量提示（hints）

`validate` 与 `render` 的 `hints` 每条是 `{code, scene, where, message}`：不算错误（`ok` 照样为真），但都是看片时
扎眼的地方，`message` 里写了改法。`where` 与问题清单一样从 0 数。

| 代码 | 意思 | 怎么改 |
| --- | --- | --- |
| `figure-is-date` | 数字卡的值只是日期、年份（“2027年度”“18日”），或不含数字（“哈吉、乌吉”） | 数字卡只放数量；日期写进 `label` 或改用 `timeline`，文字要点改用 `anchor`、`voices` |
| `timeline-short` | 大事记不到 3 条 | 补足条目，或并进别的画面 |
| `voices-single` | 各方说法只有 1 栏 | 至少写两方；只有一方时用 `quote-card` |
| `image-repeat-60s` | 同一张图 60 秒内又出现（隔着别的画面也算） | 换一张图，或改用地图、图表、文字卡 |
| `image-small` | 图宽不到 800 像素，铺满画面会发虚 | `find-images` 的结果里挑宽的 |
| `anchor-empty` | 主持卡只有段落标签、没有文字 | 写上要点 `#:text`，或去掉这张卡 |
| `anchor-repeat` | 相继几张主持卡的文字一样（例如结尾连放三张片名） | 合并成一张，或写成不同的要点 |
| `template-run` | 同一模板连着 4 个画面以上 | 中间换用照片、地图、图表或别的版式 |
| `static-card` | 文字卡某一步超过 12 秒不变 | 多分几步（`(step)`，每步出一项），或换成照片等画面 |
| `lower-third-label` | 屏幕标题与段落标签相同（例如冷开场标题写“开篇”） | 字幕条写这条新闻的要点；冷开场写钩子句或片名 |

`metrics` 的 `targets` 是节目的目标（简报：非文字画面占比 ≥ 45%、每条稿件都有照片或地图、连续文字卡不超过 60 秒、
静止的文字卡不超过 5%；深度报告：≥ 35%、至少 12 张不同的照片、不超过 90 秒、不超过 10%；两者都不能 60 秒内重复用图）。
没达到的，多用照片、图表（`make-chart`），把长的文字卡拆步。

## 读问题清单

zz 的问题都是“位置：说明”，例如 `scenes[2].lines[1].step：画面只有 2 步，这里写了第 3 步`。
**`scenes[i]`、`lines[j]` 从 0 数**：`scenes[2]` 是第 3 个画面（默认编号 s03），`lines[1]` 是它的第 2 句。
说明里常带编号与可用的值，照着改；一次改完全部问题再重新校验。在 Racket 里出错时抛
`exn:fail:zhenzhen`，`(exn:fail:zhenzhen-problems e)` 是问题列表；任何函数加 `#:raise? #f` 改为直接返回结果。

## 排错

| 现象 | 处理 |
| --- | --- |
| `找不到 zz` | `scripts/remote build`；或用环境变量 `ZZ` 指定 zz 的路径 |
| `collection not found … zhenzhen` | 远程 `raco pkg install --auto --link racket/zhenzhen`，或按相对路径 require |
| `素材文件不存在` | 相对路径按 .rkt 所在目录解析；文件放错地方或没同步上去（`work/` 会同步，`out/` 不会） |
| `第 k 步没有哪一句切进去` | 某个 `(step)` 后面没有句子，或 `#:steps` 写多了 |
| `模板 … 应为 n 步` | 步数受模板限制（例如逐项出现的模板最多等于条目数），看目录 |
| `第 k 步约 x 秒，超过 15 秒的上限` | 拆步或换画面（J5） |
| 预览 `overflowed` 为真、出片 `warnings` 里有溢出 | 文字放不下，模板已缩到最小字号；删短文字 |
| `zz render 没有通过 … 停在：出处检查` | 问题里列出了对不上的句子或条目与原文里的数字，改稿后重跑 |
| `zz render 没有通过 … 停在：配音` | 配音没有做完（工作进程起不来、命令里的主机都不可用等，原因在问题清单与 `work/speech.log` 里）：分镜、已合成的配音与画面都已保留，原样重跑只补缺的；先用 `(health)` 看配音是否正常 |
| `还有 n 句等调用方配音（external 后端）` | 用了 `'external` 却没给函数：改成 `#:backend 你的函数`，绑定会自动合成、交回、重跑 |
| `没有返回 JSON 结果（退出码 2）` | zz 的用法错误或崩溃，看后面附的标准错误 |
| 时长不在目标内 | 增删内容；可删的画面写 `#:priority`，备用画面写 `#:reserve #t` |
| `同一张图片全片最多用两次` | 换图，或改用文字卡 |
