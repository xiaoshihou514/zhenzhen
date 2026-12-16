// 真真的画面模板（V2、V3、V4、V5）。
//
// 每个画面由 Zig 生成一份很短的 scene.typ，读入同目录的 scene.json，再调用这里的 `scene`：
//   --input layer=base     底图层：可以缓推缓拉，一页（或每步一页，见模板目录的 base_per_step）
//   --input layer=overlay  文字层：透明底，每步一页，叠在底图上不动
// 页面是 1920pt×1080pt；文字层用 --ppi 72 出 1920×1080，底图层用更高的 ppi 给运镜留余量。
// 文字放不下时取字号范围内放得下的最大字号；到下限仍放不下就截断，并记一条 <zz-overflow> 元数据。
// 稿件文字一律以字符串放进画面，不当作 Typst 标记解析。

#let serif = ("Source Han Serif",)
#let sans = ("Microsoft YaHei", "Source Han Serif")
#let kai = ("LXGW WenKai", "Source Han Serif")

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

// ───────────────────────────── 文字适配 ─────────────────────────────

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

// 在 w×h 的框里放一段文字：取 [min, max] 里放得下的最大字号；放不下就截断并记“溢出”。
// style(size, s) 返回排好版的内容。
#let fit(s, w, h, max: 60pt, min: 28pt, field: "", style: (size, s) => text(size: size, s)) = context {
  let steps = 20
  let sizes = range(0, steps + 1).map(i => max - (max - min) * i / steps)
  let fits(size, t) = measure(block(width: w, style(size, t))).height <= h
  let chosen = largest-fitting(sizes, z => fits(z, s))
  if chosen != none {
    block(width: w, style(chosen, s))
  } else {
    let cs = s.clusters()
    let k = largest-fitting(range(cs.len(), 0, step: -1), k => fits(min, cs.slice(0, k).join() + "…"))
    [#metadata(field) <zz-overflow>]
    block(width: w, style(min, if k == none { "…" } else { cs.slice(0, k).join() + "…" }))
  }
}

// 第 k 步（从 1 起）、共 steps 步、n 项时显示前几项（与 Zig 侧的 shownItems 相同）。
#let shown(k, steps, n) = if steps == 0 or n == 0 { n } else { calc.min(n, calc.quo(k * n + steps - 1, steps)) }

#let opt(d, key, default: none) = if type(d) == dictionary { d.at(key, default: default) } else { default }

// ───────────────────────────── 公共部件 ─────────────────────────────

// 红底白字的小标签。
#let tag(s, size: 26pt, fill: red, color: white) = box(
  fill: fill, inset: (x: 0.5em, y: 0.22em), radius: 2pt, baseline: 0.2em,
  text(font: sans, weight: "bold", size: size, fill: color, top-edge: "ascender", bottom-edge: "descender", s),
)

// 左上角报头图标与“東亞視界”，右上角日期（V3）。on-image 为真时用白字。
#let header(ctx, on-image: false) = {
  let fg = if on-image { white } else { red }
  let sub = if on-image { white.transparentize(10%) } else { muted }
  place(top + left, dx: SX, dy: SY, box(height: 64pt, {
    box(image(ctx.icon, height: 64pt), baseline: 30%)
    h(16pt)
    text(font: serif, weight: "bold", size: 38pt, fill: fg, ctx.brand)
    if opt(ctx, "program") != none {
      h(14pt)
      box(baseline: -4pt, line(length: 30pt, angle: 90deg, stroke: 2pt + fg.transparentize(40%)))
      h(14pt)
      text(font: sans, size: 26pt, fill: sub, ctx.program)
    }
  }))
  place(top + right, dx: -SX, dy: SY + 14pt, text(font: sans, size: 28pt, fill: sub, ctx.date_label))
}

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

// 浅底、细网纹的底图。
#let paper-base(accent: true) = {
  place(rect(width: W, height: H, fill: paper))
  if accent {
    place(bottom + left, rect(width: W, height: 10pt, fill: red))
  }
}

// 半透明的图标水印（Typst 的图片不能设透明度，用浅底盖一层）。
#let watermark(ctx, size: 760pt, dx: 0pt, dy: 0pt, alpha: 86%) = {
  place(center + horizon, dx: dx, dy: dy, {
    image(ctx.icon, width: size)
    place(center + horizon, circle(radius: size / 2 + 2pt, fill: paper.transparentize(100% - alpha)))
  })
}

#let ai-box(ctx, size: 28pt, on-dark: false) = box(
  stroke: 1.5pt + (if on-dark { white } else { red }), inset: (x: 18pt, y: 10pt), radius: 3pt,
  text(font: sans, size: size, fill: if on-dark { white } else { red }, ctx.ai_label),
)

// 页脚的来源说明。
#let source-note(s, on-image: false) = if s != none and s != "" {
  place(bottom + left, dx: SX, dy: -SY, text(font: sans, size: 22pt, fill: if on-image { white } else { muted }, "来源：" + s))
}

// ───────────────────────────── 各模板 ─────────────────────────────
// 每个模板有 base(ctx, d, k) 与 overlay(ctx, d, k, steps) 两部分。

#let t-opening = (
  base: (ctx, d, k) => {
    paper-base(accent: false)
    place(top + left, rect(width: W, height: 14pt, fill: red))
    place(bottom + left, rect(width: W, height: 14pt, fill: red))
    watermark(ctx, size: 1100pt, dx: 560pt, dy: 120pt, alpha: 90%)
  },
  overlay: (ctx, d, k, steps) => {
    place(left + horizon, dx: SX + 40pt, dy: -40pt, {
      box(image(ctx.icon, height: 300pt))
      v(10pt)
      text(font: serif, weight: "black", size: 120pt, fill: red, ctx.brand)
      v(-10pt)
      fit(d.program, 1100pt, 120pt, max: 84pt, min: 48pt, field: "program", style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t))
      if opt(d, "subtitle") != none {
        v(6pt)
        fit(d.subtitle, 1100pt, 60pt, max: 40pt, min: 26pt, field: "subtitle", style: (s, t) => text(font: sans, size: s, fill: muted, t))
      }
      v(14pt)
      text(font: sans, size: 36pt, fill: muted, ctx.date_label)
    })
    place(bottom + left, dx: SX + 40pt, dy: -SY - 30pt, ai-box(ctx, size: 30pt))
  },
)

#let t-front-page = (
  base: (ctx, d, k) => {
    place(rect(width: W, height: H, fill: paper-deep))
    let img = d.page
    let h = H - 2 * SY - 40pt
    let iw = opt(img, "width", default: 1000)
    let ih = opt(img, "height", default: 1400)
    let w = h * iw / ih
    place(center + horizon, dx: 6pt, dy: 8pt, rect(width: w, height: h, fill: black.transparentize(80%)))
    place(center + horizon, block(width: w, height: h, clip: true, image(img.file, width: w, height: h, fit: "cover")))
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(bottom + left, dx: SX, dy: -SY - 20pt, tag(opt(d, "caption", default: "本期头版"), size: 34pt))
  },
)

#let t-teasers = (
  base: (ctx, d, k) => { paper-base(); watermark(ctx, size: 900pt, dx: 640pt, dy: 160pt, alpha: 93%) },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(top + left, dx: SX, dy: SY + 120pt, tag("本期提要", size: 34pt))
    let items = d.items
    let n = shown(k, steps, items.len())
    let row-h = 210pt
    place(top + left, dx: SX, dy: SY + 210pt, stack(dir: ttb, spacing: 26pt, ..items.slice(0, n).enumerate().map(((i, it)) => {
      let has-img = opt(it, "image") != none
      let text-w = if has-img { 1300pt } else { 1680pt }
      grid(columns: (90pt, text-w, auto), column-gutter: 24pt, align: (center + horizon, left + horizon, right + horizon),
        box(circle(radius: 36pt, fill: if i + 1 == n { red } else { red.transparentize(30%) }, align(center + horizon, text(font: sans, weight: "bold", size: 40pt, fill: white, str(i + 1))))),
        box(height: row-h, align(left + horizon, fit(it.text, text-w, row-h, max: 56pt, min: 34pt, field: "items[" + str(i) + "].text", style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t)))),
        if has-img { box(width: 330pt, height: row-h - 24pt, clip: true, radius: 4pt, image(it.image.file, width: 330pt, height: row-h - 24pt, fit: "cover")) },
      )
    })))
  },
)

#let t-anchor = (
  base: (ctx, d, k) => {
    paper-base()
    place(left + horizon, dx: 140pt, dy: 40pt, {
      image(ctx.icon, width: 620pt)
    })
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(top + left, dx: 860pt, dy: 300pt, {
      tag(d.section, size: 40pt)
      v(36pt)
      if opt(d, "text") != none {
        fit(d.text, 960pt, 420pt, max: 60pt, min: 34pt, field: "text", style: (s, t) => {
          set par(leading: 0.6em)
          text(font: serif, weight: "bold", size: s, fill: ink, t)
        })
      }
    })
  },
)

#let story-image(d, k) = {
  let imgs = (d.image,) + opt(d, "images", default: ()).map(x => x.image)
  imgs.at(calc.min(k, imgs.len()) - 1)
}

#let t-story = (
  base: (ctx, d, k) => photo(story-image(d, k), W, H),
  overlay: (ctx, d, k, steps) => {
    // 顶部渐暗，保证报头在图片上看得清。
    place(top + left, rect(width: W, height: 200pt, fill: gradient.linear(black.transparentize(45%), black.transparentize(100%), angle: 90deg)))
    header(ctx, on-image: true)
    let img = story-image(d, k)
    // 下方字幕条。
    let bar-h = 150pt
    place(bottom + left, dx: SX, dy: -SY - 30pt, block(width: W - 2 * SX, {
      grid(columns: (14pt, 1fr), rect(width: 14pt, height: bar-h, fill: red),
        block(width: 100%, height: bar-h, fill: paper.transparentize(6%), inset: (x: 34pt), align(left + horizon, {
          if opt(d, "label") != none { tag(d.label, size: 30pt); h(18pt) }
          if opt(d, "place") != none { text(font: sans, weight: "bold", size: 34pt, fill: red, d.place); h(22pt) }
          box(fit(d.title, 1300pt, bar-h - 30pt, max: 66pt, min: 40pt, field: "title", style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t)))
        })),
      )
    }))
    if opt(img, "credit") != none {
      place(bottom + right, dx: -SX, dy: -SY - bar-h - 46pt, text(font: sans, size: 22pt, fill: white, "图片：" + img.credit))
    }
  },
)

#let t-figures = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    if opt(d, "title") != none { place(top + left, dx: SX, dy: SY + 130pt, text(font: serif, weight: "bold", size: 56pt, fill: ink, d.title)) }
    let items = d.items
    let n = shown(k, steps, items.len())
    let cols = items.len()
    let gap = 48pt
    let cw = (W - 2 * SX - gap * (cols - 1)) / cols
    place(left + horizon, dx: SX, dy: 40pt, grid(columns: (cw,) * cols, column-gutter: gap,
      ..items.enumerate().map(((i, it)) => if i < n {
        block(width: cw, height: 520pt, fill: white.transparentize(30%), stroke: (top: 8pt + red), inset: 36pt, {
          fit(it.value, cw - 72pt, 200pt, max: 132pt, min: 60pt, field: "items[" + str(i) + "].value", style: (s, t) => text(font: serif, weight: "black", size: s, fill: red, t))
          v(24pt)
          fit(it.label, cw - 72pt, 130pt, max: 46pt, min: 30pt, field: "items[" + str(i) + "].label", style: (s, t) => text(font: serif, weight: "bold", size: s, fill: ink, t))
          if opt(it, "note") != none {
            v(16pt)
            fit(it.note, cw - 72pt, 90pt, max: 30pt, min: 22pt, field: "items[" + str(i) + "].note", style: (s, t) => text(font: sans, size: s, fill: muted, t))
          }
        })
      } else { block(width: cw, height: 520pt) })
    ))
    source-note(opt(d, "source"))
  },
)

#let t-quote = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(left + horizon, dx: SX + 20pt, dy: -150pt, text(font: serif, weight: "black", size: 300pt, fill: red.transparentize(20%), "“"))
    place(left + horizon, dx: SX + 220pt, dy: 40pt, {
      fit(d.text, 1380pt, 420pt, max: 64pt, min: 36pt, field: "text", style: (s, t) => {
        set par(leading: 0.62em)
        text(font: serif, weight: "bold", size: s, fill: ink, t)
      })
      v(40pt)
      let who = "—— " + d.speaker + (if opt(d, "role") != none { "（" + d.role + "）" } else { "" })
      text(font: sans, size: 36pt, fill: ink, who)
      if opt(d, "media") != none { h(20pt); text(font: sans, size: 30pt, fill: muted, d.media) }
      if opt(d, "translated", default: false) { h(24pt); tag("译文", size: 26pt, fill: muted) }
    })
  },
)

#let fmt-num(v) = {
  let r = calc.round(v, digits: 2)
  if r == calc.round(r) { str(int(r)) } else { str(r) }
}

#let draw-chart(c, n, cw, ch) = {
  let pts = c.points
  let shown-pts = pts.slice(0, n)
  let vmax = calc.max(..pts.map(p => p.value), 0)
  let vmin = calc.min(..pts.map(p => p.value), 0)
  let span = if vmax - vmin == 0 { 1 } else { vmax - vmin }
  if c.type == "bar" or c.type == "compare" {
    let label-w = 300pt
    let bar-w = cw - label-w - 200pt
    let row = calc.min(130pt, ch / pts.len())
    // 条少时整组在图区里上下居中，不全挤在顶上。
    box(width: cw, height: ch, align(horizon, stack(dir: ttb, spacing: 0pt, ..pts.enumerate().map(((i, p)) => {
      let len = if vmax > 0 { bar-w * calc.max(p.value, 0) / vmax } else { 0pt }
      box(height: row, width: cw, if i < n {
        grid(columns: (label-w, bar-w + 200pt), align: (right + horizon, left + horizon), column-gutter: 24pt,
          text(font: sans, size: calc.min(40pt, row * 0.42), fill: ink, p.label),
          // 数值与条的中线对齐（行内放置时会落在条的底边上）。
          grid(columns: (auto, auto), align: horizon, column-gutter: 16pt,
            box(width: calc.max(len, 4pt), height: row * 0.62, fill: if i == n - 1 { red } else { red.transparentize(35%) }),
            text(font: serif, weight: "bold", size: calc.min(44pt, row * 0.45), fill: ink, top-edge: "cap-height", bottom-edge: "baseline", fmt-num(p.value)),
          ),
        )
      })
    }))))
  } else {
    // 折线：横轴是标签，纵轴从最小值到最大值留一点余量。
    let pad = 60pt
    let x(i) = pad + (cw - 2 * pad) * (if pts.len() > 1 { i / (pts.len() - 1) } else { 0.5 })
    let y(v) = ch - pad - (ch - 2 * pad) * (v - vmin) / span
    box(width: cw, height: ch, {
      place(line(start: (pad, ch - pad), end: (cw - pad, ch - pad), stroke: 2pt + faint))
      for (i, p) in pts.enumerate() {
        place(top + left, dx: x(i) - 80pt, dy: ch - pad + 14pt, box(width: 160pt, align(center, text(font: sans, size: 26pt, fill: muted, p.label))))
      }
      if n >= 2 {
        let path = shown-pts.enumerate().map(((i, p)) => (x(i), y(p.value)))
        place(curve(stroke: 6pt + red, curve.move(path.first()), ..path.slice(1).map(q => curve.line(q))))
      }
      for (i, p) in shown-pts.enumerate() {
        place(top + left, dx: x(i) - 12pt, dy: y(p.value) - 12pt, circle(radius: 12pt, fill: red))
        place(top + left, dx: x(i) - 100pt, dy: y(p.value) - 66pt, box(width: 200pt, align(center, text(font: serif, weight: "bold", size: 34pt, fill: ink, fmt-num(p.value)))))
      }
    })
  }
}

#let t-chart = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let c = d.chart
    place(top + left, dx: SX, dy: SY + 120pt, {
      text(font: serif, weight: "bold", size: 56pt, fill: ink, c.title)
      if opt(c, "unit") != none { h(24pt); text(font: sans, size: 30pt, fill: muted, "单位：" + c.unit) }
    })
    let n = shown(k, steps, c.points.len())
    place(top + left, dx: SX, dy: SY + 230pt, draw-chart(c, n, W - 2 * SX, H - 2 * SY - 330pt))
    source-note(opt(c, "source"))
  },
)

#let t-timeline = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let es = d.entries
    let n = shown(k, steps, es.len())
    let top-y = SY + 130pt
    if opt(d, "title") != none {
      place(top + left, dx: SX, dy: top-y, text(font: serif, weight: "bold", size: 54pt, fill: ink, d.title))
      top-y += 90pt
    }
    let avail = H - top-y - SY - 40pt
    let two = es.len() > 5
    let per-col = if two { calc.quo(es.len() + 1, 2) } else { es.len() }
    let row = avail / per-col
    let col-w = if two { (W - 2 * SX - 60pt) / 2 } else { W - 2 * SX }
    let size = calc.min(44pt, row * 0.36)
    for (i, e) in es.enumerate() {
      if i >= n { continue }
      let col = if two { calc.quo(i, per-col) } else { 0 }
      let r = if two { calc.rem(i, per-col) } else { i }
      let x = SX + col * (col-w + 60pt)
      let y = top-y + r * row
      let current = i == n - 1
      place(top + left, dx: x, dy: y, box(width: col-w, height: row, {
        place(left + top, dx: 14pt, dy: 0pt, line(length: row, angle: 90deg, stroke: 3pt + faint))
        place(left + top, dx: 2pt, dy: 10pt, circle(radius: 13pt, fill: if current { red } else { faint }))
        place(left + top, dx: 52pt, dy: 0pt, grid(columns: (340pt, col-w - 410pt), column-gutter: 18pt,
          text(font: sans, weight: "bold", size: size * 0.9, fill: if current { red } else { muted }, e.date),
          fit(e.text, col-w - 410pt, row - 12pt, max: size, min: calc.max(22pt, size * 0.6), field: "entries[" + str(i) + "].text", style: (s, t) => text(font: serif, weight: if current { "bold" } else { "regular" }, size: s, fill: ink, t)),
        ))
      }))
    }
  },
)

#let t-voices = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let cs = d.columns
    let n = shown(k, steps, cs.len())
    let top-y = SY + 130pt
    if opt(d, "title") != none {
      place(top + left, dx: SX, dy: top-y, text(font: serif, weight: "bold", size: 54pt, fill: ink, d.title))
      top-y += 100pt
    }
    let gap = 36pt
    let cw = (W - 2 * SX - gap * (cs.len() - 1)) / cs.len()
    let ch = H - top-y - SY - 40pt
    place(top + left, dx: SX, dy: top-y, grid(columns: (cw,) * cs.len(), column-gutter: gap,
      ..cs.enumerate().map(((i, c)) => if i < n {
        block(width: cw, height: ch, fill: white.transparentize(25%), inset: 30pt, stroke: (top: 8pt + (if i == n - 1 { red } else { faint })), {
          text(font: sans, weight: "bold", size: 40pt, fill: red, c.who)
          if opt(c, "translated", default: false) { h(12pt); tag("译文", size: 22pt, fill: muted) }
          v(20pt)
          fit(c.says, cw - 60pt, ch - 200pt, max: 46pt, min: 26pt, field: "columns[" + str(i) + "].says", style: (s, t) => {
            set par(leading: 0.6em)
            text(font: serif, size: s, fill: ink, t)
          })
          if opt(c, "media") != none { place(bottom + left, text(font: sans, size: 24pt, fill: muted, c.media)) }
        })
      } else { block(width: cw, height: ch) })
    ))
  },
)

#let t-brief-list = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let items = d.items
    let current = shown(k, steps, items.len()) - 1
    place(top + left, dx: SX, dy: SY + 120pt, tag(opt(d, "title", default: "快讯"), size: 36pt))
    let top-y = SY + 210pt
    let row = calc.min(96pt, (H - top-y - SY - 30pt) / items.len())
    let size = calc.min(48pt, row * 0.5)
    for (i, it) in items.enumerate() {
      let on = i == current
      let done = i < current
      place(top + left, dx: SX, dy: top-y + i * row, block(width: W - 2 * SX, height: row - 10pt, fill: if on { red } else { none }, inset: (x: 24pt), radius: 3pt,
        align(left + horizon, {
          if opt(it, "place") != none { text(font: sans, weight: "bold", size: size * 0.75, fill: if on { white } else { red }, it.place); h(20pt) }
          box(fit(it.text, 1400pt, row - 14pt, max: size, min: size * 0.7, field: "items[" + str(i) + "].text", style: (s, t) => text(font: serif, weight: if on { "bold" } else { "regular" }, size: s, fill: if on { white } else if done { muted } else { ink }, t)))
        })))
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
    place(top + left, dx: SX + 40pt, dy: SY + 140pt, {
      tag("评论", size: 40pt)
      v(36pt)
      fit(d.title, 1600pt, 180pt, max: 80pt, min: 48pt, field: "title", style: (s, t) => text(font: kai, weight: "medium", size: s, fill: ink, t))
      v(40pt)
      let n = shown(k, steps, d.points.len())
      for (i, p) in d.points.slice(0, n).enumerate() {
        grid(columns: (50pt, 1550pt), text(font: kai, size: 48pt, fill: red, "◆"),
          fit(p, 1550pt, 150pt, max: 56pt, min: 32pt, field: "points[" + str(i) + "]", style: (s, t) => text(font: kai, size: s, fill: ink, t)))
        v(24pt)
      }
    })
  },
)

#let t-chapter = (
  base: (ctx, d, k) => {
    place(rect(width: W, height: H, fill: red))
    place(right + horizon, dx: 260pt, image(ctx.icon, width: 1000pt))
    place(right + horizon, dx: 260pt, circle(radius: 502pt, fill: red.transparentize(18%)))
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx, on-image: true)
    let cn = ("一", "二", "三", "四", "五", "六", "七", "八", "九")
    place(left + horizon, dx: SX + 40pt, {
      text(font: sans, weight: "bold", size: 48pt, fill: paper, "第" + cn.at(d.number - 1) + "部分")
      v(10pt)
      fit(d.title, 1200pt, 180pt, max: 130pt, min: 70pt, field: "title", style: (s, t) => text(font: serif, weight: "black", size: s, fill: white, t))
      if opt(d, "question") != none {
        v(24pt)
        fit(d.question, 1200pt, 120pt, max: 46pt, min: 30pt, field: "question", style: (s, t) => text(font: sans, size: s, fill: paper, t))
      }
      if opt(d, "total") != none {
        v(50pt)
        for i in range(d.total) {
          box(rect(width: 80pt, height: 10pt, fill: if i < d.number { white } else { white.transparentize(65%) }))
          h(12pt)
        }
      }
    })
  },
)

#let t-sources = (
  base: (ctx, d, k) => paper-base(),
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    place(top + left, dx: SX, dy: SY + 120pt, tag("参考来源", size: 36pt))
    let es = d.entries
    let two = es.len() > 7
    let per = if two { calc.quo(es.len() + 1, 2) } else { es.len() }
    let cw = if two { (W - 2 * SX - 60pt) / 2 } else { W - 2 * SX }
    let row = calc.min(96pt, (H - SY - 260pt - SY) / per)
    for (i, e) in es.enumerate() {
      let col = calc.quo(i, per)
      let r = calc.rem(i, per)
      place(top + left, dx: SX + col * (cw + 60pt), dy: SY + 220pt + r * row, box(width: cw, height: row, align(left + horizon, {
        text(font: sans, weight: "bold", size: 28pt, fill: red, e.media)
        h(18pt)
        box(fit(e.title, cw - 260pt, row - 8pt, max: 30pt, min: 20pt, field: "entries[" + str(i) + "].title", style: (s, t) => text(font: serif, size: s, fill: ink, t)))
      })))
    }
  },
)

#let t-outro = (
  base: (ctx, d, k) => {
    paper-base(accent: false)
    place(top + left, rect(width: W, height: 14pt, fill: red))
    place(bottom + left, rect(width: W, height: 14pt, fill: red))
  },
  overlay: (ctx, d, k, steps) => {
    place(center + horizon, dy: -40pt, align(center, {
      image(ctx.icon, height: 260pt)
      v(20pt)
      text(font: serif, weight: "black", size: 72pt, fill: red, ctx.brand)
      v(10pt)
      fit(d.text, 1400pt, 100pt, max: 60pt, min: 36pt, field: "text", style: (s, t) => align(center, text(font: serif, weight: "bold", size: s, fill: ink, t)))
      v(20pt)
      let notes = opt(d, "notes", default: ())
      for (i, nt) in notes.enumerate() {
        fit(nt, 1500pt, 44pt, max: 28pt, min: 20pt, field: "notes[" + str(i) + "]", style: (s, t) => align(center, text(font: sans, size: s, fill: muted, t)))
        v(4pt)
      }
      v(20pt)
      ai-box(ctx, size: 30pt)
    }))
  },
)

#let t-map = (
  base: (ctx, d, k) => {
    import "lib/mapdraw.typ": draw-map
    let m = d.map
    draw-map(json(m.view_file), highlight: opt(m, "highlight", default: ()), pins: (), width: W, height: H)
  },
  overlay: (ctx, d, k, steps) => {
    header(ctx)
    let m = d.map
    let pins = opt(m, "pins", default: ())
    let n = shown(k, steps, pins.len())
    for (i, p) in pins.slice(0, n).enumerate() {
      place(top + left, dx: p.x * 1pt - 14pt, dy: p.y * 1pt - 14pt, circle(radius: 14pt, fill: red, stroke: 4pt + white))
      place(top + left, dx: p.x * 1pt + 22pt, dy: p.y * 1pt - 26pt, box(fill: white.transparentize(10%), inset: (x: 10pt, y: 4pt), radius: 3pt, text(font: sans, weight: "bold", size: 34pt, fill: ink, p.label)))
    }
    if opt(d, "title") != none {
      place(bottom + left, dx: SX, dy: -SY - 20pt, block(fill: paper.transparentize(5%), inset: (x: 30pt, y: 18pt), stroke: (left: 12pt + red), text(font: serif, weight: "bold", size: 54pt, fill: ink, d.title)))
    }
  },
)

#let registry = (
  "opening": t-opening,
  "front-page": t-front-page,
  "teasers": t-teasers,
  "anchor": t-anchor,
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

// 入口：按 layer 出底图层或文字层。底图层出 base_pages 页（1 或每步一页），文字层每步一页。
#let scene(s) = {
  let layer = sys.inputs.at("layer", default: "overlay")
  let t = registry.at(s.template)
  set page(width: W, height: H, margin: 0pt, fill: if layer == "base" { paper } else { none })
  set text(font: serif, lang: "zh", region: "cn", fill: ink)
  set par(justify: false, leading: 0.55em)
  if layer == "base" {
    for k in range(1, s.base_pages + 1) {
      if k > 1 { pagebreak() }
      (t.base)(s.ctx, s.data, k)
    }
  } else {
    for k in range(1, s.steps + 1) {
      if k > 1 { pagebreak() }
      [#metadata((step: k)) <zz-page>]
      (t.overlay)(s.ctx, s.data, k, s.steps)
    }
  }
}
