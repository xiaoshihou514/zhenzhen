// 画面模板与合成程序之间的约定（需求第二版 Y2、B8、Z1、R1、B10）。templates.typ 引入这里的 el、meta。
//
// ── 图层（--input layer=…）──
//   base       底图层（不变）：可以缓推缓拉，一页或每步一页。
//   overlay    文字层（不变）：每步一整页，el 不起作用。预览、封面、联络表用这一层。
//   elements   只给 typst query 用：每个 el 记一条 kind 为 "el" 的 <zz-meta>。
//   parts      出 PNG：先每步一页“固定层”（所有 el 都隐藏，只剩没包进 el 的内容，例如报头、日期），再按
//              --input parts=<JSON> 给的 [[步, key], …] 每项一页，页上只显示那一个元素（与固定层）、其余都
//              隐藏，最后每步一页完整的文字层（与 overlay 层相同，供预览、封面与联络表用）。
//              页面都是整幅 1920×1080pt、透明底；元素本身由合成程序从“元素页减去同一步的固定层”得到，
//              位置与大小就是不透明部分的外接框。
//              叠放：固定层在最下面；元素按第一次出现的先后（同一步里按文档顺序）叠在上面，后出现的在上。
//              元素不要与固定层的内容重叠（相减时重叠处会缺一块）。
//
// ── 元数据：一律用标签 <zz-meta>，字段 kind 区分 ──
//   kind "el"       由 el 记下（只在 elements 层）：
//     key    元素在这个画面里的名字。同一个 key 在几步里出现就是同一个元素（内容、位置必须相同）：从第一次
//            出现的那一步入场，最后一次出现之后的那一步开头退场。内容或位置变了要换 key。
//     step   这一页是第几步（从 1 起）。
//     anim   入场：up（上移 24px 淡入）、fade（淡入）、wipe（从左擦入）、scale（由 0.94 放大淡入）、
//            rise（自下而上露出，柱子长出来）、drop（从上方 56px 落下、轻轻一弹，前段淡入）、none（直接出现）。
//            rise、drop 是纸模沙盘风格用的；带影子的卡片把影子做成单独的元素（fade、delay 0.2），写在卡片之前。
//     delay  在本步的默认错开之外再晚多少秒（同一步的元素按出现顺序自动相隔 0.08 秒）。
//     at     不按步、按时间入场：画面开头之后多少秒（例如下三分之一字幕条 0.3）；none 表示按步。
//     until  画面开头之后多少秒退场（例如字幕条 6 秒后收起）；none 表示按步退场。
//     exit   退场：fade（0.2 秒淡出）或 none。
//   kind "overflow" 文字放不下被截断（fit 记，所有层都有）：field。
//   kind "text"     每个文字框的版式（R1，fit 记）：field、lines（行数）、last（末行字数，量不出时为 none）、
//                   broken（数字与单位被拆开）、truncated（截断）、fill（文字占框面积的比例）、size（字号，磅）。
//   kind "camera"   底图层建议的运镜终点（B10 头版焦点等，只在 base 层）：cx、cy（画面中心，0～1，按整页算）、
//                   z（放大倍数，≥ 1）。合成程序据此缓推，不写就按 motion。
//
// ── 另外两个入口（templates.typ 里的 subtitles、cover）──
//   subtitles(s)    烧进画面的字幕（Z1）：s.cues 是字符串数组，每条一页，整幅透明底，字幕画在底部的字幕带里。
//   cover(s)        封面（B9）：一页 1920×1080，本期片名最醒目；s 有 title、program、brand、date_label、
//                   icon、ai_label，以及可选的 image（与画面数据里的图片值同格式）。
//   打开字幕时 ctx.subtitles 为真：模板底部要给字幕带让出位置（画面底边往上 150pt 以内不放文字）。

#let zz-layer = sys.inputs.at("layer", default: "overlay")
#let zz-only = state("zz-only", none)

// 记一条元数据（所有层都记；合成程序按层取需要的）。
#let meta(kind, ..fields) = [#metadata((kind: kind, ..fields.named())) <zz-meta>]

// 包住一个要单独入场的元素。key 在画面内唯一（同一元素跨步出现时 key 相同）。
#let el(key, body, anim: "up", delay: 0, at: none, until: none, exit: "fade") = {
  if zz-layer == "elements" {
    context meta("el", key: key, step: here().page(), anim: anim, delay: delay, at: at, until: until, exit: exit)
    body
  } else if zz-layer == "parts" {
    context if zz-only.get() == key or zz-only.get() == "*" { body } else { hide(body) }
  } else {
    body
  }
}

// parts 层的页序：先每步一页固定层，再每个元素一页，最后每步一页完整的文字层。overlay(k) 排出第 k 步。
#let zz-parts(steps, overlay) = {
  let parts = json(bytes(sys.inputs.at("parts", default: "[]")))
  for k in range(1, steps + 1) {
    if k > 1 { pagebreak() }
    zz-only.update(none)
    overlay(k)
  }
  for p in parts {
    pagebreak()
    zz-only.update(p.at(1))
    overlay(p.at(0))
  }
  for k in range(1, steps + 1) {
    pagebreak()
    zz-only.update("*")
    overlay(k)
  }
}
