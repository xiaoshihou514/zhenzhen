// 真真的画面模板（V2～V5；第二版 B1～B8、Z2～Z6、P4、R1、Y2）。
//
// 每个画面由 Zig 生成一份很短的 scene.typ，读入同目录的 scene.json，再调用这里的 `scene`：
//   --input layer=base     底图层：可以缓推缓拉，一页（或每步一页，见模板目录的 base_per_step）
//   --input layer=overlay  文字层：透明底，每步一页，叠在底图上不动
//   --input layer=elements / parts   逐元素入场用（约定见 lib/elements.typ）
// 页面是 1920pt×1080pt；文字层用 --ppi 72 出 1920×1080，底图层用更高的 ppi 给运镜留余量。
// 稿件文字一律以字符串放进画面，不当作 Typst 标记解析。
//
// 排版规则（第二版）：
//   字体（B5）  拉丁、希腊、西里尔字母用静态的 Noto Serif / Noto Sans，汉字用思源宋体、微软雅黑、霞鹜文楷。
//               西文字体只“覆盖” latin-in-cjk：中西共用的标点（“”‘’—…·）默认回退到中文字体，排成全角；
//               以字母开头的西文片段（连同包着它的引号、书名号 «»）整段改用西文字体，标点排成半角。
//   数字（B1）  “数字＋数级＋单位”（360万千瓦、3000至3500公里、105%）与“12月17日”这样的日期中间插入
//               U+2060（字连接符），不会从中间断开。
//   孤字（B2）  fit 在字号之外再试几种行宽（每次收窄一个字），仍有孤字时降一档字号；balance 为真时再把
//               各行平衡成差不多长。末行字数用“前缀量高”二分得到（行宽内逐词换行，前缀的排法与全文相同）。
//   元数据（R1）每个经 fit、fit-line 排的文字框记一条 meta("text", …)，见 lib/elements.typ。
//   字号（B7）  画面文字不小于 28pt，署名与来源说明不小于 22pt；照片上的文字一律有底色或渐暗。
//   字幕（Z1）  ctx.subtitles 为真时，底边往上 150pt 以内不放文字（floor-y）。
//
// 风格（ctx.look）：flat 是报纸式的平面画法；diorama 是“纸模沙盘”（docs/三维风格/）：底图换成桌面，卡片、
// 数字、柱、节点等做成有厚度的纸板模型（lib/iso.typ）。文字仍排在屏幕平面上，排版、字号与版式检查都不变；
// 跟文字对齐的立体物件画在文字层（固定层或元素），不画在会运镜的底图层上。

#import "lib/elements.typ": el, meta, zz-layer, zz-parts
#import "lib/iso.typ"

#let serif = ((name: "Noto Serif", covers: "latin-in-cjk"), "Source Han Serif")
#let sans = ((name: "Noto Sans", covers: "latin-in-cjk"), "Microsoft YaHei", "Source Han Serif")
#let kai = ((name: "Noto Serif", covers: "latin-in-cjk"), "LXGW WenKai", "Source Han Serif")

#let red = rgb("#a3141c")
#let paper = rgb("#f6f1e6")
#let paper-deep = rgb("#ece4d2")
#let ink = rgb("#1d1a17")
#let muted = rgb("#6b6359")
#let faint = rgb("#b9ae9b")

#let W = 1920pt
#let H = 1080pt
// 四周 5% 的安全区。
#let SX = 96pt
#let SY = 54pt

#let opt(d, key, default: none) = if type(d) == dictionary { d.at(key, default: default) } else { default }

// 纸模沙盘风格（diorama）。
#let is3d(ctx) = opt(ctx, "look", default: "flat") == "diorama"

// 打开烧进画面的字幕时，文字不得低于这条线（Z1）。
#let floor-y(ctx) = if opt(ctx, "subtitles", default: false) == true { H - 150pt } else { H - SY }

// ───────────────────────────── 西文与数字（B1、B5）─────────────────────────────

#let letters = "A-Za-z\u{00C0}-\u{024F}\u{0370}-\u{03FF}\u{0400}-\u{04FF}"
// 西文片段：可选的前引号，字母开头，之后是字母、数字、空格与西文标点。
#let western-re = regex("[“‘\"'«(]*[" + letters + "][" + letters + "0-9 ’'.,:;!?&/«»“”‘()…%·+–—-]*")
// 只留字体名（去掉 covers），这样引号、破折号也用西文字体，排成半角。
#let western-fonts(fs) = fs.map(f => if type(f) == dictionary { f.name } else { f })

#let wj = "\u{2060}"
#let units = (
  "万千瓦时", "亿千瓦时", "兆瓦时", "千瓦时", "万千瓦", "千瓦", "兆瓦", "吉瓦", "瓦",
  "万立方米", "亿立方米", "立方米", "平方公里", "平方千米", "平方米", "公里", "千米", "厘米", "毫米", "米",
  "万吨", "亿吨", "吨", "公斤", "千克", "克", "桶", "公顷", "亩",
  "人民币", "美元", "欧元", "日元", "韩元", "英镑", "卢布", "卢比", "港元", "澳元", "加元", "新台币", "新元",
  "瑞郎", "林吉特", "泰铢", "印尼盾", "越南盾", "比索", "坚戈", "苏姆", "索莫尼", "索姆", "马纳特", "里亚尔",
  "迪拉姆", "兰特", "雷亚尔", "元",
  "人次", "万人", "人", "户", "辆", "架", "艘", "名", "位", "票", "次", "个月", "个", "座", "家", "所", "项",
  "条", "套", "台", "部", "件", "只", "头", "枚", "篇", "份", "场", "起", "例", "倍", "股",
  "小时", "分钟", "秒钟", "秒", "天", "周", "年代", "年度", "年", "月", "日", "时", "岁", "度",
  "%", "‰", "℃", "°C", "kWh", "MWh", "GWh", "TWh", "kW", "MW", "GW", "km²", "km", "m³", "bcm",
  "кВт·ч", "кВт", "МВт", "ГВт",
).join("|")
#let num = "\\d[\\d,.]*"
#let mag = "(?:万亿|亿|万|千|百)"
#let num-unit = num + mag + "?(?:" + units + ")?(?:(?:至|到|~|～|–|-)" + num + mag + "?(?:" + units + ")?)?"
#let date-pat = "\\d{1,4}年\\d{1,2}月(?:\\d{1,2}日)?|\\d{1,2}月\\d{1,2}日"
#let num-re = regex(date-pat + "|" + num-unit)

// 所有画面文字共用的两条规则。
#let zh-rules(body) = {
  show western-re: it => context text(font: western-fonts(text.font), it)
  show num-re: it => it.text.clusters().join(wj)
  body
}

// ───────────────────────────── 文字适配（B2、R1）─────────────────────────────

#let largest-fitting(candidates, fits) = {
  if candidates.len() == 0 { return none }
  if fits(candidates.first()) { return candidates.first() }
  if not fits(candidates.last()) { return none }
  let lo = 0
  let hi = candidates.len() - 1
  while hi - lo > 1 {
    let mid = calc.quo(lo + hi, 2)
    if fits(candidates.at(mid)) { hi = mid } else { lo = mid }
  }
  candidates.at(hi)
}

// “字”：字母与数字（不算标点、空格与字连接符）。
#let char-re = regex("[\\p{L}\\p{N}]")
#let count(s) = s.clusters().filter(c => c.match(char-re) != none).len()

// 换行单位：日期、数字＋单位、西文词各算一个；前引号并入下一个，句读与后引号并入上一个。
#let token-re = regex(date-pat + "|" + num-unit + "|[" + letters + "0-9][" + letters + "0-9’'.,%·+–-]*|.")
#let opening-chars = "“‘（《「『【〔([«\"'"
#let closing-chars = "，。、；：！？”’）》」』】〕…—,.;:!?)]»%·‰ "
#let tokens(s) = {
  let out = ()
  let pending = ""
  for m in s.matches(token-re) {
    let t = m.text
    let single = t.clusters().len() == 1
    if single and opening-chars.contains(t) {
      pending += t
    } else if single and pending == "" and out.len() > 0 and closing-chars.contains(t) {
      out.at(-1) += t
    } else {
      out.push(pending + t)
      pending = ""
    }
  }
  if pending != "" { if out.len() > 0 { out.at(-1) += pending } else { out.push(pending) } }
  out
}

// 在 w×h 的框里放一段文字：取 [min, max] 里放得下、末行不少于两个字的最大字号；同一字号下先试整宽，再
// 每次收窄一个字。balance 为真时再把各行平衡（保持行数，取最窄的行宽）。到下限仍放不下就截断。
// style(size, s) 返回排好版的内容（不要在里面用 align，对齐用 al）。
#let fit(s, w, h, max: 60pt, min: 28pt, field: "", style: (size, s) => text(size: size, s), balance: false, al: left) = context {
  let s = str(s)
  let toks = tokens(s)
  let height(z, cw, t) = measure(block(width: cw, style(z, t))).height
  let lines(z, hh) = {
    let one = measure(block(width: 4000pt, style(z, "国"))).height
    if hh <= one * 1.3 { 1 } else {
      let two = measure(block(width: 1pt, style(z, "国国"))).height
      1 + calc.round((hh - one) / calc.max(two - one, 1pt))
    }
  }
  let last-of(z, cw, n) = {
    if n <= 1 { return count(s) }
    let lo = 1
    let hi = toks.len()
    while lo < hi {
      let mid = calc.quo(lo + hi, 2)
      if lines(z, height(z, cw, toks.slice(0, mid).join())) >= n { hi = mid } else { lo = mid + 1 }
    }
    count(toks.slice(hi - 1).join())
  }
  let long-toks = toks.filter(t => t.clusters().len() >= 4)
  let too-wide(z, cw) = long-toks.any(t => measure(box(style(z, t))).width > cw)
  let n-sizes = 16
  let sizes = range(0, n-sizes + 1).map(i => max - (max - min) * i / n-sizes)
  let fits(z) = height(z, w, s) <= h + 0.5pt and not too-wide(z, w)
  let z0 = largest-fitting(sizes, fits)
  let best = none
  if z0 != none {
    let i0 = sizes.position(z => z == z0)
    for i in range(i0, calc.min(i0 + 5, sizes.len())) {
      let z = sizes.at(i)
      for cw in (w, w - z, w - 2 * z, w - 3 * z).filter(x => x >= w * 0.55) {
        let hh = height(z, cw, s)
        if hh > h + 0.5pt or too-wide(z, cw) { break }
        let n = lines(z, hh)
        let last = last-of(z, cw, n)
        if n == 1 or last >= 2 {
          best = (z: z, cw: cw, hh: hh, n: n, last: last)
          break
        }
      }
      if best != none { break }
    }
    if best == none {
      // 怎么排都有孤字（极少见）：用放得下的最大字号，如实记下。
      let hh = height(z0, w, s)
      let n = lines(z0, hh)
      best = (z: z0, cw: w, hh: hh, n: n, last: last-of(z0, w, n))
    }
    if balance and best.n > 1 {
      let lo = w * 0.4
      let hi = best.cw
      while hi - lo > best.z * 0.5 {
        let mid = (lo + hi) / 2
        if height(best.z, mid, s) <= best.hh + 0.5pt and not too-wide(best.z, mid) { hi = mid } else { lo = mid }
      }
      if hi < best.cw {
        let last = last-of(best.z, hi, best.n)
        if last >= 2 or best.last < 2 { best = (..best, cw: hi, last: last) }
      }
    }
    meta("text", field: field, lines: int(best.n), last: best.last, broken: false, truncated: false,
      fill: calc.round((best.cw / w) * (best.hh / h), digits: 3), size: best.z / 1pt)
    block(width: w, align(al, block(width: best.cw, style(best.z, s))))
  } else {
    let cs = s.clusters()
    let k = largest-fitting(range(cs.len() - 1, 0, step: -1), k => height(min, w, cs.slice(0, k).join() + "…") <= h + 0.5pt)
    let t = if k == none { "…" } else { cs.slice(0, k).join() + "…" }
    let hh = height(min, w, t)
    [#metadata(field) <zz-overflow>]
    meta("overflow", field: field)
    meta("text", field: field, lines: int(lines(min, hh)), last: none, broken: false, truncated: true,
      fill: calc.round(hh / h, digits: 3), size: min / 1pt)
    block(width: w, align(al, block(width: w, style(min, t))))
  }
}

// 一行文字：取放得下的最大字号；到下限仍放不下就截断并加省略号（记为截断）。
#let fit-line(s, w, max: 40pt, min: 28pt, field: "", style: (z, t) => text(size: z, t)) = context {
  let s = str(s)
  let width(z, t) = measure(box(style(z, t))).width
  let n-sizes = 12
  let sizes = range(0, n-sizes + 1).map(i => max - (max - min) * i / n-sizes)
  let z = largest-fitting(sizes, z => width(z, s) <= w)
  if z != none {
    meta("text", field: field, lines: 1, last: count(s), broken: false, truncated: false,
      fill: calc.round(width(z, s) / w, digits: 3), size: z / 1pt)
    box(style(z, s))
  } else {
    let cs = s.clusters()
    let k = largest-fitting(range(cs.len() - 1, 0, step: -1), k => width(min, cs.slice(0, k).join() + "…") <= w)
    let t = if k == none { "…" } else { cs.slice(0, k).join() + "…" }
    [#metadata(field) <zz-overflow>]
    meta("overflow", field: field)
    meta("text", field: field, lines: 1, last: count(t), broken: false, truncated: true, fill: 1.0, size: min / 1pt)
    box(style(min, t))
  }
}

// 第 k 步（从 1 起）、共 steps 步、n 项时显示前几项（与 Zig 侧的 shownItems 相同）。
#let shown(k, steps, n) = if steps == 0 or n == 0 { n } else { calc.min(n, calc.quo(k * n + steps - 1, steps)) }

// ───────────────────────────── 公共部件 ─────────────────────────────

#let cn-num(n) = ("一", "二", "三", "四", "五", "六", "七", "八", "九", "十").at(n - 1, default: str(n))

// 红底白字的小标签。
#let tag(s, size: 30pt, fill: red, color: white) = box(
  fill: fill, inset: (x: 0.5em, y: 0.22em), radius: 2pt, baseline: 0.2em,
  text(font: sans, weight: "bold", size: size, fill: color, top-edge: "ascender", bottom-edge: "descender", s),
)

// 章节角标（Z5）：“第三部分 · 产气国为何缺气”。
#let chapter-badge(c, dark) = {
  let fg = if dark { white } else { red }
  box(height: 32pt, {
    box(baseline: -6pt, rect(width: 10pt, height: 22pt, fill: fg))
    h(12pt)
    text(font: sans, weight: "bold", size: 28pt, fill: fg, "第" + cn-num(c.index) + "部分 · " + c.title)
  })
}

// 左上角报头图标与“東亞視界”，右上角日期与章节角标（V3、Z5）。on-image 为真时左边用白字；
// right-dark 指右边（日期、角标）是否在深色上，默认与左边相同。
#let header(ctx, on-image: false, right-dark: none, badge: true) = {
  let fg = if on-image { white } else { red }
  let sub = if on-image { white } else { muted }
  place(top + left, dx: SX, dy: SY, box(height: 64pt, {
    box(image(ctx.icon, height: 64pt), baseline: 30%)
    h(16pt)
    text(font: serif, weight: "bold", size: 38pt, fill: fg, ctx.brand)
    if opt(ctx, "program") != none {
      h(14pt)
      box(baseline: -4pt, line(length: 30pt, angle: 90deg, stroke: 2pt + fg.transparentize(40%)))
      h(14pt)
      text(font: sans, size: 28pt, fill: sub, ctx.program)
    }
  }))
  let dark = if right-dark == none { on-image } else { right-dark }
  place(top + right, dx: -SX, dy: SY + 14pt, text(font: sans, size: 28pt, fill: if dark { white } else { muted }, ctx.date_label))
  let c = opt(ctx, "chapter")
  if badge and c != none and opt(c, "index") != none {
    place(top + right, dx: -SX, dy: SY + 62pt, chapter-badge(c, dark))
  }
}

// 报头之下的标题（左上），淡入。
#let title-y = SY + 120pt
#let title-el(d) = if opt(d, "title") != none {
  place(top + left, dx: SX, dy: title-y, el("title", anim: "fade",
    fit-line(d.title, W - 2 * SX, max: 56pt, min: 40pt, field: "title", style: (z, t) => text(font: serif, weight: "bold", size: z, fill: ink, t))))
}
// 内容区的上沿：有标题时在标题之下。
#let content-top(d) = if opt(d, "title") != none { title-y + 100pt } else { SY + 130pt }

// 图片铺满或居中：底图是同一张图的模糊放大版，原图按比例居中，不硬放大到发虚（V6）。
#let photo(img, w, h, darken: 0%) = {
  let iw = opt(img, "width", default: 0)
  let ih = opt(img, "height", default: 0)
  let ratio = if ih > 0 { iw / ih } else { 16 / 9 }
  let box-ratio = w / h
  let big = iw >= 1100
  if big and calc.abs(ratio - box-ratio) / box-ratio < 0.12 {
    block(width: w, height: h, clip: true, image(img.file, width: w, height: h, fit: "cover"))
  } else {
    block(width: w, height: h, clip: true, {
      let bg = opt(img, "blur", default: img.file)
      place(image(bg, width: w, height: h, fit: "cover"))
      place(rect(width: w, height: h, fill: black.transparentize(55%)))
      // 原图不放大超过 1.6 倍。
      let scale = calc.min(w / (iw * 1pt), h / (ih * 1pt), 1.6)
      let fw = if iw > 0 { iw * 1pt * scale } else { w }
      let fh = if ih > 0 { ih * 1pt * scale } else { h }
      place(center + horizon, image(img.file, width: fw, height: fh, fit: "contain"))
    })
  }
  if darken > 0% { place(top + left, rect(width: w, height: h, fill: black.transparentize(100% - darken))) }
}

// 照片顶部的渐暗：报头所在的位置不透明度在 55% 以上，白字对比度不低于 4.5:1（B7）。
#let top-shade(w) = place(top + left, rect(width: w, height: 250pt, fill: gradient.linear(
  (black.transparentize(28%), 0%), (black.transparentize(42%), 55%), (black.transparentize(100%), 100%), angle: 90deg)))

// 图片署名：深色底白字（B7）。
#let credit-box(s) = box(fill: black.transparentize(35%), inset: (x: 14pt, y: 7pt), radius: 3pt,
  text(font: sans, size: 24pt, fill: white, top-edge: "ascender", bottom-edge: "descender", "图片：" + s))

// 浅底的底图；纸模沙盘风格是桌面（中间亮、四周暗）。
#let paper-base(accent: true, mark: none, ctx: none) = {
  place(rect(width: W, height: H, fill: if is3d(ctx) { iso.table-fill } else { paper }))
  if mark != none { mark }
  if accent { place(bottom + left, rect(width: W, height: 10pt, fill: red)) }
}

// 半透明的图标水印（Typst 的图片不能设透明度，用底色盖一层）。
#let watermark(ctx, size: 760pt, dx: 0pt, dy: 0pt, alpha: 86%, cover: paper) = {
  place(center + horizon, dx: dx, dy: dy, {
    image(ctx.icon, width: size)
    place(center + horizon, circle(radius: size / 2 + 2pt, fill: cover.transparentize(100% - alpha)))
  })
}

#let ai-box(ctx, size: 30pt, on-dark: false) = box(
  stroke: 1.5pt + (if on-dark { white } else { red }), inset: (x: 18pt, y: 10pt), radius: 3pt,
  text(font: sans, size: size, fill: if on-dark { white } else { red }, ctx.ai_label),
)

// 页脚的来源说明（固定层）：在字幕带之上。
#let source-note(ctx, s) = if s != none and s != "" {
  place(bottom + left, dx: SX, dy: -(H - floor-y(ctx)) - 4pt, text(font: sans, size: 24pt, fill: muted, "来源：" + s))
}

// ───────────────────────────── 各模板 ─────────────────────────────
// 每个模板有 base(ctx, d, k) 与 overlay(ctx, d, k, steps) 两部分。要单独入场的东西包进 el；
// 没包进 el 的是固定层，每步必须相同。元素之间不要互相嵌套。

// ── 片头（Z2）：图标、品牌、节目名、日期、人工智能提示依次入场，约 3 秒做完，停到 5～8 秒。
// 纸模沙盘风格：图标印在右边纸板展台的顶层上，顶层带着图标落下来；左边不再放图标。
#let stage-proj(ctx) = iso.proj(1390pt, (SY + floor-y(ctx)) / 2 - 250pt, 56pt)
#let stage(ctx) = iso.pedestal-base(stage-proj(ctx))
#let stage-cap(ctx) = {
  let pr = stage-proj(ctx)
  let (cx, cy, w) = iso.pedestal-top(pr)
  iso.pedestal-cap(pr)
  iso.on-top(cx, cy, w * 0.86, image(ctx.icon, width: w * 0.86, height: w * 0.86, fit: "contain"))
}

#let t-opening = (
  base: (ctx, d, k) => {
    paper-base(accent: false, ctx: ctx)
    if not is3d(ctx) { watermark(ctx, size: 1100pt, dx: 560pt, dy: 120pt, alpha: 90%) }
    place(top + left, rect(width: W, height: 14pt, fill: red))
    place(bottom + left, rect(width: W, height: 14pt, fill: red))
  },
  overlay: (ctx, d, k, steps) => {
    let mid = (SY + floor-y(ctx)) / 2 - H / 2
    let d3 = is3d(ctx)
    if d3 {
      stage(ctx)
      el("icon", anim: "drop", delay: 0.2, stage-cap(ctx))
    }
    place(left + horizon, dx: SX + 40pt, dy: mid - 20pt, stack(dir: ttb,
      if not d3 { el("icon", anim: "scale", delay: 0.2, image(ctx.icon, height: 260pt)) },
      if not d3 { 18pt },
      el("brand", anim: "wipe", delay: 0.5, text(font: serif, weight: "black", size: 120pt, fill: red, ctx.brand)),
      14pt,
      el("rule", anim: "wipe", delay: 0.7, rect(width: 560pt, height: 8pt, fill: red)),
      30pt,
      el("program", anim: "up", delay: 0.9, fit-line(d.program, 1100pt, max: 92pt, min: 60pt, field: "program",
        style: (z, t) => text(font: serif, weight: "bold", size: z, fill: ink, t))),
      if opt(d, "subtitle") != none {
        v(10pt)
        el("subtitle", anim: "up", delay: 1.0, fit(d.subtitle, 1100pt, 130pt, max: 46pt, min: 32pt, field: "subtitle", balance: true,
          style: (z, t) => text(font: sans, size: z, fill: muted, t)))
      },
      22pt,
      el("date", anim: "fade", delay: 1.1, text(font: sans, size: 38pt, fill: muted, ctx.date_label)),
      36pt,
      el("ai", anim: "fade", delay: 1.5, ai-box(ctx, size: 32pt)),
    ))
  },
)

#let t-front-page = (
  base: (ctx, d, k) => {
    place(rect(width: W, height: H, fill: if is3d(ctx) { iso.table-fill } else { paper-deep }))
    let img = d.page
    let h = H - 2 * SY - 40pt
    let iw = opt(img, "width", default: 1000)
    let ih = opt(img, "height", default: 1400)
    let w = h * iw / ih
    if is3d(ctx) {
      place(center + horizon, iso.float-shadow(w, h, rise: 30pt))
      place(center + horizon, iso.slab(w, h, depth: 12pt, fill: white, none))
    } else {
      place(center + horizon, dx: 6pt, dy: 8pt, rect(width: w, height: h, fill: black.transparentize(80%)))
    }
    place(center + horizon, block(width: w, height: h, clip: true, image(img.file, width: w, height: h, fit: "cover")))
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(bottom + left, dx: SX, dy: -(H - floor-y(ctx)) - 20pt,
      el("caption", anim: "wipe", delay: 0.5, tag(opt(d, "caption", default: "本期头版"), size: 36pt)))
  },
)

#let t-teasers = (
  base: (ctx, d, k) => paper-base(ctx: ctx, mark: watermark(ctx, size: 900pt, dx: 640pt, dy: 160pt, alpha: 93%, cover: if is3d(ctx) { rgb("#f4eee2") } else { paper })),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(top + left, dx: SX, dy: SY + 120pt, tag("本期提要", size: 34pt))
    let items = d.items
    let n = shown(k, steps, items.len())
    let y-top = SY + 210pt
    let pitch = calc.min(236pt, (floor-y(ctx) - 20pt - y-top) / items.len())
    let row-h = pitch - 26pt
    for (i, it) in items.enumerate() {
      if i >= n { continue }
      let has-img = opt(it, "image") != none
      let text-w = if has-img { 1290pt } else { 1610pt }
      place(top + left, dx: SX, dy: y-top + i * pitch, el("item-" + str(i), anim: "up",
        grid(columns: (90pt, text-w, auto), column-gutter: 24pt, align: (center + horizon, left + horizon, right + horizon),
          if is3d(ctx) {
            box(width: 72pt, height: 72pt, {
              iso.extrude(c => circle(radius: 36pt, fill: c), red, iso.dark(red, 0.45), depth: 9pt)
              place(center + horizon, text(font: sans, weight: "bold", size: 40pt, fill: white, str(i + 1)))
            })
          } else {
            box(circle(radius: 36pt, fill: red, align(center + horizon, text(font: sans, weight: "bold", size: 40pt, fill: white, str(i + 1)))))
          },
          box(height: row-h, align(left + horizon, fit(it.text, text-w, row-h, max: 56pt, min: 36pt, field: "items[" + str(i) + "].text",
            style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t)))),
          if has-img { box(width: 330pt, height: row-h - 10pt, clip: true, radius: 4pt, image(it.image.file, width: 330pt, height: row-h - 10pt, fit: "cover")) },
        )))
    }
  },
)

// ── 段落转场（Z6；没有文字的主持卡也这样画）：品牌红擦过，段落名大字，可以列出本段的几条标题。
#let segment-base(ctx) = place(rect(width: W, height: H, fill: paper-deep))
#let segment-overlay(ctx, name, headlines) = {
  // 红底与其上的东西都是元素（按文档顺序叠放，红底在最下）。
  el("band", anim: "wipe", {
    place(rect(width: W, height: H, fill: red))
    place(right + horizon, dx: 300pt, image(ctx.icon, width: 1000pt))
    place(right + horizon, dx: 300pt, circle(radius: 502pt, fill: red.transparentize(14%)))
  })
  el("header", anim: "fade", delay: 0.2, header(ctx, on-image: true, badge: false))
  let mid = (SY + floor-y(ctx)) / 2 - H / 2
  place(left + horizon, dx: SX + 40pt, dy: mid, stack(dir: ttb,
    el("name", anim: "up", delay: 0.2, fit-line(name, 1300pt, max: 168pt, min: 96pt, field: "name",
      style: (z, t) => text(font: serif, weight: "black", size: z, fill: white, t))),
    26pt,
    el("rule", anim: "wipe", delay: 0.3, rect(width: 220pt, height: 10pt, fill: white)),
    ..headlines.enumerate().map(((i, t)) => {
      v(if i == 0 { 40pt } else { 18pt })
      el("headline-" + str(i), anim: "up", delay: 0.35, box(width: 1250pt, grid(columns: (34pt, 1fr), align: (left + horizon, left + horizon),
        rect(width: 16pt, height: 16pt, fill: white),
        fit(t, 1210pt, 70pt, max: 52pt, min: 36pt, field: "headlines[" + str(i) + "]",
          style: (z, t) => text(font: sans, weight: "bold", size: z, fill: white, t)))))
    }),
  ))
}

#let t-segment = (
  base: (ctx, d, k) => segment-base(ctx),
  overlay: (ctx, d, k, steps) => segment-overlay(ctx, d.name, opt(d, "headlines", default: ()).slice(0, calc.min(4, opt(d, "headlines", default: ()).len()))),
)

// ── 主持串词（B4）：文字区占画面一半以上（图标右侧到右边距、报头之下到底边），文字不小于 64pt；
// 图标缩小放在左侧。数据里有 follow 时按步“跟读”：第 k 步显示 follow 的第 k 条。没有文字时画成段落转场。
#let anchor-bare(d) = (opt(d, "text") == none or opt(d, "text") == "") and opt(d, "follow") == none
#let t-anchor = (
  base: (ctx, d, k) => if anchor-bare(d) { segment-base(ctx) } else {
    paper-base(ctx: ctx, mark: watermark(ctx, size: 900pt, dx: 640pt, dy: 200pt, alpha: 94%, cover: if is3d(ctx) { rgb("#f4eee2") } else { paper }))
  },
  overlay: (ctx, d, k, steps) => if anchor-bare(d) { segment-overlay(ctx, d.section, ()) } else {
    header(ctx)
    let y-top = SY + 150pt
    let x = SX + 210pt
    let tw = W - SX - x
    place(top + left, dx: SX, dy: y-top, el("icon", anim: "scale", image(ctx.icon, width: 150pt)))
    place(top + left, dx: SX + 75pt - 2pt, dy: y-top + 175pt, el("rule", anim: "wipe", rect(width: 4pt, height: floor-y(ctx) - y-top - 215pt, fill: red.transparentize(30%))))
    place(top + left, dx: x, dy: y-top + 40pt, el("section", anim: "fade", tag(d.section, size: 44pt)))
    let follow = opt(d, "follow")
    let body = if follow != none { follow.at(calc.min(k, follow.len()) - 1, default: "") } else { d.text }
    let key = if follow != none { "follow-" + str(k) } else { "text" }
    let field = if follow != none { "follow[" + str(k - 1) + "]" } else { "text" }
    let ttop = y-top + 150pt
    let th = floor-y(ctx) - 30pt - ttop
    place(top + left, dx: x, dy: ttop, box(width: tw, height: th, align(horizon, el(key, anim: "up",
      fit(body, tw, th, max: 96pt, min: 64pt, field: field, balance: true, style: (s, t) => {
        set par(leading: 0.26em)
        text(font: serif, weight: "bold", size: s, fill: ink, t)
      })))))
  },
)

#let story-image(d, k) = {
  let imgs = (d.image,) + opt(d, "images", default: ()).map(x => x.image)
  imgs.at(calc.min(k, imgs.len()) - 1)
}
#let story-image-index(d, k) = calc.min(k, 1 + opt(d, "images", default: ()).len())
#let is-portrait(img) = opt(img, "height", default: 0) > opt(img, "width", default: 0)
// 竖幅版式的左图宽度（按第一张图的比例，不超过画面的 46%）。
#let panel-w(d) = {
  let img = d.image
  calc.min(W * 0.46, H * opt(img, "width", default: 3) / calc.max(1, opt(img, "height", default: 4)))
}

// 下三分之一字幕条（B8）：高 100pt，0.3 秒后擦入，6 秒后收起，换成只写地点的小标签。
#let lower-third(ctx, d, w) = {
  let bar-h = 100pt
  let dy = -(H - floor-y(ctx)) - 6pt
  el("lower-third", anim: "wipe", at: 0.3, until: 6, place(bottom + left, dx: SX, dy: dy, box(height: bar-h, {
    grid(columns: (12pt, auto),
      rect(width: 12pt, height: bar-h, fill: red),
      block(height: bar-h, fill: paper.transparentize(4%), inset: (x: 30pt), align(left + horizon, {
        if opt(d, "label") != none { tag(d.label, size: 30pt); h(18pt) }
        if opt(d, "place") != none { text(font: sans, weight: "bold", size: 34pt, fill: red, d.place); h(22pt) }
        context {
          let used = (if opt(d, "label") != none { measure(tag(d.label, size: 30pt)).width + 18pt } else { 0pt }) + (if opt(d, "place") != none { measure(text(font: sans, weight: "bold", size: 34pt, d.place)).width + 22pt } else { 0pt })
          fit-line(d.title, w - 72pt - used, max: 62pt, min: 44pt, field: "title",
            style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, top-edge: "cap-height", bottom-edge: "baseline", t))
        }
      })),
    )
  })))
  let short = if opt(d, "place") != none { d.place } else { opt(d, "label") }
  if short != none {
    el("place-tag", anim: "wipe", at: 6, place(bottom + left, dx: SX, dy: dy, box(height: 64pt, fill: red, inset: (x: 22pt), radius: 2pt,
      align(horizon, text(font: sans, weight: "bold", size: 34pt, fill: white, top-edge: "cap-height", bottom-edge: "baseline", short)))))
  }
}

#let t-story = (
  base: (ctx, d, k) => {
    let img = story-image(d, k)
    if is-portrait(d.image) {
      // 竖幅图（P4）：左图右文，不铺模糊底。
      place(rect(width: W, height: H, fill: paper))
      let pw = panel-w(d)
      place(top + left, block(width: pw, height: H, clip: true, image(img.file, width: pw, height: H, fit: "cover")))
      place(top + left, dx: pw, rect(width: 10pt, height: H, fill: red))
    } else {
      photo(img, W, H)
    }
  },
  overlay: (ctx, d, k, steps) => {
    let img = story-image(d, k)
    let credit = opt(img, "credit")
    let ci = str(story-image-index(d, k))
    if is-portrait(d.image) {
      let pw = panel-w(d)
      top-shade(pw)
      header(ctx, on-image: true, right-dark: false)
      if credit != none and credit != "" {
        place(bottom + left, dx: 24pt, dy: -(H - floor-y(ctx)) - 10pt, el("credit-" + ci, anim: "fade", credit-box(credit)))
      }
      let x = pw + 90pt
      let tw = W - SX - x
      let mid = (SY + 120pt + floor-y(ctx)) / 2 - H / 2
      place(left + horizon, dx: x, dy: mid, stack(dir: ttb,
        if opt(d, "label") != none or opt(d, "place") != none {
          el("side-place", anim: "fade", delay: 0.2, {
            if opt(d, "label") != none { tag(d.label, size: 32pt); h(18pt) }
            if opt(d, "place") != none { text(font: sans, weight: "bold", size: 40pt, fill: red, d.place) }
          })
          v(30pt)
        },
        el("side-rule", anim: "wipe", delay: 0.2, rect(width: 160pt, height: 8pt, fill: red)),
        34pt,
        el("side-title", anim: "up", delay: 0.3, fit(d.title, tw, 560pt, max: 100pt, min: 60pt, field: "title", balance: true,
          style: (s, t) => { set par(leading: 0.24em); text(font: serif, weight: "black", size: s, fill: ink, t) })),
      ))
    } else {
      top-shade(W)
      header(ctx, on-image: true)
      if credit != none and credit != "" {
        place(bottom + right, dx: -SX, dy: -(H - floor-y(ctx)) - 6pt, el("credit-" + ci, anim: "fade", credit-box(credit)))
      }
      lower-third(ctx, d, W - 2 * SX - 420pt)
    }
  },
)

// ── 数字卡（B1、B3）：数字大字、单位小一号同一行；放不下先缩字号，到下限仍放不下就把单位放到第二行。
// 卡片高度随内容、整组在内容区里居中；分步出现时卡片的位置一开始就按总数排好（见 docs/设计.md）。
// 程序拆不出数字与单位时（例如“哈吉、乌吉”）没有 parts：整段当作文字，放不下一行就折行。
#let has-parts(it) = opt(opt(it, "parts", default: (:)), "number", default: "") != ""
#let value-parts(it) = {
  let p = opt(it, "parts")
  if has-parts(it) {
    (opt(p, "prefix", default: ""), p.number, opt(p, "unit", default: "") + opt(p, "suffix", default: ""))
  } else { ("", str(it.value), "") }
}
#let value-small(z) = calc.max(28pt, z * 0.5)
#let value-line(pre, number, unit, z, fill: red) = text(font: serif, fill: fill, cjk-latin-spacing: none, top-edge: "cap-height", bottom-edge: "baseline", {
  if pre != "" { text(weight: "bold", size: value-small(z), pre); h(z * 0.05) }
  // 范围里的连接字（至、到）与单位同字号，数字本身最大；连字符本来就窄，保持原样（缩小了像小数点）。
  text(weight: "black", size: z, {
    show regex("[至到]"): it => text(weight: "bold", size: value-small(z), it)
    number
  })
  if unit != "" { h(z * 0.05); text(weight: "bold", size: value-small(z), unit) }
})
// 放得下的最大字号：(z, two)。同一行时字号不小于 inline-min；再小就把单位放到第二行（字号不小于 min）。
#let value-fit(it, w, max, inline-min, min) = {
  let (pre, number, unit) = value-parts(it)
  let sizes = range(0, 17).map(i => max - (max - inline-min) * i / 16)
  let z = largest-fitting(sizes, z => measure(box(value-line(pre, number, unit, z))).width <= w)
  if z != none { return (z: z, two: false) }
  // 单位只有一个字时放到第二行就成了孤字（R1）：宁可在同一行再缩到 min。
  if unit != "" and count(unit) < 2 {
    let sizes1 = range(0, 17).map(i => inline-min - (inline-min - min) * i / 16)
    let z1 = largest-fitting(sizes1, z => measure(box(value-line(pre, number, unit, z))).width <= w)
    if z1 != none { return (z: z1, two: false) }
  }
  let sizes2 = range(0, 17).map(i => max - (max - min) * i / 16)
  let z2 = largest-fitting(sizes2, z => measure(box(value-line(pre, number, "", z))).width <= w)
  if z2 == none and not has-parts(it) { return (z: inline-min, two: true) }
  (z: if z2 == none { min } else { z2 }, two: unit != "")
}
// 纸模沙盘风格（d3）里数字是立体字：厚度约为字号的 6%，往右上退，落在卡片的内边距里。
#let value-solid(pre, number, unit, z, d3) = if d3 {
  iso.extrude(c => value-line(pre, number, unit, z, fill: c), red, iso.dark(red, 0.45), depth: z * 0.06)
} else { box(value-line(pre, number, unit, z)) }
#let value-block(it, z, w, field, d3: false) = context {
  let (pre, number, unit) = value-parts(it)
  let inline = measure(box(value-line(pre, number, unit, z))).width <= w or unit == ""
  let all = pre + number + unit
  if not has-parts(it) and measure(box(value-line(pre, number, unit, z))).width > w {
    return fit(str(it.value), w, z * 2.4, max: z, min: 48pt, field: field, balance: true,
      style: (s, t) => text(font: serif, weight: "black", size: s, fill: red, t))
  }
  if inline {
    meta("text", field: field, lines: 1, last: count(all), broken: false, truncated: false,
      fill: calc.round(measure(box(value-line(pre, number, unit, z))).width / w, digits: 3), size: z / 1pt)
    value-solid(pre, number, unit, z, d3)
  } else {
    meta("text", field: field, lines: 2, last: count(unit), broken: false, truncated: false,
      fill: calc.round(measure(box(value-line(pre, number, "", z))).width / w, digits: 3), size: z / 1pt)
    stack(dir: ttb, spacing: z * 0.3, value-solid(pre, number, "", z, d3),
      text(font: serif, weight: "bold", size: value-small(z), fill: red, top-edge: "cap-height", bottom-edge: "baseline", unit))
  }
}

#let t-figures = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => context {
    header(ctx)
    title-el(d)
    let items = d.items
    let n = shown(k, steps, items.len())
    let cols = items.len()
    let gap = 48pt
    let cw = calc.min(800pt, (W - 2 * SX - gap * (cols - 1)) / cols)
    let pad = 44pt
    let inner = cw - 2 * pad
    // 所有卡片的数字用同一个字号：各自放得下的最大字号里最小的那个。
    let z = calc.min(..items.map(it => value-fit(it, inner, 168pt, 88pt, 64pt).z))
    let d3 = is3d(ctx)
    let body(i, it) = {
      value-block(it, z, inner, "items[" + str(i) + "].value", d3: d3)
      v(34pt)
      fit(it.label, inner, 150pt, max: 52pt, min: 34pt, field: "items[" + str(i) + "].label", balance: true,
        style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t))
      if opt(it, "note") != none {
        v(18pt)
        fit(it.note, inner, 100pt, max: 34pt, min: 28pt, field: "items[" + str(i) + "].note",
          style: (s, t) => text(font: sans, size: s, fill: muted, t))
      }
    }
    let ch = calc.max(..items.enumerate().map(((i, it)) => measure(block(width: cw, inset: pad, body(i, it))).height))
    let y-top = content-top(d)
    let y-bottom = floor-y(ctx) - 50pt
    let y = y-top + calc.max(0pt, (y-bottom - y-top - ch) / 2)
    // 卡片位置按总张数固定、整组居中（B3 的第二种做法）。合成程序只有原地的入场与退场动画，没有平移：
    // 若按已出现的张数重新居中，旧卡片每步都要换 key、在新位置重新淡入，看起来是跳一下。固定位置后已出现的
    // 卡片一直不动；还没出现的位置先放一张淡色的空卡（元素 slot-i），卡片出现时空卡淡出、卡片上移入场，
    // 第一步也不会一边重一边空。
    let x0 = (W - cols * cw - (cols - 1) * gap) / 2
    // 纸模沙盘风格：卡片是悬在桌面上方的厚卡片，带着软影子落下；影子是单独的元素，在卡片之下淡入，
    // 比卡片晚 0.2 秒开始（卡片快落定时影子才浓），免得卡片还没出现就先有一块灰影。
    // 空位是桌面上的一圈虚线。
    for (i, it) in items.enumerate() {
      let x = x0 + i * (cw + gap)
      if i >= n {
        place(top + left, dx: x, dy: y, el("slot-" + str(i), anim: "fade", if d3 {
          rect(width: cw, height: ch, radius: 4pt, stroke: (paint: faint, thickness: 2pt, dash: "dashed"))
        } else {
          block(width: cw, height: ch, fill: paper-deep.transparentize(40%), stroke: (top: 8pt + faint.transparentize(30%)))
        }))
      } else if d3 {
        place(top + left, dx: x, dy: y, el("shadow-" + str(i), anim: "fade", delay: 0.2, iso.float-shadow(cw, ch, rise: 36pt)))
        place(top + left, dx: x, dy: y, el("card-" + str(i), anim: "drop",
          iso.slab(cw, ch, depth: 16pt, band: red, inset: pad, body(i, it))))
      } else {
        place(top + left, dx: x, dy: y, el("card-" + str(i), anim: "up",
          block(width: cw, height: ch, fill: rgb("#fdfbf6"), stroke: (top: 8pt + red), inset: pad, body(i, it))))
      }
    }
    source-note(ctx, opt(d, "source"))
  },
)

#let t-quote = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let mid = (SY + 100pt + floor-y(ctx)) / 2 - H / 2
    place(left + horizon, dx: SX + 20pt, dy: mid - 170pt, el("mark", anim: if is3d(ctx) { "drop" } else { "fade" }, if is3d(ctx) {
      iso.extrude(c => text(font: serif, weight: "black", size: 300pt, fill: c, "“"), iso.lift(red, 0.1), iso.dark(red, 0.45), depth: 18pt)
    } else { text(font: serif, weight: "black", size: 300pt, fill: red.transparentize(20%), "“") }))
    place(left + horizon, dx: SX + 220pt, dy: mid + 20pt, stack(dir: ttb,
      el("text", anim: "up", fit(d.text, 1400pt, 430pt, max: 68pt, min: 40pt, field: "text", balance: true, style: (s, t) => {
        set par(leading: 0.36em)
        text(font: serif, weight: "bold", size: s, fill: ink, t)
      })),
      44pt,
      el("speaker", anim: "fade", delay: 0.3, {
        let who = "—— " + d.speaker + (if opt(d, "role") != none { "（" + d.role + "）" } else { "" })
        text(font: sans, size: 36pt, fill: ink, who)
        if opt(d, "media") != none { h(20pt); text(font: sans, size: 30pt, fill: muted, d.media) }
        if opt(d, "translated", default: false) { h(24pt); tag("译文", size: 28pt, fill: muted) }
      }),
    ))
  },
)

#let fmt-num(v) = {
  let r = calc.round(v, digits: 2)
  if r == calc.round(r) { str(int(r)) } else { str(r) }
}

// 坐标轴的刻度间隔：1、2、2.5、5 乘 10 的幂，约 4 格。
#let nice-step(v) = {
  if v <= 0 { return 1 }
  let e = calc.pow(10.0, calc.floor(calc.log(v)))
  let f = v / e
  (if f <= 1 { 1 } else if f <= 2 { 2 } else if f <= 2.5 { 2.5 } else if f <= 5 { 5 } else { 10 }) * e
}

// 纸模沙盘风格的柱图：等轴测的墙角里立一排柱，从后往前（左上往右下）排。数值写在柱顶上方，名字写在柱脚
// 的左下方，都是平的字。墙、地板与刻度是固定层；每根柱连同它的影子、数值与名字是一个元素，从下往上长出来。
#let iso-label-size = 28pt
// 带纸色描边的字：压在柱子或墙上也看得清。先画粗描边的一份，再在上面画正常的一份。
#let halo(style, body) = box({
  place(style(fill: iso.card, stroke: 7pt + iso.card, body))
  style(fill: ink, body)
})
#let iso-bars-fit(c) = {
  let pts = c.points
  pts.len() >= 1 and pts.len() <= 6 and pts.all(p => p.value >= 0) and calc.max(..pts.map(p => p.value)) > 0 and pts.all(p => measure(text(font: sans, size: iso-label-size, p.label)).width <= 330pt)
}
#let draw-bars-iso(c, n, cw, ch) = {
  let pts = c.points
  let m = pts.len()
  let vmax = calc.max(..pts.map(p => p.value))
  let step = nice-step(vmax / 4)
  let vtop = calc.ceil(vmax / step - 1e-9) * step
  // 柱少时柱子粗一些、间距大一些，免得一两根细柱孤零零地立在大墙角里。
  let pitch = 1.8 + (6 - m) * 0.15
  let bw = 1.1 + (6 - m) * 0.12
  let Hz = 4.2
  // 影子朝右下（+x、+y）投出 (0.62, 0.18)·高，地板要接得住最后一根柱的影子。
  let D = bw + 1.1
  let x-last = 0.35 + pitch * (m - 1) + (pitch - 1.8) / 2
  let L = calc.max(pitch * m + 0.3, x-last + bw + 0.62 * pts.at(m - 1).value / vtop * Hz + 0.1)
  let Hw = Hz + 0.4
  let lw = calc.max(..pts.map(p => measure(text(font: sans, size: iso-label-size, p.label)).width))
  let tick-w = calc.max(..range(1, int(calc.round(vtop / step)) + 1).map(j => measure(text(font: sans, size: 24pt, fmt-num(j * step))).width))
  // 每单位的长度：横向放得下墙角加两边的字，纵向放得下墙高、地板对角与底下的名字。
  let left-extra = calc.max(lw + 20pt, tick-w + 24pt)
  let u = calc.min((cw - left-extra - 80pt) / ((L + D) * iso.c30), (ch - 70pt) / (0.5 * (L + D) + Hw + 0.4), 90pt)
  let wide = (L + D) * iso.c30 * u + left-extra + 80pt
  let tall = (0.5 * (L + D) + Hw + 0.4) * u + 70pt
  let ox = (cw - wide) / 2 + left-extra + D * iso.c30 * u
  let oy = (ch - tall) / 2 + Hw * u
  let pr = iso.proj(ox, oy, u)
  let P(x, y, z) = iso.pt(pr, x, y, z)
  // 固定层：地板、后墙、左墙、刻度线与刻度值。
  iso.box3(pr, -0.25, -0.25, -0.35, L + 0.25, D + 0.25, 0.35, iso.board, layers: 1)
  iso.box3(pr, -0.25, -0.25, 0, L + 0.25, 0.25, Hw, paper, hl: false)
  iso.box3(pr, -0.25, 0, 0, 0.25, D, Hw, paper, hl: false)
  for j in range(1, int(calc.round(vtop / step)) + 1) {
    let z = j * step / vtop * Hz
    iso.path((P(0, D, z), P(0, 0, z), P(L, 0, z)), (paint: faint, thickness: 1.4pt, dash: "dashed"))
    let (tx, ty) = P(-0.25, D, z)
    place(top + left, dx: tx - 212pt, dy: ty - 14pt, box(width: 200pt, align(right, text(font: sans, size: 24pt, fill: muted, fmt-num(j * step)))))
  }
  for (i, p) in pts.enumerate() {
    if i >= n { continue }
    let x = 0.35 + pitch * i + (pitch - 1.8) / 2
    let y = (D - bw) / 2
    let h = calc.max(p.value / vtop * Hz, 0.02)
    el("bar-" + str(i), anim: "rise", {
      iso.box-shadow(pr, x, y, 0, bw, bw, h, alpha: 13%)
      iso.box3(pr, x, y, 0, bw, bw, h, red)
      // 数值写在柱顶后角之上，不压柱顶。
      let (vx, vy) = P(x + bw / 2, y + bw / 2, h)
      let (_, back-y) = P(x, y, h)
      place(top + left, dx: vx - 120pt, dy: back-y - 58pt, box(width: 240pt, align(center,
        halo(text.with(font: serif, weight: "bold", size: 40pt), fmt-num(p.value)))))
      let (nx, ny) = P(x, D + 0.12, 0)
      place(top + left, dx: nx - lw - 8pt, dy: ny + 6pt, box(width: lw, align(right,
        halo(text.with(font: sans, size: iso-label-size), p.label))))
    })
  }
}

#let draw-chart(c, n, cw, ch, d3: false) = {
  if d3 and (c.type == "bar" or c.type == "compare") and iso-bars-fit(c) { return draw-bars-iso(c, n, cw, ch) }
  let pts = c.points
  let vmax = calc.max(..pts.map(p => p.value), 0)
  let vmin = calc.min(..pts.map(p => p.value), 0)
  let span = if vmax - vmin == 0 { 1 } else { vmax - vmin }
  if c.type == "bar" or c.type == "compare" {
    let label-w = 340pt
    let bar-w = cw - label-w - 220pt
    let row = calc.min(130pt, ch / pts.len())
    let y0 = (ch - row * pts.len()) / 2
    for (i, p) in pts.enumerate() {
      if i >= n { continue }
      let len = if vmax > 0 { bar-w * calc.max(p.value, 0) / vmax } else { 0pt }
      place(top + left, dy: y0 + i * row, el("bar-" + str(i), anim: "wipe", box(height: row, width: cw,
        grid(columns: (label-w, bar-w + 200pt), align: (right + horizon, left + horizon), column-gutter: 24pt,
          text(font: sans, size: calc.max(28pt, calc.min(40pt, row * 0.42)), fill: ink, p.label),
          // 数值与条的中线对齐。
          grid(columns: (auto, auto), align: horizon, column-gutter: if d3 { 30pt } else { 16pt },
            if d3 { iso.bar3(calc.max(len, 4pt), row * 0.62, red, depth: calc.min(16pt, row * 0.2)) } else { box(width: calc.max(len, 4pt), height: row * 0.62, fill: red) },
            text(font: serif, weight: "bold", size: calc.max(28pt, calc.min(44pt, row * 0.45)), fill: ink, top-edge: "cap-height", bottom-edge: "baseline", fmt-num(p.value)),
          ),
        ))))
    }
  } else {
    // 折线：横轴是标签，纵轴从最小值到最大值留一点余量。每段线与每个点各是一个元素。
    let pad = 60pt
    let x(i) = pad + (cw - 2 * pad) * (if pts.len() > 1 { i / (pts.len() - 1) } else { 0.5 })
    let y(v) = ch - pad - (ch - 2 * pad) * (v - vmin) / span
    place(line(start: (pad, ch - pad), end: (cw - pad, ch - pad), stroke: 2pt + faint))
    for (i, p) in pts.enumerate() {
      place(top + left, dx: x(i) - 90pt, dy: ch - pad + 14pt, box(width: 180pt, align(center, text(font: sans, size: 28pt, fill: muted, p.label))))
    }
    for (i, p) in pts.enumerate() {
      if i >= n { continue }
      if i > 0 {
        el("segment-" + str(i), anim: "wipe", if d3 {
          iso.ribbon((x(i - 1), y(pts.at(i - 1).value)), (x(i), y(p.value)), red)
        } else {
          place(top + left, curve(stroke: 6pt + red, curve.move((x(i - 1), y(pts.at(i - 1).value))), curve.line((x(i), y(p.value)))))
        })
      }
      el("point-" + str(i), anim: if d3 { "drop" } else { "scale" }, {
        if d3 { iso.cube(x(i), y(p.value), 30pt, red) } else {
          place(top + left, dx: x(i) - 12pt, dy: y(p.value) - 12pt, circle(radius: 12pt, fill: red))
        }
        place(top + left, dx: x(i) - 100pt, dy: y(p.value) - 66pt, box(width: 200pt, align(center, text(font: serif, weight: "bold", size: 34pt, fill: ink, fmt-num(p.value)))))
      })
    }
  }
}

#let t-chart = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let c = d.chart
    place(top + left, dx: SX, dy: title-y, el("title", anim: "fade", {
      fit-line(c.title, W - 2 * SX - 400pt, max: 56pt, min: 40pt, field: "chart.title", style: (z, t) => text(font: serif, weight: "bold", size: z, fill: ink, t))
      if opt(c, "unit") != none { h(24pt); text(font: sans, size: 30pt, fill: muted, "单位：" + c.unit) }
    }))
    let n = shown(k, steps, c.points.len())
    let y-top = title-y + 110pt
    place(top + left, dx: SX, dy: y-top, context draw-chart(c, n, W - 2 * SX, floor-y(ctx) - 60pt - y-top, d3: is3d(ctx)))
    source-note(ctx, opt(c, "source"))
  },
)

// ── 大事记（B3）：行距按条数定，整组在内容区里居中；日期栏按最长的日期定宽、不折行；轴线随条目画出。
#let t-timeline = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => context {
    header(ctx)
    title-el(d)
    let es = d.entries
    let n = shown(k, steps, es.len())
    let y-top = content-top(d)
    let y-bottom = floor-y(ctx) - 30pt
    let avail = y-bottom - y-top
    let two = es.len() > 5
    let per-col = if two { calc.quo(es.len() + 1, 2) } else { es.len() }
    let size = if per-col <= 2 { 56pt } else if per-col <= 3 { 52pt } else if per-col <= 4 { 48pt } else { 42pt }
    let pitch = calc.min(avail / per-col, size * 3.9)
    let col-w = if two { (W - 2 * SX - 80pt) / 2 } else { W - 2 * SX }
    let date-size = calc.max(30pt, size * 0.8)
    let date-style(t) = text(font: sans, weight: "bold", size: date-size, fill: red, t)
    let date-w = calc.max(..es.map(e => measure(date-style(e.date)).width))
    let axis-x = 14pt
    let text-x = 52pt + date-w + 36pt
    let text-w = col-w - text-x
    // 整组高度 = 前面几行的行距 + 最高的一条文字，按它在内容区里居中（看起来居中，而不是按行距格子居中）。
    let entry-text(i, e) = fit(e.text, text-w, pitch - 24pt, max: size, min: 30pt, field: "entries[" + str(i) + "].text",
      style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t))
    let tallest = calc.max(..es.enumerate().map(((i, e)) => measure(block(width: text-w, entry-text(i, e))).height))
    let y0 = y-top + calc.max(0pt, (avail - (per-col - 1) * pitch - tallest) / 2)
    let dot-dy = size * 0.36
    for (i, e) in es.enumerate() {
      if i >= n { continue }
      let col = if two { calc.quo(i, per-col) } else { 0 }
      let r = if two { calc.rem(i, per-col) } else { i }
      let x = SX + col * (col-w + 80pt)
      let y = y0 + r * pitch
      el("entry-" + str(i), anim: "up", {
        if r > 0 {
          place(top + left, dx: x + axis-x - 1.5pt, dy: y - pitch + dot-dy + 13pt, rect(width: 3pt, height: pitch - 26pt, fill: faint))
        }
        if is3d(ctx) { iso.cube(x + axis-x, y + dot-dy, 30pt, red) } else {
          place(top + left, dx: x + axis-x - 13pt, dy: y + dot-dy - 13pt, circle(radius: 13pt, fill: red, stroke: 3pt + paper))
        }
        place(top + left, dx: x + 52pt, dy: y + (size - date-size) * 0.4, date-style(e.date))
        place(top + left, dx: x + text-x, dy: y, entry-text(i, e))
      })
    }
  },
)

// ── 各方说法（B3）：卡片高度随内容（各栏同高），整组在内容区里居中。
#let t-voices = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => context {
    header(ctx)
    title-el(d)
    let cs = d.columns
    let n = shown(k, steps, cs.len())
    let m = cs.len()
    let gap = 40pt
    let cw = calc.min(760pt, (W - 2 * SX - gap * (m - 1)) / m)
    let pad = 32pt
    let inner = cw - 2 * pad
    let y-top = content-top(d)
    let y-bottom = floor-y(ctx) - 30pt
    let body(i, c) = {
      fit-line(c.who, inner - (if opt(c, "translated", default: false) { 110pt } else { 0pt }), max: 44pt, min: 30pt, field: "columns[" + str(i) + "].who",
        style: (s, t) => text(font: sans, weight: "bold", size: s, fill: red, t))
      if opt(c, "translated", default: false) { h(14pt); tag("译文", size: 28pt, fill: muted) }
      v(22pt)
      fit(c.says, inner, y-bottom - y-top - 200pt, max: 54pt, min: 30pt, field: "columns[" + str(i) + "].says", style: (s, t) => {
        set par(leading: 0.36em)
        text(font: serif, size: s, fill: ink, t)
      })
      if opt(c, "media") != none {
        v(20pt)
        text(font: sans, size: 26pt, fill: muted, "—— " + c.media)
      }
    }
    let ch = calc.max(..cs.enumerate().map(((i, c)) => measure(block(width: cw, inset: pad, body(i, c))).height))
    let y = y-top + calc.max(0pt, (y-bottom - y-top - ch) / 2)
    let x0 = (W - m * cw - (m - 1) * gap) / 2
    for (i, c) in cs.enumerate() {
      if i >= n { continue }
      if is3d(ctx) {
        place(top + left, dx: x0 + i * (cw + gap), dy: y, el("shadow-" + str(i), anim: "fade", delay: 0.2, iso.float-shadow(cw, ch, rise: 30pt)))
        place(top + left, dx: x0 + i * (cw + gap), dy: y, el("column-" + str(i), anim: "drop",
          iso.slab(cw, ch, depth: 14pt, band: red, inset: pad, body(i, c))))
      } else {
        place(top + left, dx: x0 + i * (cw + gap), dy: y, el("column-" + str(i), anim: "up",
          block(width: cw, height: ch, fill: white.transparentize(15%), inset: pad, stroke: (top: 8pt + red), body(i, c))))
      }
    }
  },
)

// ── 快讯列表：所有条目第一步依次入场；当前一条是红底白字的另一个元素（换步时旧的高亮淡出、这一条变灰）。
#let t-brief-list = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let items = d.items
    let current = shown(k, steps, items.len()) - 1
    place(top + left, dx: SX, dy: SY + 120pt, tag(opt(d, "title", default: "快讯"), size: 36pt))
    let y-top = SY + 210pt
    let row = calc.min(100pt, (floor-y(ctx) - 20pt - y-top) / items.len())
    let size = calc.max(30pt, calc.min(48pt, row * 0.5))
    for (i, it) in items.enumerate() {
      let state = if i == current { "on" } else if i < current { "done" } else { "todo" }
      let key = (on: "highlight-", done: "done-", todo: "item-").at(state) + str(i)
      let on = state == "on"
      let fg = if on { white } else if state == "done" { muted } else { ink }
      let frame(body) = if on and is3d(ctx) {
        iso.slab(W - 2 * SX, row - 10pt, depth: 10pt, fill: red, inset: (x: 24pt), body)
      } else {
        block(width: W - 2 * SX, height: row - 10pt, fill: if on { red } else { none }, inset: (x: 24pt), radius: 3pt, body)
      }
      place(top + left, dx: SX, dy: y-top + i * row, el(key, anim: (on: "wipe", done: "fade", todo: "up").at(state),
        frame(
          align(left + horizon, {
            if opt(it, "place") != none {
              text(font: sans, weight: "bold", size: size * 0.75, fill: if on { white } else { red }, it.place)
              h(20pt)
            }
            box(fit(it.text, 1440pt, row - 14pt, max: size, min: calc.max(28pt, size * 0.8), field: "items[" + str(i) + "].text",
              style: (s, t) => text(font: serif, weight: if on { "bold" } else { "regular" }, size: s, fill: fg, t)))
          }))))
    }
  },
)

#let t-commentary = (
  base: (ctx, d, k) => {
    place(rect(width: W, height: H, fill: paper-deep))
    place(left + top, rect(width: 22pt, height: H, fill: red))
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let n = shown(k, steps, d.points.len())
    place(top + left, dx: SX + 40pt, dy: SY + 140pt, stack(dir: ttb,
      tag("评论", size: 40pt),
      36pt,
      el("title", anim: "fade", fit(d.title, 1600pt, 200pt, max: 80pt, min: 48pt, field: "title", balance: true,
        style: (s, t) => text(font: kai, weight: "medium", size: s, fill: ink, t))),
      40pt,
      ..d.points.slice(0, n).enumerate().map(((i, p)) => {
        el("point-" + str(i), anim: "up", grid(columns: (50pt, 1550pt),
          if is3d(ctx) { box(width: 40pt, height: 48pt, iso.cube(16pt, 30pt, 30pt, red)) } else { text(font: kai, size: 48pt, fill: red, "◆") },
          fit(p, 1550pt, 150pt, max: 56pt, min: 34pt, field: "points[" + str(i) + "]",
            style: (s, t) => text(font: kai, size: s, fill: ink, t))))
        v(24pt)
      }),
    ))
  },
)

// ── 章节卡（Z4）：品牌红擦过，“第几部分”、标题、问题依次出现，进度条推进。
#let t-chapter = (
  base: (ctx, d, k) => place(rect(width: W, height: H, fill: paper-deep)),
  overlay: (ctx, d, k, steps) => {
    el("band", anim: "wipe", {
      place(rect(width: W, height: H, fill: red))
      place(right + horizon, dx: 260pt, image(ctx.icon, width: 1000pt))
      place(right + horizon, dx: 260pt, circle(radius: 502pt, fill: red.transparentize(18%)))
    })
    el("header", anim: "fade", delay: 0.2, header(ctx, on-image: true, badge: false))
    let number = d.number
    let total = opt(d, "total", default: opt(opt(ctx, "chapter"), "total"))
    let mid = (SY + floor-y(ctx)) / 2 - H / 2
    let seg = 90pt
    let gap = 14pt
    place(left + horizon, dx: SX + 40pt, dy: mid, stack(dir: ttb,
      el("number", anim: "fade", delay: 0.3, text(font: sans, weight: "bold", size: 50pt, fill: paper, "第" + cn-num(number) + "部分")),
      16pt,
      el("title", anim: "up", delay: 0.4, fit(d.title, 1250pt, 320pt, max: 136pt, min: 76pt, field: "title", balance: true,
        style: (s, t) => { set par(leading: 0.18em); text(font: serif, weight: "black", size: s, fill: white, t) })),
      if opt(d, "question") != none {
        v(28pt)
        el("question", anim: "up", delay: 0.6, fit(d.question, 1250pt, 130pt, max: 48pt, min: 32pt, field: "question", balance: true,
          style: (s, t) => text(font: sans, size: s, fill: paper, t)))
      },
      if total != none {
        v(56pt)
        box(width: total * (seg + gap), height: 12pt, {
          if is3d(ctx) {
            el("progress", anim: "fade", delay: 0.6, for i in range(total) {
              if i < number - 1 { place(dx: i * (seg + gap), iso.bar3(seg, 12pt, white, depth: 12pt)) } else {
                place(dx: i * (seg + gap), rect(width: seg, height: 12pt, fill: white.transparentize(65%)))
              }
            })
            el("progress-now", anim: "rise", delay: 0.9, place(dx: (number - 1) * (seg + gap), dy: -16pt, iso.bar3(seg, 28pt, white, depth: 12pt)))
          } else {
            el("progress", anim: "fade", delay: 0.6, for i in range(total) {
              place(dx: i * (seg + gap), rect(width: seg, height: 12pt, fill: if i < number - 1 { white } else { white.transparentize(65%) }))
            })
            el("progress-now", anim: "wipe", delay: 0.9, place(dx: (number - 1) * (seg + gap), rect(width: seg, height: 12pt, fill: white)))
          }
        })
      },
    ))
  },
)

// ── 参考来源（B6）：媒体名一栏定宽，标题左对齐、按宽度截断；外文标题可以附中文说明；本报的稿件合并成
// 一行；条目多时分页（每步一页，每页 ceil(行数 / 步数) 行）。
#let source-rows(ctx, es) = {
  let own = es.filter(e => e.media == ctx.brand)
  let rows = ()
  let merged = false
  for e in es {
    if e.media == ctx.brand and own.len() > 1 {
      if not merged {
        let parts = str(ctx.date).split("-")
        let label = if parts.len() == 3 { str(int(parts.at(1))) + "月" + str(int(parts.at(2))) + "日，" } else { "" }
        rows.push((media: ctx.brand, title: label + str(own.len()) + "篇", note: none, own: true))
        merged = true
      }
    } else {
      rows.push((media: e.media, title: e.title, note: opt(e, "note"), own: false))
    }
  }
  rows
}
#let t-sources = (
  base: (ctx, d, k) => paper-base(ctx: ctx),
  overlay: (ctx, d, k, steps) => context {
    header(ctx)
    place(top + left, dx: SX, dy: SY + 120pt, tag("参考来源", size: 36pt))
    let rows = source-rows(ctx, d.entries)
    let per = calc.max(1, calc.ceil(rows.len() / calc.max(1, steps)))
    let pg = calc.min(k, calc.ceil(rows.len() / per)) - 1
    let pages = calc.ceil(rows.len() / per)
    if pages > 1 {
      place(top + right, dx: -SX, dy: SY + 126pt, el("page-" + str(pg + 1), anim: "fade",
        text(font: sans, size: 28pt, fill: muted, str(pg + 1) + " / " + str(pages))))
    }
    let mine = rows.slice(pg * per, calc.min(rows.len(), (pg + 1) * per))
    let y-top = SY + 220pt
    let avail = floor-y(ctx) - 20pt - y-top
    let weight = mine.map(r => if r.note != none { 1.7 } else { 1 }).sum(default: 1)
    let u = calc.min(96pt, avail / weight)
    let size = calc.max(28pt, calc.min(44pt, u * 0.56))
    let media-style(z, t) = text(font: sans, weight: "bold", size: z, fill: red, t)
    let mw = calc.min(480pt, calc.max(..rows.map(r => measure(media-style(size, r.media)).width)))
    let tw = W - 2 * SX - mw - 40pt
    let y = y-top
    for (j, r) in mine.enumerate() {
      let i = pg * per + j
      let rh = if r.note != none { u * 1.7 } else { u }
      place(top + left, dx: SX, dy: y, el("row-" + str(i), anim: "up", box(width: W - 2 * SX, height: rh,
        grid(columns: (mw, tw), column-gutter: 40pt, align: (left + top, left + top),
          fit-line(r.media, mw, max: size, min: 28pt, field: "entries[" + str(i) + "].media", style: media-style),
          {
            fit-line(r.title, tw, max: size, min: 28pt, field: "entries[" + str(i) + "].title",
              style: (z, t) => text(font: serif, weight: if r.own { "bold" } else { "regular" }, size: z, fill: ink, t))
            if r.note != none {
              v(u * 0.12)
              fit-line(r.note, tw, max: 28pt, min: 28pt, field: "entries[" + str(i) + "].note",
                style: (z, t) => text(font: sans, size: z, fill: muted, t))
            }
          },
        ))))
      y += rh
    }
  },
)

// ── 片尾（Z3）：左边图标、品牌与结束语，右边逐条列出说明要点（数据的 notes 之后接 ctx.credits），
// 最后是人工智能提示。
#let t-outro = (
  base: (ctx, d, k) => {
    paper-base(accent: false, ctx: ctx)
    if not is3d(ctx) { watermark(ctx, size: 1000pt, dx: -620pt, dy: 260pt, alpha: 94%) }
    place(top + left, rect(width: W, height: 14pt, fill: red))
    place(bottom + left, rect(width: W, height: 14pt, fill: red))
  },
  overlay: (ctx, d, k, steps) => {
    let mid = (SY + floor-y(ctx)) / 2 - H / 2
    place(left + horizon, dx: SX + 40pt, dy: mid, stack(dir: ttb,
      el("icon", anim: "scale", delay: 0.1, image(ctx.icon, height: 230pt)),
      22pt,
      el("brand", anim: "wipe", delay: 0.3, text(font: serif, weight: "black", size: 96pt, fill: red, ctx.brand)),
      20pt,
      el("text", anim: "up", delay: 0.4, fit(d.text, 640pt, 200pt, max: 72pt, min: 44pt, field: "text", balance: true,
        style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t))),
      40pt,
      el("ai", anim: "fade", delay: 1.6, ai-box(ctx, size: 32pt)),
    ))
    let notes = opt(d, "notes", default: ()) + opt(ctx, "credits", default: ())
    if notes.len() > 0 {
      let x = 860pt
      let w = W - SX - x
      let avail = floor-y(ctx) - SY - 120pt
      let size = if notes.len() <= 8 { 36pt } else { 32pt }
      place(left + horizon, dx: x, dy: mid, stack(dir: ttb,
        el("notes-title", anim: "fade", delay: 0.6, text(font: sans, weight: "bold", size: 32pt, fill: red, "节目说明")),
        26pt,
        el("notes-rule", anim: "wipe", delay: 0.6, rect(width: w, height: 3pt, fill: red.transparentize(40%))),
        ..notes.enumerate().map(((i, t)) => {
          v(if i == 0 { 28pt } else { 18pt })
          el("note-" + str(i), anim: "up", delay: 0.7 + 0.1 * i, grid(columns: (30pt, w - 30pt), align: (left + top, left + top),
            text(font: sans, size: size, fill: red, "·"),
            fit(t, w - 30pt, avail / notes.len() * 1.4, max: size, min: 28pt, field: (if i < opt(d, "notes", default: ()).len() { "notes[" + str(i) + "]" } else { "credits[" + str(i - opt(d, "notes", default: ()).len()) + "]" }),
              style: (s, t) => text(font: sans, size: s, fill: ink, t))))
        }),
      ))
    }
  },
)

// 纸模沙盘风格的地图：整幅地图按原样缩到 90%，裱在一块有厚度的板上，放在桌面上。画法（界线、注记）一点不改，
// 只是整体等比缩放；标注点按同样的比例换算位置，画成图钉。
#let map-board = 0.9
#let map-origin = ((W - W * map-board) / 2, (H - H * map-board) / 2 - 6pt)
#let t-map = (
  base: (ctx, d, k) => {
    import "lib/mapdraw.typ": draw-map
    let m = d.map
    if is3d(ctx) {
      let (ox, oy) = map-origin
      let (w, h) = (W * map-board, H * map-board)
      place(rect(width: W, height: H, fill: iso.table-fill))
      place(top + left, dx: ox, dy: oy, iso.float-shadow(w, h, rise: 26pt, radius: 2pt))
      place(top + left, dx: ox, dy: oy, iso.slab(w, h, depth: 14pt, fill: paper, block(width: w, height: h, clip: true,
        draw-map(json(m.view_file), highlight: opt(m, "highlight", default: ()), pins: (), width: w, height: h))))
    } else {
      draw-map(json(m.view_file), highlight: opt(m, "highlight", default: ()), pins: (), width: W, height: H)
    }
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let m = d.map
    let pins = opt(m, "pins", default: ())
    let n = shown(k, steps, pins.len())
    for (i, p) in pins.slice(0, n).enumerate() {
      if is3d(ctx) {
        let x = map-origin.at(0) + p.x * 1pt * map-board
        let y = map-origin.at(1) + p.y * 1pt * map-board
        el("pin-" + str(i), anim: "drop", {
          place(top + left, dx: x - 4pt, dy: y - 5pt, ellipse(width: 22pt, height: 10pt, fill: iso.shade.transparentize(70%)))
          place(top + left, curve(stroke: 3.5pt + rgb("#5a5050"), curve.move((x, y)), curve.line((x, y - 34pt))))
          place(top + left, dx: x - 15pt, dy: y - 49pt, circle(radius: 15pt, fill: red, stroke: 2pt + iso.dark(red, 0.4)))
          place(top + left, dx: x - 8pt, dy: y - 43pt, circle(radius: 4.5pt, fill: white.transparentize(45%)))
          place(top + left, dx: x + 24pt, dy: y - 62pt, box(fill: white.transparentize(10%), inset: (x: 10pt, y: 4pt), radius: 3pt, text(font: sans, weight: "bold", size: 34pt, fill: ink, p.label)))
        })
      } else {
        el("pin-" + str(i), anim: "scale", {
          place(top + left, dx: p.x * 1pt - 14pt, dy: p.y * 1pt - 14pt, circle(radius: 14pt, fill: red, stroke: 4pt + white))
          place(top + left, dx: p.x * 1pt + 22pt, dy: p.y * 1pt - 26pt, box(fill: white.transparentize(10%), inset: (x: 10pt, y: 4pt), radius: 3pt, text(font: sans, weight: "bold", size: 34pt, fill: ink, p.label)))
        })
      }
    }
    if opt(d, "title") != none {
      place(bottom + left, dx: SX, dy: -(H - floor-y(ctx)) - 20pt, el("title", anim: "wipe", block(fill: paper.transparentize(5%), inset: (x: 30pt, y: 18pt), stroke: (left: 12pt + red), text(font: serif, weight: "bold", size: 54pt, fill: ink, d.title))))
    }
  },
)

#let registry = (
  "opening": t-opening,
  "front-page": t-front-page,
  "teasers": t-teasers,
  "anchor": t-anchor,
  "segment": t-segment,
  "story": t-story,
  "map": t-map,
  "figures": t-figures,
  "quote": t-quote,
  "chart": t-chart,
  "timeline": t-timeline,
  "voices": t-voices,
  "brief-list": t-brief-list,
  "commentary": t-commentary,
  "chapter": t-chapter,
  "sources": t-sources,
  "outro": t-outro,
)

// 入口：按 layer 出底图层、文字层或逐元素的图层（lib/elements.typ）。
#let scene(s) = {
  let layer = zz-layer
  let t = registry.at(s.template)
  set page(width: W, height: H, margin: 0pt, fill: if layer == "base" { paper } else { none })
  set text(font: serif, lang: "zh", region: "cn", fill: ink, top-edge: 0.88em, bottom-edge: -0.12em)
  set par(justify: false, leading: 0.32em, linebreaks: "simple")
  show: zh-rules
  let overlay(k) = {
    [#metadata((step: k)) <zz-page>]
    (t.overlay)(s.ctx, s.data, k, s.steps)
  }
  if layer == "base" {
    for k in range(1, s.base_pages + 1) {
      if k > 1 { pagebreak() }
      (t.base)(s.ctx, s.data, k)
    }
  } else if layer == "parts" {
    zz-parts(s.steps, overlay)
  } else {
    // overlay 与 elements：每步一页。
    for k in range(1, s.steps + 1) {
      if k > 1 { pagebreak() }
      overlay(k)
    }
  }
}

// 烧进画面的字幕（Z1）：每条一页，整幅透明底，画在底部的字幕带里（底边往上 150pt 以内）。
// 底条 70% 不透明，白字在任何画面上的对比度都在 4.5:1 以上。
#let subtitles(s) = {
  set page(width: W, height: H, margin: 0pt, fill: none)
  set text(font: sans, lang: "zh", region: "cn")
  show: zh-rules
  for (i, cue) in s.cues.enumerate() {
    if i > 0 { pagebreak() }
    place(bottom + center, dy: -48pt, box(fill: black.transparentize(30%), inset: (x: 28pt, y: 12pt), radius: 6pt,
      text(size: 48pt, fill: white, top-edge: "ascender", bottom-edge: "descender", cue)))
  }
}

// 封面（B9）：本期片名最醒目，配本期主图；节目名与日期小一号。
#let cover(s) = {
  set page(width: W, height: H, margin: 0pt, fill: paper)
  set text(font: serif, lang: "zh", region: "cn", fill: ink, top-edge: 0.88em, bottom-edge: -0.12em)
  set par(leading: 0.3em, linebreaks: "simple")
  show: zh-rules
  let img = opt(s, "image")
  let on-image = img != none
  if on-image {
    place(photo(img, W, H))
    place(bottom + left, rect(width: W, height: H * 0.6, fill: gradient.linear(black.transparentize(100%), black.transparentize(25%), angle: 90deg)))
  } else {
    if is3d(s) {
      place(rect(width: W, height: H, fill: iso.table-fill))
      let pr = iso.proj(1520pt, 150pt, 40pt)
      let (cx, cy, w) = iso.pedestal-top(pr)
      iso.pedestal-base(pr)
      iso.pedestal-cap(pr)
      iso.on-top(cx, cy, w * 0.86, image(s.icon, width: w * 0.86, height: w * 0.86, fit: "contain"))
    }
    place(bottom + left, rect(width: W, height: 14pt, fill: red))
  }
  let fg = if on-image { white } else { ink }
  place(top + left, dx: SX, dy: SY, box(height: 64pt, {
    box(image(s.icon, height: 64pt), baseline: 30%)
    h(16pt)
    text(font: serif, weight: "bold", size: 38pt, fill: if on-image { white } else { red }, s.brand)
    h(20pt)
    text(font: sans, size: 30pt, fill: fg, opt(s, "program", default: ""))
  }))
  place(bottom + left, dx: SX, dy: -SY - 20pt, block(width: W - 2 * SX, {
    fit(s.title, W - 2 * SX, 300pt, max: 120pt, min: 72pt, field: "title", balance: true, style: (z, t) => text(font: serif, weight: "black", size: z, fill: fg, t))
    v(18pt)
    text(font: sans, size: 34pt, fill: fg, s.date_label)
  }))
}
