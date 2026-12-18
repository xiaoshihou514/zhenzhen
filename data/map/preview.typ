// 地图预览：每个视野一张 1920pt × 1080pt 的图（typst compile --ppi 72 正好 1920×1080 像素）。
// 由 zzdev map-preview 调用：--input view=<视野 JSON 路径> --input demo=<演示数据 JSON 路径>（路径相对 --root）。
#import "../../templates/video/lib/mapdraw.typ": draw-map

#set page(width: 1920pt, height: 1080pt, margin: 0pt, fill: rgb("#f6f1e6"))
#let view = json(sys.inputs.view)
#let demo = json(sys.inputs.demo)

#draw-map(view, highlight: demo.highlight, pins: demo.pins)

// 角上注明这是预览（成片模板不画）
#place(top + left, dx: 24pt, dy: 18pt,
  box(fill: rgb("#f6f1e6").transparentize(10%), inset: 8pt,
    text(font: "Microsoft YaHei", size: 20pt, fill: rgb("#a3141c"))[
      预览 · #view.name · 着色：#demo.highlight.join("、") · 待人工比对，未启用
    ]))
