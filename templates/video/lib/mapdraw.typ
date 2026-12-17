// 真真 · 地图绘制
//
// 用法：
//   #import "lib/mapdraw.typ": draw-map
//   #draw-map(json("data/map/views/dongya.json"), highlight: ("日本",), pins: ((x: 1520.3, y: 512.8, label: "东京"),))
//
// 参数：
//   view       视野数据（json() 读进来的 data/map/views/<视野>.json）
//   highlight  要着色的区域，写区域编号（如 "JPN"）或标准中文名（如 "日本"）。
//              中国的下级区域（中国台湾、中国香港、中国澳门）一律按“中国”整体着色，保证与大陆同色；
//              着色“中国”时，下级区域一并着色。
//   pins       地点标注：((x: 像素, y: 像素, label: "东京"), …)；像素坐标由 zz 按视野投影算好，
//              原点在画面左上角，单位与视野的 width、height 相同。
//   width、height  输出大小，默认 1920pt × 1080pt（typst compile --ppi 72 时正好 1920×1080 像素）。
//
// 画法参照中国标准地图的惯例（国界点划线加色带、未定界虚线、断续线用国界符号、印巴停火线点线），
// 配色与报纸一致（浅底 #f6f1e6、红色 #a3141c）。
// 注意：视野未经人与标准地图逐项比对、写进配置 maps.approved（见 data/map/说明.md 第 5 节）之前，map 模板不能用它。
// 改了这里的画法，已确认的视野也应重新比对（zz map-review 出材料）。

#let paper = rgb("#f6f1e6")          // 报纸浅底，也是陆地底色
#let red = rgb("#a3141c")            // 报纸红
#let sea = rgb("#dfe8ea")            // 海洋：淡灰蓝
#let land = paper
#let hl-fill = color.mix((red, 28%), (paper, 72%))   // 着色区域：红色的浅色调
#let hl-text = rgb("#7d1016")
#let coast = rgb("#7f9ba6")
#let border = rgb("#4a3f48")         // 国界等界线
#let border-band = rgb("#d8c3cc")    // 国界色带
#let sea-text = rgb("#4f7486")
#let ink = rgb("#2b2b2b")
#let label-font = ("Microsoft YaHei",)

// 一组环 → 一条 curve（奇偶规则填充，环里可以有洞）
#let rings-curve(rings, s, fill: none, stroke: none) = {
  let parts = ()
  for ring in rings {
    let first = ring.at(0)
    parts.push(curve.move((first.at(0) * s * 1pt, first.at(1) * s * 1pt)))
    for p in ring.slice(1) {
      parts.push(curve.line((p.at(0) * s * 1pt, p.at(1) * s * 1pt)))
    }
    parts.push(curve.close())
  }
  if parts.len() == 0 { return none }
  place(top + left, curve(fill: fill, stroke: stroke, fill-rule: "even-odd", ..parts))
}

#let line-curve(points, s, stroke) = {
  let first = points.at(0)
  let parts = (curve.move((first.at(0) * s * 1pt, first.at(1) * s * 1pt)),)
  for p in points.slice(1) {
    parts.push(curve.line((p.at(0) * s * 1pt, p.at(1) * s * 1pt)))
  }
  place(top + left, curve(stroke: stroke, ..parts))
}

// 各类界线的画法；k 是线宽的缩放（附图里线细一些）
#let line-styles(k) = (
  "海岸线": ((paint: coast, thickness: 0.9pt * k, join: "round"),),
  "特别行政区界": ((paint: border.transparentize(30%), thickness: 0.9pt * k, dash: (1.2pt * k, 1.8pt * k)),),
  "国界": (
    (paint: border-band, thickness: 4.5pt * k, join: "round", cap: "round"),
    (paint: border, thickness: 1.5pt * k, dash: (7pt * k, 2pt * k, 1.4pt * k, 2pt * k), join: "round"),
  ),
  "未定界": ((paint: border, thickness: 1.3pt * k, dash: (4.5pt * k, 3pt * k)),),
  "停火线": ((paint: border, thickness: 1.2pt * k, dash: (1.2pt * k, 2.2pt * k), cap: "round"),),
  "军事分界线": ((paint: border, thickness: 1.3pt * k, dash: (3pt * k, 2.5pt * k)),),
  "断续线": (
    (paint: border-band, thickness: 5pt * k, cap: "round"),
    (paint: border, thickness: 2.2pt * k, dash: (6pt * k, 1.8pt * k, 1.6pt * k, 1.8pt * k), cap: "butt"),
  ),
)

// 画线的顺序：海岸线在下，断续线与国界在上
#let line-order = ("海岸线", "特别行政区界", "军事分界线", "停火线", "未定界", "国界", "断续线")

// 带衬底的文字（浅底描边，压在地图上也看得清）
#let halo-text(body, size: 18pt, fill: ink, weight: "regular", halo: paper, tracking: 0pt) = {
  let t(paint, stroke) = text(font: label-font, size: size, weight: weight, fill: paint, stroke: stroke,
    tracking: tracking, body)
  box(place(center + horizon, t(halo, (paint: halo, thickness: size * 0.22, join: "round"))) + t(fill, none))
}

// 把内容放在画面像素 (x, y)：anchor 说明内容的哪一点对准 (x, y)（默认中心）
#let at(x, y, s, w, h, body, anchor: center + horizon) = {
  let dx = x * s * 1pt - (if anchor.x == left { 0pt } else if anchor.x == right { w } else { w / 2 })
  let dy = y * s * 1pt - (if anchor.y == top { 0pt } else if anchor.y == bottom { h } else { h / 2 })
  place(anchor, dx: dx, dy: dy, body)
}

#let resolve-highlight(view, highlight) = {
  let regions = view.regions + view.at("inset", default: (regions: ())).regions
  let ids = ()
  for h in highlight {
    for r in regions {
      if r.id == h or r.name == h {
        ids.push(r.at("parent", default: r.id))
      }
    }
  }
  // 着色上级区域时，下级区域一并着色
  let out = ids
  for r in regions {
    if r.at("parent", default: none) in ids { out.push(r.id) }
  }
  out.dedup()
}

#let draw-layer(layer, s, w, h, hl, k: 1.0) = {
  // 陆地
  for r in layer.regions {
    rings-curve(r.polygons, s, fill: if r.id in hl { hl-fill } else { land })
  }
  // 克什米尔色带
  for r in layer.regions {
    if r.id in hl and "bands" in r { rings-curve(r.bands, s, fill: hl-fill) }
  }
  // 界线
  let styles = line-styles(k)
  for kind in line-order {
    for st in styles.at(kind) {
      for l in layer.lines {
        if l.kind == kind { line-curve(l.points, s, st) }
      }
    }
  }
}

#let draw-labels(layer, s, w, h, k: 1.0) = {
  for l in layer.labels {
    let x = l.x
    let y = l.y
    if l.kind == "海域" {
      let big = l.text in ("太平洋", "印度洋", "大西洋", "北冰洋")
      at(x, y, s, w, h, halo-text(l.text, size: (if big { 26pt } else { 19pt }) * calc.max(k, 0.8) * s, fill: sea-text,
        halo: sea, tracking: if big { 0.6em } else { 0.25em }))
    } else if l.kind in ("岛屿", "群岛", "岛礁") {
      if l.kind == "岛礁" {
        at(x, y, s, w, h, circle(radius: 1.8pt * k * s, fill: border))
      }
      let side = l.at("side", default: "右")
      let gap = 5 / s
      let (ax, ay, anchor) = if side == "左" { (x - gap, y, right + horizon) } else if side == "上" {
        (x, y - gap, center + bottom)
      } else if side == "下" { (x, y + gap, center + top) } else { (x + gap, y, left + horizon) }
      at(ax, ay, s, w, h, anchor: anchor, halo-text(l.text, size: 13pt * calc.max(k, 0.8) * s, fill: ink, halo: sea))
    } else if l.kind == "地区" {
      at(x, y, s, w, h, halo-text(l.text, size: 15pt * calc.max(k, 0.8) * s, fill: rgb("#5a5050"), tracking: 0.3em))
    } else {
      at(x, y, s, w, h, halo-text(l.text, size: 11pt * calc.max(k, 0.8) * s, fill: rgb("#5a5050")))
    }
  }
}

#let draw-map(view, highlight: (), pins: (), width: 1920pt, height: 1080pt) = {
  let s = calc.min(width / (view.width * 1pt), height / (view.height * 1pt))
  let w = view.width * s * 1pt
  let h = view.height * s * 1pt
  let hl = resolve-highlight(view, highlight)
  box(width: w, height: h, clip: true, {
    // 底：世界图只在地球轮廓里画海
    if "sea" in view {
      place(top + left, rect(width: w, height: h, fill: paper, stroke: none))
      rings-curve(view.sea, s, fill: sea)
    } else {
      place(top + left, rect(width: w, height: h, fill: sea, stroke: none))
    }
    draw-layer(view, s, w, h, hl, k: view.at("line_scale", default: 1.0))
    if "sea" in view { rings-curve(view.sea, s, stroke: 1pt + coast) }
    draw-labels(view, s, w, h, k: view.at("line_scale", default: 1.0))
    // 着色区域的名称
    for r in view.regions {
      if r.id in hl and "label" in r and r.at("parent", default: none) == none {
        at(r.label.at(0), r.label.at(1), s, w, h,
          halo-text(r.name, size: 24pt * s, fill: hl-text, weight: "bold", tracking: 0.15em))
      }
    }
    // 南海诸岛附图
    if "inset" in view {
      let iv = view.inset
      let (bx, by, bw, bh) = iv.box
      place(top + left, dx: bx * s * 1pt, dy: by * s * 1pt,
        rect(width: bw * s * 1pt, height: bh * s * 1pt, fill: sea, stroke: none))
      // 附图几何的坐标是画面像素，按附图框裁剪
      place(top + left, dx: bx * s * 1pt, dy: by * s * 1pt,
        box(width: bw * s * 1pt, height: bh * s * 1pt, clip: true,
          move(dx: -bx * s * 1pt, dy: -by * s * 1pt, box(width: w, height: h, {
            draw-layer(iv, s, w, h, hl, k: 0.75)
            draw-labels(iv, s, w, h, k: 0.8)
          }))))
      place(top + left, dx: bx * s * 1pt, dy: by * s * 1pt,
        rect(width: bw * s * 1pt, height: bh * s * 1pt, fill: none, stroke: 1.2pt * s + border))
      // 附图名，放在右下角
      place(top + left, dx: bx * s * 1pt, dy: by * s * 1pt,
        box(width: bw * s * 1pt, height: bh * s * 1pt,
          place(bottom + right, box(fill: paper, stroke: 0.8pt * s + border, inset: (x: 7pt * s, y: 4pt * s),
            text(font: label-font, size: 14pt * s, fill: ink, iv.name)))))
    }
    // 地点标注
    for p in pins {
      at(p.x, p.y, s, w, h, circle(radius: 6pt * s, fill: red, stroke: 2pt * s + white))
      at(p.x + 11 / s, p.y, s, w, h, anchor: left + horizon,
        halo-text(p.label, size: 24pt * s, fill: ink, weight: "bold"))
    }
  })
}
