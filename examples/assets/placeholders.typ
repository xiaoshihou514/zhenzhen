// 样片用的三张示例图（画出来的，不是照片；报头是虚构的“示例日报”）。
// 生成：examples/assets/make.sh（在远程运行，要 typst 与字体）。
//   第 1 页 frontpage.jpg  1000×1400  报纸头版（front-page 模板）
//   第 2 页 harbour.jpg    1920×1080  港口（story 模板的整幅配图）
//   第 3 页 small.jpg       800×600   灯塔（小图：模糊放大作底、原图居中）

#let serif = ("Source Han Serif",)
#let sans = ("Microsoft YaHei", "Source Han Serif")
#let ink = rgb("#1d1d1d")
#let red = rgb("#a3161b")
#let at(x, y, body) = place(top + left, dx: x, dy: y, body)

// ───────────────────────────── 港口 ─────────────────────────────

// 港口的画（w×h），头版的配图也用它。
#let harbour(w, h) = {
  let s = w / 1920pt
  let p(x, y) = (x * s, y * s)
  let horizon = 640pt * s
  at(0pt, 0pt, rect(width: w, height: horizon, fill: gradient.linear(rgb("#1f3b63"), rgb("#6f8fb5"), rgb("#f2c48d"), angle: 90deg)))
  at(1310pt * s, 500pt * s, circle(radius: 75pt * s, fill: rgb("#ffe2b0")))
  at(0pt, 0pt, polygon(fill: rgb("#3d5577"),
    p(0pt, 640pt), p(0pt, 520pt), p(180pt, 450pt), p(340pt, 530pt), p(520pt, 470pt), p(700pt, 560pt), p(900pt, 600pt), p(1100pt, 640pt)))
  at(0pt, 0pt, polygon(fill: rgb("#4a6488"),
    p(900pt, 640pt), p(1250pt, 565pt), p(1500pt, 600pt), p(1700pt, 545pt), p(1920pt, 585pt), p(1920pt, 640pt)))
  at(0pt, horizon, rect(width: w, height: h - horizon, fill: gradient.linear(rgb("#3a5a7d"), rgb("#0f2236"), angle: 90deg)))
  // 水面上的反光
  for (i, y) in (660, 700, 750, 810, 880, 960).enumerate() {
    let half = (60 + i * 25) * 1pt
    at((1385pt - half) * s, y * 1pt * s, rect(width: 2 * half * s, height: 5pt * s, fill: rgb("#ffe2b055")))
  }
  // 码头与岸桥
  at(0pt, 0pt, polygon(fill: rgb("#2b2b30"), p(0pt, 610pt), p(660pt, 610pt), p(700pt, 690pt), p(0pt, 690pt)))
  let crane(x) = {
    let c = rgb("#c8452c")
    at(x * s, 380pt * s, rect(width: 14pt * s, height: 232pt * s, fill: c))
    at((x + 90pt) * s, 380pt * s, rect(width: 14pt * s, height: 232pt * s, fill: c))
    at(x * s, 480pt * s, rect(width: 104pt * s, height: 10pt * s, fill: c))
    at((x - 60pt) * s, 368pt * s, rect(width: 380pt * s, height: 16pt * s, fill: c))
    at((x + 14pt) * s, 290pt * s, polygon(fill: c, p(0pt, 80pt), p(34pt, 0pt), p(46pt, 0pt), p(80pt, 80pt)))
    at((x + 130pt) * s, 384pt * s, rect(width: 44pt * s, height: 30pt * s, fill: rgb("#e9e4da")))
  }
  crane(110pt)
  crane(380pt)
  // 集装箱船
  at(0pt, 0pt, polygon(fill: rgb("#1b1e24"), p(660pt, 640pt), p(1580pt, 640pt), p(1540pt, 728pt), p(710pt, 728pt)))
  at(660pt * s, 632pt * s, rect(width: 920pt * s, height: 12pt * s, fill: rgb("#8c1c1c")))
  let colors = (rgb("#c0392b"), rgb("#2e86c1"), rgb("#d4ac0d"), rgb("#239b56"), rgb("#7d3c98"), rgb("#ca6f1e"), rgb("#5d6d7e"))
  for r in range(3) {
    for c in range(13) {
      at((710pt + c * 56pt) * s, (598pt - r * 34pt) * s, rect(width: 52pt * s, height: 30pt * s, fill: colors.at(calc.rem(c * 5 + r * 3, colors.len()))))
    }
  }
  at(1450pt * s, 512pt * s, rect(width: 96pt * s, height: 120pt * s, fill: rgb("#ece6da")))
  for r in range(3) {
    at(1462pt * s, (528pt + r * 30pt) * s, rect(width: 72pt * s, height: 12pt * s, fill: rgb("#34495e")))
  }
  at(1480pt * s, 470pt * s, rect(width: 18pt * s, height: 42pt * s, fill: rgb("#8c1c1c")))
}

// ───────────────────────────── 第 1 页：头版 ─────────────────────────────

#let filler = (
  "这是一版示例报纸，只用来演示“本期头版”画面：底图放在画面正中，随着解说缓缓推近，左下角写着说明。版面上的文字都是占位，没有实际内容。",
  "样片从分镜开始。分镜写明每个画面用哪个模板、填哪些文字、配哪张图，以及主播、旁白与引语各说什么。校验通过之后，配音与画面同时开始做。",
  "配音按句缓存：同一句话、同一音色、同一语速只合成一次。画面按输入的散列缓存，改了哪一个画面就只重做哪一个。",
  "时长超出目标时，先按优先级删去次要的画面，再补上候补画面；仍不合适时，才在百分之五以内调整语速。",
  "字幕按意群断开，每条不超过十八个字，开始时间对准开口的那一刻。成片封装前，还要逐项检查格式、响度、黑场与静音。",
)
#let para(t) = par(justify: true, first-line-indent: 2em, leading: 0.7em, t)

#page(width: 1000pt, height: 1400pt, margin: 0pt, fill: rgb("#f3eee2"))[
  #set text(font: serif, fill: ink, lang: "zh", size: 21pt)
  #at(50pt, 36pt, block(width: 900pt)[
    #grid(columns: (1fr, auto), align: (left + bottom, right + bottom),
      text(size: 112pt, weight: "black", fill: red, "示例日报"),
      text(font: sans, size: 21pt)[2026年12月16日　星期三\ 第 1 版　样张])
    #v(4pt)
    #line(length: 100%, stroke: 5pt + ink)
    #v(-8pt)
    #line(length: 100%, stroke: 1.2pt + ink)
  ])
  #at(50pt, 236pt, block(width: 900pt)[
    #text(size: 64pt, weight: "black")[一分钟样片走通出片全程]
    #v(2pt)
    #text(font: sans, size: 27pt, fill: rgb("#444"))[分镜、配音、画面、字幕与成片检查一次完成]
  ])
  #at(50pt, 400pt, block(width: 560pt, height: 400pt, clip: true, harbour(560pt, 400pt * 1.0)))
  #at(50pt, 808pt, text(font: sans, size: 17pt, fill: rgb("#555"))[示例配图：画出来的港口，不是照片。])
  #at(640pt, 400pt, block(width: 310pt, height: 430pt, clip: true)[
    #para(filler.at(0))
    #para(filler.at(1))
  ])
  #at(50pt, 850pt, line(length: 900pt, stroke: 1pt + ink))
  #at(50pt, 872pt, block(width: 900pt, height: 480pt, clip: true)[
    #columns(3, gutter: 28pt)[
      #text(size: 30pt, weight: "bold")[配音按句缓存]
      #para(filler.at(2))
      #para(filler.at(3))
      #text(size: 30pt, weight: "bold")[字幕对准开口]
      #para(filler.at(4))
      #para(filler.at(0))
      #para(filler.at(1))
    ]
  ])
]

// ───────────────────────────── 第 2 页：港口 ─────────────────────────────

#page(width: 1920pt, height: 1080pt, margin: 0pt)[#harbour(1920pt, 1080pt)]

// ───────────────────────────── 第 3 页：灯塔（小图） ─────────────────────────────

#page(width: 800pt, height: 600pt, margin: 0pt)[
  #at(0pt, 0pt, rect(width: 800pt, height: 420pt, fill: gradient.linear(rgb("#7fb3d8"), rgb("#dcebf2"), angle: 90deg)))
  #at(80pt, 70pt, ellipse(width: 150pt, height: 44pt, fill: rgb("#ffffffcc")))
  #at(150pt, 52pt, ellipse(width: 110pt, height: 50pt, fill: rgb("#ffffffcc")))
  #at(520pt, 120pt, ellipse(width: 170pt, height: 40pt, fill: rgb("#ffffffaa")))
  #at(0pt, 420pt, rect(width: 800pt, height: 180pt, fill: gradient.linear(rgb("#3f7fa6"), rgb("#1d4660"), angle: 90deg)))
  #at(0pt, 0pt, polygon(fill: rgb("#5b5148"), (330pt, 600pt), (360pt, 470pt), (420pt, 430pt), (520pt, 425pt), (600pt, 470pt), (660pt, 600pt)))
  #at(0pt, 0pt, polygon(fill: rgb("#463e37"), (300pt, 600pt), (380pt, 520pt), (450pt, 560pt), (470pt, 600pt)))
  // 塔身（红白相间）
  #at(0pt, 0pt, polygon(fill: white, (440pt, 432pt), (500pt, 432pt), (488pt, 190pt), (452pt, 190pt)))
  #for (y0, y1) in ((240pt, 285pt), (330pt, 375pt), (410pt, 432pt)) {
    let w0 = 36pt + (y0 - 190pt) / 242pt * 24pt
    let w1 = 36pt + (y1 - 190pt) / 242pt * 24pt
    at(0pt, 0pt, polygon(fill: red, (470pt - w0 / 2, y0), (470pt + w0 / 2, y0), (470pt + w1 / 2, y1), (470pt - w1 / 2, y1)))
  }
  #at(446pt, 150pt, rect(width: 48pt, height: 40pt, fill: rgb("#fff3b0"), stroke: 3pt + ink))
  #at(0pt, 0pt, polygon(fill: ink, (440pt, 152pt), (500pt, 152pt), (470pt, 120pt)))
  #at(0pt, 0pt, polygon(fill: rgb("#fff3b066"), (494pt, 160pt), (800pt, 100pt), (800pt, 230pt), (494pt, 180pt)))
  // 浪
  #for (x, y) in ((40pt, 470pt), (180pt, 520pt), (640pt, 500pt), (720pt, 560pt), (90pt, 570pt)) {
    at(x, y, rect(width: 70pt, height: 4pt, fill: rgb("#ffffff66")))
  }
]
