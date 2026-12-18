// 真真 · 纸模沙盘（三维风格）的画法。规范与样张见 docs/三维风格/。
//
// 等轴测：x 轴朝右下、y 轴朝左下、z 轴朝上，各偏 30°，没有透视。光从左上来：
//   顶面本色；左前面（朝 +y）混入约 6% 深褐，右前面（朝 +x）约 22%；影子是 15% 的深褐，落向右下。
//   暗面不混纯黑，往深褐 #2b2119 里混；顶面两条前棱提亮，像纸边。
// 屏幕平面上的厚卡片、立体字，厚度一律沿轴测 −y 方向（右上 30°）退后，与沙盘里的物件一致。
// 只用 curve、rect、渐变与透明度：没有模糊和滤镜。字不画进三维（见 templates.typ 的说明）。

#let shade = rgb("#2b2119")
#let card = rgb("#fdfbf6")
#let board = rgb("#eadfc8")
#let c30 = calc.cos(30deg)

// 两色按比例混合（t 是 b 所占的比例，0～1）。
#let mixc(a, t, b) = if t <= 0 { a } else if t >= 1 { b } else { color.mix((a, 1 - t), (b, t), space: rgb) }
#let dark(c, t) = mixc(c, t, shade)
#let lift(c, t) = mixc(c, t, white)

// 立面按朝向（地面上的外法线 nx、ny）混入深褐的比例：朝左前最亮，朝右前最暗。
#let tone(nx, ny) = {
  let m = calc.max(calc.sqrt(nx * nx + ny * ny), 1e-9)
  let d = (nx * -0.25 + ny) / (m * calc.sqrt(1.0625))
  0.06 + 0.26 * (1 - d) / 2
}
#let tone-left = tone(0, 1)
#let tone-right = tone(1, 0)

// 桌面：中间偏上亮、四周暗的纸色。
#let table-fill = gradient.radial(rgb("#f8f4eb"), rgb("#ebe2cf"), center: (50%, 38%), radius: 85%)

// 多边形（点是长度对，相对于当前容器的左上角）。
#let poly(pts, fill: none, stroke: none) = {
  let parts = (curve.move(pts.at(0)),)
  for p in pts.slice(1) { parts.push(curve.line(p)) }
  parts.push(curve.close())
  place(top + left, curve(fill: fill, stroke: stroke, ..parts))
}
#let path(pts, stroke) = {
  let parts = (curve.move(pts.at(0)),)
  for p in pts.slice(1) { parts.push(curve.line(p)) }
  place(top + left, curve(stroke: stroke, ..parts))
}

// 投影：原点（地面坐标 0,0,0）在容器里的位置与每单位的长度。
#let proj(ox, oy, u) = (ox: ox, oy: oy, u: u)
#let pt(pr, x, y, z) = (pr.ox + (x - y) * c30 * pr.u, pr.oy + (x + y) * 0.5 * pr.u - z * pr.u)

// 高 1 的物体在地面上落影的位移（朝画面右下）。
#let cast = (0.62, 0.18)

// 长方体落在 z 平面上的影子（底面与挪过去的底面的外包六边形）。
#let box-shadow(pr, x, y, z, dx, dy, h, alpha: 15%) = {
  let sx = cast.at(0) * h
  let sy = cast.at(1) * h
  let x1 = x + dx
  let y1 = y + dy
  let foot = ((x, y), (x1, y), (x1 + sx, y + sy), (x1 + sx, y1 + sy), (x + sx, y1 + sy), (x, y1))
  poly(foot.map(((a, b)) => pt(pr, a, b, z)), fill: shade.transparentize(100% - alpha))
}

// 长方体：右前面、左前面、顶面。layers > 0 时立面上画纸层线（裱起来的底板）。
#let box3(pr, x, y, z, dx, dy, dz, color, top: none, edge: true, hl: true, layers: 0, notop: false) = {
  let x1 = x + dx
  let y1 = y + dy
  let z1 = z + dz
  let st = if edge { 0.8pt + dark(color, 0.5) } else { none }
  let P(a, b, c) = pt(pr, a, b, c)
  poly((P(x1, y, z), P(x1, y1, z), P(x1, y1, z1), P(x1, y, z1)), fill: dark(color, tone-right), stroke: st)
  poly((P(x, y1, z), P(x1, y1, z), P(x1, y1, z1), P(x, y1, z1)), fill: dark(color, tone-left), stroke: st)
  for i in range(1, layers + 1) {
    let zz = z + dz * i / (layers + 1)
    path((P(x, y1, zz), P(x1, y1, zz), P(x1, y, zz)), 0.8pt + dark(color, 0.3).transparentize(30%))
  }
  if not notop {
    let tc = if top == none { color } else { top }
    poly((P(x, y, z1), P(x1, y, z1), P(x1, y1, z1), P(x, y1, z1)), fill: tc, stroke: st)
    if hl { path((P(x, y1, z1), P(x1, y1, z1), P(x1, y, z1)), 1.2pt + lift(tc, 0.5)) }
  }
}

// 视觉中心在 (cx, cy)、高 s 的小立方体（时间线的节点、列表的记号）。
#let cube(cx, cy, s, color) = box3(proj(cx, cy, s / 2), 0, 0, 0, 1, 1, 1, color)

// 把一张方形图贴到轴测顶面上：中心在 (cx, cy)，顶面的边长 w。
#let on-top(cx, cy, w, body) = place(top + left, dx: cx - w / 2, dy: cy - w / 2,
  scale(x: 122.47%, y: 70.71%, rotate(45deg, box(width: w, height: w, body))))

// 立体字：make(颜色) 排出一行字；同样的字沿右上 30° 叠 depth 那么厚，最后盖正面。排版尺寸只算正面。
// make 里不要有 fit 之类会记元数据的东西（会重复记）。
#let extrude(make, face, side, depth: 10pt) = {
  let n = calc.max(2, int(calc.round(depth / 1.3pt)))
  box({
    for i in range(n, 0, step: -1) {
      let k = depth * i / n
      place(top + left, dx: c30 * k, dy: -0.5 * k, make(if i == n { dark(side, 0.3) } else { side }))
    }
    make(face)
  })
}

// 悬空卡片在桌面上的软影子：几层逐渐收小的半透明圆角矩形叠出来。离桌面越高（rise）影子越远越淡。
#let float-shadow(w, h, rise: 40pt, radius: 6pt) = box(width: w, height: h, {
  let ox = 0.5 * rise
  let oy = 0.7 * rise
  let n = 7
  let a = 2.8% + 1.2% * 25 / (rise / 1pt + 5)
  for i in range(n) {
    let g = (n - 1 - i) / (n - 1) * 0.45 * rise - 4pt
    place(top + left, dx: ox - g, dy: oy - g, rect(width: w + 2 * g, height: h + 2 * g,
      radius: calc.max(4pt, radius + g), fill: shade.transparentize(100% - a)))
  }
})

// 厚卡片：正面 w×h 朝镜头，上沿与右沿露出厚度。band 是正面上沿的色条（none 不画）。
#let slab(w, h, body, depth: 14pt, fill: card, inset: 0pt, band: none) = box(width: w, height: h, {
  let dx = c30 * depth
  let dy = -0.5 * depth
  let edge = 0.8pt + dark(fill, 0.35)
  let top-fill = if band == none { lift(fill, 0.55) } else { lift(band, 0.12) }
  poly(((0pt, 0pt), (w, 0pt), (w + dx, dy), (dx, dy)), fill: top-fill, stroke: edge)
  poly(((w, 0pt), (w + dx, dy), (w + dx, h + dy), (w, h)), fill: dark(fill, 0.18), stroke: edge)
  let st = if band == none { 1pt + dark(fill, 0.25) } else { (rest: 1pt + dark(fill, 0.25), top: 8pt + band) }
  place(top + left, block(width: w, height: h, fill: fill, stroke: st, inset: inset, body))
})

// 横放的立体条（条形图）：正面 w×h，上沿与右端露出厚度。
#let bar3(w, h, fill, depth: 12pt) = box(width: w, height: h, {
  let dx = c30 * depth
  let dy = -0.5 * depth
  poly(((0pt, 0pt), (w, 0pt), (w + dx, dy), (dx, dy)), fill: lift(fill, 0.22))
  poly(((w, 0pt), (w + dx, dy), (w + dx, h + dy), (w, h)), fill: dark(fill, 0.3))
  place(top + left, rect(width: w, height: h, fill: fill))
})

// 一段立体折线（折线图）：先画往右上挪的深色一层，再画本色。
#let ribbon(a, b, color, width: 6pt, depth: 8pt) = {
  let d = (c30 * depth, -0.5 * depth)
  let a2 = (a.at(0) + d.at(0), a.at(1) + d.at(1))
  let b2 = (b.at(0) + d.at(0), b.at(1) + d.at(1))
  poly((a, b, b2, a2), fill: dark(color, 0.3))
  path((a2, b2), width + dark(color, 0.3))
  path((a, b), width + color)
}

// 纸板展台：三层逐级收小的板，最上面一层的顶面中心与边长交给 on-top 用。返回 (中心 x, 中心 y, 顶面边长)。
#let pedestal-top(pr) = (pt(pr, 4, 4, 1.9).at(0), pt(pr, 4, 4, 1.9).at(1), 3.2 * pr.u)
#let pedestal-base(pr, color: board) = {
  box-shadow(pr, 0, 0, 0, 8, 8, 1.2, alpha: 12%)
  box3(pr, 0, 0, 0, 8, 8, 0.8, color, layers: 2)
  box-shadow(pr, 1, 1, 0.8, 6, 6, 0.4, alpha: 10%)
  box3(pr, 1, 1, 0.8, 6, 6, 0.6, lift(color, 0.35), layers: 1)
}
#let pedestal-cap(pr, color: card) = {
  box-shadow(pr, 2, 2, 1.4, 4, 4, 0.3, alpha: 10%)
  box3(pr, 2, 2, 1.4, 4, 4, 0.5, color)
}
