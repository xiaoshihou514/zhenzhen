# zhenzhen 库参考

`(require zhenzhen)`。`[…]` 里是可省的参数及默认值。凡是关键字参数给 `#f`，都等于不写这个字段。
命令的结果都是 zz 返回的 jsexpr（键为符号的 hasheq），字段以 `docs/设计.md` 第 3 节为准，这里只列常用的。

## 分镜

| 写法 | 说明 |
| --- | --- |
| `(storyboard #:id #:title #:date [#:program #:look #:target #:tolerance #:max-scene-seconds #:voices #:width #:height #:fps #:root] 内容 …)` | 拼出分镜 jsexpr（`version` 固定为 1）。`#:look` 是画面风格 `'flat` 或 `'diorama`（纸模沙盘），写进分镜的 `look` 字段。`#:target` 是目标秒数，`#:tolerance` 是允许偏差的比例（默认 0.1）；`#:voices` 是“角色 → 音色编号”的散列表；`#:root` 写进分镜的 `root` 字段（相对素材路径的根）。内容是素材、`chapter`、画面或它们的列表 |
| `(storyboard->jsexpr 分镜或文件路径)` | 分镜值原样返回；路径则读入 JSON |
| `(storyboard-root 分镜)` | 写这个分镜的 .rkt 所在目录（素材相对路径的默认根）；不知道时为 `#f` |
| `(write-storyboard 分镜 [目的地 (current-output-port)] [#:root #f])` | 写出 JSON（缩进 2）。目的地是文件路径或输出端口。`#:root #t` 把素材根目录的绝对路径写进文件，文件不放在 .rkt 旁边时用 |
| `(storyboard-main 分镜 [#:args 命令行参数])` | 命令行：不写子命令时输出 JSON；子命令 `json 文件`、`validate`、`check-speech`、`preview 编号… [--out 目录] [--full]`、`render 目录 [--draft] [--backend b] [--stop-after s] [--sources-dir d]`、`evidence [--sources-dir d]`、`sheet 出片目录 [--scenes s01,s05]`。zz 报错时把问题写到标准错误，退出码 1 |

## 画面、句子、步、章节

| 写法 | 说明 |
| --- | --- |
| `(scene 模板名 关键字 … 句子与步 …)` | 通用画面。选项：`#:id #:steps #:motion #:transition #:min-seconds #:priority #:item #:reserve #:data`；其余关键字是 data 字段（`-` 变 `_`），与 `#:data` 散列表合并，关键字优先 |
| `opening` `front-page` `teasers` `anchor` `segment` `story` `figures` `chart` `timeline` `voices` `brief-list` `commentary` `outro` `quote-card` `map-card` `chapter-card` `sources-card` | 各模板的快捷写法，等于 `(scene '模板名 …)`；后四个对应 `quote`、`map`、`chapter`、`sources`。`segment`（段落转场）没有配音，不写 `say` 也不必写 `#:min-seconds` |
| `(say 文字 [#:voice 'anchor #:speech #f #:refs '() #:pause #f #:step #f])` | 一句配音。`#:refs` 可以是一个编号或编号列表；`#:pause` 是这一句说完到下一句开口的秒数（不写时按上下文自动定，见 docs/设计.md 第 5 节） |
| `(step [n])` | 之后的句子进入下一步，或第 n 步 |
| `(chapter 标题)` | 章节从下一个画面开始 |
| `(obj #:键 值 …)` | 嵌套对象（数组字段的一项） |
| `(scene? x)` `(scene-template s)` `(scene-data s)` `(scene-steps s)` `(scene-assets s)` | 画面值的内容 |

编号：画面不写 `#:id` 时按在分镜里的顺序编为 s01、s02……（第 100 个起是 s100）。
步数：不写 `#:steps` 时取句子与 `(step)` 用到的最大步号；只有一步时不写进 JSON。

## 素材

| 写法 | 说明 |
| --- | --- |
| `(image 编号 文件 [#:credit #:url #:width #:height])` | 图片。文件可以是 `find-images` 结果的 `images` 里的一项 |
| `(map-asset 编号 [#:view #:highlight #:pins])` | 地图：只能用经人确认的视野（配置 `maps.approved`）；现在一个都没有，map 模板停用 |
| `(chart-asset 编号 [#:type #:title #:unit #:source #:points])` | 手写的图表素材；一般用 `make-chart` |
| `(result->asset make-chart的结果)` | 图表素材值 |
| `(asset 编号 散列表)` | 通用素材 |
| `(asset? x)` `(asset-id a)` `(asset-json a)` | 素材值的内容 |
| `(->jsexpr 值)` | 按分镜的规则把 Racket 值转成 jsexpr（符号变字符串、素材值变编号、分数变小数） |

素材值可以直接写进画面的素材字段，分镜会自动收进 `assets`；也可以把素材放进 `storyboard` 的内容里，
画面里写编号符号。同一编号两份内容不同时报错。

## 调用 zz

每个函数都接受 `#:raise? #t`：结果的 `ok` 不为真时抛 `exn:fail:zhenzhen`（字段 `command`、`problems`、
`result`）；给 `#f` 时直接返回结果。zz 的进度日志原样转到 `(current-error-port)`。

| 函数 | zz 命令 | 常用结果字段 |
| --- | --- | --- |
| `(zz 命令 [请求 (hasheq)])` | 任意 | 完整结果 |
| `(catalog [#:format 'json #:include-disabled #f])` | `catalog` | `templates` 或 `markdown` |
| `(catalog-markdown [#:include-disabled #f])` | `catalog` | 直接返回 Markdown 字符串 |
| `(tool-schema [工具名])` | `schema` | `tools: [{name, description, parameters}]` |
| `(validate 分镜 [#:root #:max-scene-seconds])` | `validate` | `scenes`、`lines`、`estimated_seconds`、`warnings`、`hints`（质量提示，代码见 SKILL.md）、`metrics`（节奏指标与 `targets`） |
| `(check-speech 文字 [#:voice 'anchor])` | `check-speech` | `passed`、`seconds`、`speech`、`problems`、`warnings`（有问题时 `ok` 仍为真） |
| `(check-lines 分镜)` | 逐句 `check-speech` | 列表，每项另带 `scene`、`line`（从 1 数）、`text`；有 `#:speech` 的句子查配音文字 |
| `(reading 文字)` | `reading` | `speech`（配音文字） |
| `(numbers 文字)` | `numbers` | `numbers: [{text, value, kind, precision, approx}]` |
| `(locate 地名)` | `locate` | `id`、`name`、`country`；查不到时报错并列出相近的 |
| `(find-images 网址 [#:dir #:media #:date "2026-12-16" #:max])` | `find-images` | `images: [{file, url, page, width, height, source_width, source_height, caption, caption_from, small, warnings, merged, credit, …}]`：大图在前；`caption` 是说明文字（看不到图时按它挑图，没有时不出现）；`small` 为真的原图宽不到 800 像素，画面上发虚，能换就换；同一张图的不同尺寸与别的原文里转载的同一张已合并（`merged`），不要当两张用。另有 `deduplicated`、`notes`（没用上的图与原因）；`#:date` 是文章日期，正文里没有说明的图只取日期相差三天以内的 |
| `(make-chart #:type #:title #:source #:points [#:unit #:sources #:sources-dir])` | `make-chart` | `id`、`asset`、`checks` |
| `(preview 画面值或编号 [#:storyboard #:assets #:out #:steps #:full #:root #:date #:title #:program #:look])` | `preview` | `images`（每步一张 PNG）、`overflow`、`overflowed` |
| `(speak 文字 [#:voice 'anchor #:speech #:speed #:backend])` | `speak` | `file`、`duration`、`speech`、`host`、`cached` |
| `(health [#:backend #:voice #:text])` | `health` | `backend`、`host`、`model`、`device`、`seconds` |
| `(import-speech 各项)` | `import-speech` | `imported`、`warnings`（函数后端会自动调用，一般用不着） |
| `(render 分镜 #:out 目录 [#:draft #:backend #:sources #:sources-dir #:stop-after #:root])` | `render` | `video`、`srt`、`cover`、`chapters`、`duration`、`check`、`warnings`、`hints`、`metrics`（按实际时间线） |
| `(sheet 出片目录 [#:scenes '(编号 …) #:columns 5 #:dest 目录])` | `sheet` | `pages`（联络表各页 PNG：每个画面每一步一格，标画面编号、时间码、模板；一页最多 30 格）、`cells` |
| `(check-video 成片 [#:storyboard #:srt #:timeline #:draft #:silent #:root])` | `check` | `passed`、`items: [{name, passed, detail}]` |
| `(evidence [#:items #:storyboard #:related #:k #:refs #:sources #:sources-dir #:root])` | `evidence` | `results: [{verdict, reason, where, suggestion?, …}]`、`mismatch`、`unknown`，或 `passages`；`suggestion` 是原文换算到你的单位后的写法（“360万千瓦”），照它改 |

说明：

- **分镜参数**可以是分镜值（直接放进请求，`root` 默认是写分镜的 .rkt 所在目录，其次当前目录）或分镜
  文件路径（相对路径按文件所在目录解析）。`#:root` 可以覆盖。
- **`preview`**：给画面值时预览它（素材来自它引用的素材值与 `#:assets`）；给编号时要带 `#:storyboard`。
  步数默认与画面相同；默认出 960×540，`#:full #t` 出 1920×1080；不写 `#:out` 时图片放在缓存目录。
- **`#:backend`**（`speak`、`health`、`render`）：
  - `'local`（默认）：在运行 zz 的机器上起配音工作进程（远程机器上是处理器，一分钟的片子配音约一两分钟）；
  - `'draft`：草稿配音；`render #:draft #t` 时默认就是它；
  - 命令（字符串列表）：zz 起这条命令，它要讲配音工作进程的协议。到实验室 GPU 配音就用现成的例子：
    `#:backend (list "$ZZ_ROOT/examples/speech-ssh.sh" "主机甲" "主机乙")`（`$ZZ_ROOT` 由 zz 展开为仓库根）（按先后试这些主机，选空闲的卡）；
  - 函数 `(λ (请求) …)`：自己合成。请求是散列表：`'id`、`'text`（配音文字，可能带拼音标注 `[行](hang2)`）、
    `'plain`（去掉标注）、`'voice`（音色）、`'role`（角色）、`'speed`、`'seed`。返回音频文件路径、WAV 字节，
    或 `(hasheq 'file 路径 'chars 逐字时间戳)`。zz 列出缺的句子 → 绑定逐句调函数 → 交回 zz 校验、进缓存 →
    再接着出片，全是自动的。换了别的模型时，同时把配置 `speech.model` 改成那个模型的名字（缓存按它分开存）：
    ```racket
    (parameterize ([current-zz-config (hash 'speech (hash 'model "我的模型"))])
      (render sb #:out "out/x" #:backend 我的配音函数))
    ```
- **`#:stop-after`**：`'speech` 或 `'frames`，做到这一步就停（之后原样重跑会接着做）。
- **出处原文**：`#:sources` 是“编号 → 原文”的散列表，或 `#:sources-dir` 目录下的 `<编号>.txt`。
- **检查项**（`evidence #:items`）：`(obj #:kind 'sentence #:text "…" #:refs '(A05))`、
  `(obj #:kind 'quote #:text "…" #:refs …)`、`(obj #:kind 'value #:value 1.2e12 #:unit "日元" #:evidence "…" #:refs …)`、
  `(obj #:kind 'snippet #:evidence "…" #:refs …)`。
- **配置覆盖**：`(parameterize ([current-zz-config (hash 'speech (hash 'device "cuda"))]) …)`
  让其中的每个请求都带上 `config`。
- **zz 在哪**：环境变量 `ZZ`，其次 `PATH`，最后是仓库里的 `zig-out/bin/zz`；`(zz-executable)` 返回实际用的路径。

## 生成画面的例子

```racket
;; 快讯：每条一步。
(define (briefs items)
  (brief-list #:title "快讯"
              #:items (for/list ([it items]) (obj #:text (car it) #:place (cadr it)))
    (for/list ([it items] [k (in-naturals 1)])
      (say (caddr it) #:step k #:refs (cadddr it)))))

;; 图表：先核对出处，再放进画面。
(define gdp
  (result->asset
   (make-chart #:type 'bar #:title "各国增速" #:unit "%" #:source "国际货币基金组织"
               #:points (list (obj #:label "日本" #:value 1.1 #:source 'B02 #:evidence "日本增长1.1%")
                              (obj #:label "韩国" #:value 2.0 #:source 'B02 #:evidence "韩国为2.0%"))
               #:sources-dir "work/x/sources")))
(chart #:chart gdp
  (say "日本今年的增速预计为1.1%。" #:refs 'B02)
  (step)
  (say "韩国为2%。" #:refs 'B02))
```
