#!/usr/bin/env python3
"""纸模沙盘：真真三维风格样张（SVG）。

用法：python3 make.py [输出目录]        默认写到本目录

只用多边形、线、渐变和透明度，不用滤镜、模糊和蒙版，Typst 能一笔一笔照着画。
数据是示例；地图是示意，没有经过审定。
"""
import json
import math
import os
import sys
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
OUT = sys.argv[1] if len(sys.argv) > 1 else HERE
W, H = 1920, 1080
C30 = math.cos(math.radians(30))

SERIF = "Noto Serif, Source Han Serif SC, Source Han Serif CN, Noto Serif CJK SC, serif"
SANS = "Noto Sans, Noto Sans CJK SC, Source Han Sans SC, Microsoft YaHei, sans-serif"

# ---------- 颜色：沿用报纸配色，加水、赭、石板、橄榄 ----------
PAPER = "#f6f1e6"
PAPER_DEEP = "#ece4d2"
BOARD = "#eadfc8"      # 沙盘底板
RED = "#a3141c"
INK = "#1d1a17"
MUTED = "#6b6359"
FAINT = "#b9ae9b"
CARD = "#fbf8f1"
WATER = "#7fa9ba"
OCHRE = "#c8923a"
SLATE = "#5d6b74"
OLIVE = "#8f9a62"
SAND = "#ddd0b2"
SHADE = "#2b2119"      # 暗面和影子都往这个深褐里混，不用纯黑


def rgb(h):
    h = h.lstrip("#")
    return [int(h[i:i + 2], 16) for i in (0, 2, 4)]


def hexs(c):
    return "#" + "".join("%02x" % max(0, min(255, round(v))) for v in c)


def mix(a, t, b=SHADE):
    A, B = rgb(a), rgb(b)
    return hexs([A[i] + (B[i] - A[i]) * t for i in range(3)])


def lift(a, t):
    return mix(a, t, "#ffffff")


# 光从画面左上来。立面按朝向混入深褐：朝左前（轴测 +y）最亮，朝右前（+x）最暗。
LIGHT_DIR = (-0.25, 1.0)


def tone(nx, ny):
    m = math.hypot(nx, ny) or 1.0
    d = (nx * LIGHT_DIR[0] + ny * LIGHT_DIR[1]) / (m * math.hypot(*LIGHT_DIR))
    return 0.06 + 0.26 * (1 - d) / 2          # 左前约 6%，右前约 22%


# ---------- SVG ----------
class Svg:
    def __init__(self):
        self.defs, self.body = [], []
        self.defs.append('<radialGradient id="bg" cx="50%" cy="38%" r="78%">'
                         '<stop offset="0" stop-color="#fbf8f1"/><stop offset="1" stop-color="#e3d7c0"/></radialGradient>')
        self.defs.append(f'<radialGradient id="soft"><stop offset="0" stop-color="{SHADE}" stop-opacity="0.30"/>'
                         f'<stop offset="1" stop-color="{SHADE}" stop-opacity="0"/></radialGradient>')
        self.add('<rect width="1920" height="1080" fill="url(#bg)"/>')

    def add(self, s):
        self.body.append(s)

    def poly(self, pts, fill, stroke=None, sw=1.0, op=None):
        d = " ".join(f"{x:.1f},{y:.1f}" for x, y in pts)
        a = f' stroke="{stroke}" stroke-width="{sw:g}" stroke-linejoin="round"' if stroke else ""
        o = f' fill-opacity="{op:g}"' if op is not None else ""
        self.add(f'<polygon points="{d}" fill="{fill}"{a}{o}/>')

    def rings(self, rings, fill, stroke=None, sw=1.0, op=None):
        """带洞的面：外环加洞环，奇偶规则填充。"""
        d = " ".join("M" + " L".join(f"{x:.1f},{y:.1f}" for x, y in r) + " Z" for r in rings)
        a = f' stroke="{stroke}" stroke-width="{sw:g}" stroke-linejoin="round"' if stroke else ""
        o = f' fill-opacity="{op:g}"' if op is not None else ""
        self.add(f'<path d="{d}" fill="{fill}" fill-rule="evenodd"{a}{o}/>')

    def line(self, a, b, stroke, sw=2.0, dash=None, op=None):
        da = f' stroke-dasharray="{dash}"' if dash else ""
        o = f' stroke-opacity="{op:g}"' if op is not None else ""
        self.add(f'<line x1="{a[0]:.1f}" y1="{a[1]:.1f}" x2="{b[0]:.1f}" y2="{b[1]:.1f}" stroke="{stroke}" '
                 f'stroke-width="{sw:g}" stroke-linecap="round"{da}{o}/>')

    def pline(self, pts, stroke, sw=2.0, dash=None, op=None):
        d = " ".join(f"{x:.1f},{y:.1f}" for x, y in pts)
        da = f' stroke-dasharray="{dash}"' if dash else ""
        o = f' stroke-opacity="{op:g}"' if op is not None else ""
        self.add(f'<polyline points="{d}" fill="none" stroke="{stroke}" stroke-width="{sw:g}" '
                 f'stroke-linecap="round" stroke-linejoin="round"{da}{o}/>')

    def text(self, x, y, s, size, fill=INK, fam=SANS, weight=400, anchor="start", halo=None, raw=False):
        h = (f' stroke="{halo}" stroke-width="{size * 0.2:.1f}" stroke-linejoin="round" paint-order="stroke"'
             if halo else "")
        body = s if raw else escape(s)
        self.add(f'<text x="{x:.1f}" y="{y:.1f}" font-family="{fam}" font-size="{size:g}" font-weight="{weight}" '
                 f'fill="{fill}" text-anchor="{anchor}"{h}>{body}</text>')

    def save(self, name):
        with open(os.path.join(OUT, name), "w", encoding="utf-8") as f:
            f.write('<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080" viewBox="0 0 1920 1080">\n')
            f.write("<defs>" + "".join(self.defs) + "</defs>\n")
            f.write("\n".join(self.body))
            f.write("\n</svg>\n")


def tw(s, size):
    """粗估文字宽度：汉字一个字号宽，西文半个。"""
    return sum(size if ord(c) > 0x2e80 else size * 0.56 for c in s)


def tag(s, x, y, t, fill=RED):
    w = tw(t, 28) + 32
    s.add(f'<rect x="{x}" y="{y}" width="{w:.0f}" height="46" rx="3" fill="{fill}"/>')
    s.text(x + 16, y + 33, t, 28, "#ffffff", SANS, 700)


def header(s, chapter, title=None):
    tag(s, 96, 54, chapter)
    s.text(W - 96, 86, "纸模沙盘 · 风格样张", 26, MUTED, SANS, 400, "end")
    if title:
        s.text(96, 196, title, 58, INK, SERIF, 700)


def subtitle(s, t):
    w = tw(t, 40) + 64
    s.add(f'<rect x="{(W - w) / 2:.0f}" y="968" width="{w:.0f}" height="66" rx="6" fill="{INK}" fill-opacity="0.7"/>')
    s.text(W / 2, 1014, t, 40, "#ffffff", SANS, 500, "middle")


def note(s, t, x=96, y=930):
    s.text(x, y, t, 22, MUTED)


# ---------- 轴测 ----------
class Iso:
    """等轴测：x 轴朝右下，y 轴朝左下，z 轴朝上，都是 30°。"""

    def __init__(self, ox, oy, u):
        self.ox, self.oy, self.u = ox, oy, u

    def p(self, x, y, z=0.0):
        return (self.ox + (x - y) * C30 * self.u, self.oy + (x + y) * 0.5 * self.u - z * self.u)


def box(s, iso, x, y, z, dx, dy, dz, color, top=None, edge=True, hl=True, notop=False, layers=0):
    """长方体。layers>0 时在两个立面上画纸层线，像一叠卡纸裱出来的底板。"""
    P = iso.p
    x1, y1, z1 = x + dx, y + dy, z + dz
    ec = mix(color, 0.5) if edge else None
    s.poly([P(x1, y, z), P(x1, y1, z), P(x1, y1, z1), P(x1, y, z1)], mix(color, tone(1, 0)), ec, 1)
    s.poly([P(x, y1, z), P(x1, y1, z), P(x1, y1, z1), P(x, y1, z1)], mix(color, tone(0, 1)), ec, 1)
    for i in range(1, layers + 1):
        zz = z + dz * i / (layers + 1)
        s.pline([P(x, y1, zz), P(x1, y1, zz), P(x1, y, zz)], mix(color, 0.3), 1.1, op=0.7)
    if notop:
        return
    s.poly([P(x, y, z1), P(x1, y, z1), P(x1, y1, z1), P(x, y1, z1)], top or color, ec, 1)
    if hl:                                     # 纸边：顶面两条前棱提亮
        c = lift(top or color, 0.5)
        s.line(P(x, y1, z1), P(x1, y1, z1), c, 1.6)
        s.line(P(x1, y, z1), P(x1, y1, z1), c, 1.6)


def hull(pts):
    pts = sorted(set((round(a, 4), round(b, 4)) for a, b in pts))
    if len(pts) < 3:
        return pts

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lo, up = [], []
    for p in pts:
        while len(lo) >= 2 and cross(lo[-2], lo[-1], p) <= 0:
            lo.pop()
        lo.append(p)
    for p in reversed(pts):
        while len(up) >= 2 and cross(up[-2], up[-1], p) <= 0:
            up.pop()
        up.append(p)
    return lo[:-1] + up[:-1]


CAST = (0.62, 0.18)     # 高 1 的物体在地面上落影的位移：朝画面右下


def shadow(s, iso, foot, z, h, op=0.15):
    pts = list(foot) + [(a + CAST[0] * h, b + CAST[1] * h) for a, b in foot]
    s.poly([iso.p(a, b, z) for a, b in hull(pts)], SHADE, op=op)


def box_shadow(s, iso, x, y, z, dx, dy, dz, op=0.15):
    shadow(s, iso, [(x, y), (x + dx, y), (x + dx, y + dy), (x, y + dy)], z, dz, op)


def area(pts):
    n = len(pts)
    return 0.5 * sum(pts[i][0] * pts[(i + 1) % n][1] - pts[(i + 1) % n][0] * pts[i][1] for i in range(n))


def outward(pts):
    """逐边外法线（不归一）。"""
    A = area(pts)
    n = len(pts)
    for i in range(n):
        a, b = pts[i], pts[(i + 1) % n]
        ex, ey = b[0] - a[0], b[1] - a[1]
        yield a, b, ((ey, -ex) if A > 0 else (-ey, ex))


def prism(s, iso, pts, z0, z1, color, top=None, seams=False):
    """任意底面的柱体：只画朝向镜头的立面，由远到近，最后盖顶。"""
    walls = [((a[0] + b[0] + a[1] + b[1]) / 2, a, b, n) for a, b, n in outward(pts) if n[0] + n[1] > 1e-9]
    walls.sort(key=lambda w: w[0])
    ec = mix(top or color, 0.5)
    for _, a, b, n in walls:
        c = mix(color, tone(*n))
        s.poly([iso.p(a[0], a[1], z0), iso.p(b[0], b[1], z0), iso.p(b[0], b[1], z1), iso.p(a[0], a[1], z1)],
               c, ec if seams else c, 1 if seams else 0.7)
    s.poly([iso.p(x, y, z1) for x, y in pts], top or color, ec, 1.2)


def pit(s, iso, ring, z_top, z_bot, color):
    """坑：只看得见远侧的内壁。"""
    walls = [((a[0] + b[0] + a[1] + b[1]) / 2, a, b, n) for a, b, n in outward(ring) if n[0] + n[1] < -1e-9]
    walls.sort(key=lambda w: w[0])
    for _, a, b, n in walls:
        c = mix(color, tone(-n[0], -n[1]))
        s.poly([iso.p(a[0], a[1], z_bot), iso.p(b[0], b[1], z_bot), iso.p(b[0], b[1], z_top), iso.p(a[0], a[1], z_top)],
               c, c, 0.7)


def blob(cx, cy, r, seed, n=72, wob=(0.09, 0.05, 0.03)):
    pts = []
    for i in range(n):
        t = 2 * math.pi * i / n
        k = 1 + wob[0] * math.sin(3 * t + seed) + wob[1] * math.sin(5 * t + 2 * seed) + wob[2] * math.sin(7 * t + 3 * seed)
        pts.append((cx + r * k * math.cos(t), cy + r * k * math.sin(t)))
    return pts


def until_inside(line, ring, step=0.02):
    """沿折线走，碰到 ring 就停：河画到旧湖岸为止。"""
    out = [line[0]]
    for a, b in zip(line, line[1:]):
        n = max(1, int(math.dist(a, b) / step))
        for i in range(1, n + 1):
            p = (a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n)
            if pip(p, ring):
                return out
            out.append(p)
    return out


def ribbon(line, w):
    """折线加宽成带子（地面坐标）。"""
    left, right = [], []
    for i, p in enumerate(line):
        a = line[max(0, i - 1)]
        b = line[min(len(line) - 1, i + 1)]
        dx, dy = b[0] - a[0], b[1] - a[1]
        m = math.hypot(dx, dy) or 1
        nx, ny = -dy / m * w / 2, dx / m * w / 2
        left.append((p[0] + nx, p[1] + ny))
        right.append((p[0] - nx, p[1] - ny))
    return left + right[::-1]


def cone(s, iso, x, y, z, r, h, color):
    cx, cy = iso.p(x, y, z)
    ax, ay = iso.p(x, y, z + h)
    rx, ry = 1.2247 * r * iso.u, 0.7071 * r * iso.u
    s.add(f'<ellipse cx="{cx + rx * 0.5:.1f}" cy="{cy + ry * 0.4:.1f}" rx="{rx * 1.1:.1f}" ry="{ry * 0.9:.1f}" '
          f'fill="{SHADE}" fill-opacity="0.13"/>')
    s.add(f'<path d="M{cx - rx:.1f},{cy:.1f} L{ax:.1f},{ay:.1f} L{cx:.1f},{cy + ry:.1f} '
          f'A{rx:.1f},{ry:.1f} 0 0 1 {cx - rx:.1f},{cy:.1f} Z" fill="{mix(color, 0.04)}"/>')
    s.add(f'<path d="M{cx + rx:.1f},{cy:.1f} L{ax:.1f},{ay:.1f} L{cx:.1f},{cy + ry:.1f} '
          f'A{rx:.1f},{ry:.1f} 0 0 0 {cx + rx:.1f},{cy:.1f} Z" fill="{mix(color, 0.26)}"/>')


def tree(s, iso, x, y, z=0.0, k=1.0):
    box(s, iso, x - 0.04 * k, y - 0.04 * k, z, 0.08 * k, 0.08 * k, 0.18 * k, "#7a5a3a", edge=False, hl=False)
    cone(s, iso, x, y, z + 0.15 * k, 0.28 * k, 0.55 * k, OLIVE)
    cone(s, iso, x, y, z + 0.42 * k, 0.2 * k, 0.45 * k, lift(OLIVE, 0.12))


def house(s, iso, x, y, w, d, h, rh, wall=CARD, roof=RED):
    box_shadow(s, iso, x, y, 0, w, d, h + rh * 0.6)
    box(s, iso, x, y, 0, w, d, h, wall, hl=False, notop=True)
    P = iso.p
    ym = y + d / 2
    s.poly([P(x, y, h), P(x + w, y, h), P(x + w, ym, h + rh), P(x, ym, h + rh)], lift(roof, 0.12), mix(roof, 0.5), 1)
    s.poly([P(x + w, y, h), P(x + w, y + d, h), P(x + w, ym, h + rh)], mix(wall, tone(1, 0)), mix(wall, 0.5), 1)
    s.poly([P(x, ym, h + rh), P(x + w, ym, h + rh), P(x + w, y + d, h), P(x, y + d, h)], mix(roof, 0.1), mix(roof, 0.5), 1)


def ship(s, iso, x, y, z, k=1.0):
    hull_pts = [(x, y), (x + 0.75 * k, y), (x + 1.0 * k, y + 0.17 * k), (x + 0.75 * k, y + 0.34 * k), (x, y + 0.34 * k)]
    shadow(s, iso, hull_pts, z, 0.25 * k)
    prism(s, iso, hull_pts, z, z + 0.22 * k, "#8a4a2c", top="#a86a48", seams=True)
    box(s, iso, x + 0.1 * k, y + 0.07 * k, z + 0.22 * k, 0.32 * k, 0.2 * k, 0.2 * k, CARD)
    box(s, iso, x + 0.2 * k, y + 0.13 * k, z + 0.42 * k, 0.06 * k, 0.06 * k, 0.3 * k, SLATE, hl=False)


def leader(s, a, b, label, size=30, anchor="start", fill=INK, dot=True):
    """注记：字留在屏幕平面，用细引线连到物体上。"""
    s.line(a, b, INK, 1.6)
    if dot:
        s.add(f'<circle cx="{a[0]:.1f}" cy="{a[1]:.1f}" r="5" fill="{CARD}" stroke="{INK}" stroke-width="2"/>')
    dx = 10 if anchor == "start" else -10
    s.text(b[0] + dx, b[1] + size * 0.35, label, size, fill, SANS, 700, anchor, halo=PAPER)


def extruded(s, x, y, parts, face, side, depth, fam=SERIF, weight=900, anchor="start"):
    """立体字：同一行字沿轴测 −y 方向（右上 30°）叠若干层做厚度，最后盖正面。parts=[(字, 字号[, 前空])]。"""
    raw = "".join(f'<tspan font-size="{p[1]:g}"' + (f' dx="{p[2]:g}"' if len(p) > 2 else "") + f'>{escape(p[0])}</tspan>'
                  for p in parts)
    size = max(p[1] for p in parts)
    steps = max(2, int(depth / 1.2))
    for i in range(steps, 0, -1):
        k = depth * i / steps
        s.text(x + C30 * k, y - 0.5 * k, raw, size, side if i < steps else mix(side, 0.3), fam, weight, anchor, raw=True)
    s.text(x, y, raw, size, face, fam, weight, anchor, raw=True)


def slab_card(s, x, y, w, h, depth=16, color=CARD, lift_z=0):
    """立着的厚卡片：正面朝镜头，厚度沿右上 30° 退后；lift_z 是悬空高度，决定地面影子的偏移和虚实。"""
    dx, dy = C30 * depth, -0.5 * depth
    if lift_z:                                 # 软影子：几层逐渐收小的半透明圆角矩形叠出来，不用模糊
        ox, oy = 0.5 * lift_z, 0.7 * lift_z
        n = 7
        for i in range(n):
            g = (n - 1 - i) / (n - 1) * 0.45 * lift_z - 4
            s.add(f'<rect x="{x + ox - g:.1f}" y="{y + oy - g:.1f}" width="{w + 2 * g:.1f}" height="{h + 2 * g:.1f}" '
                  f'rx="{max(4, 8 + g):.1f}" fill="{SHADE}" fill-opacity="{0.028 + 0.012 * 25 / (lift_z + 5):.3f}"/>')
    s.poly([(x, y), (x + w, y), (x + w + dx, y + dy), (x + dx, y + dy)], lift(color, 0.6), mix(color, 0.35), 1)
    s.poly([(x + w, y), (x + w + dx, y + dy), (x + w + dx, y + h + dy), (x + w, y + h)], mix(color, 0.2), mix(color, 0.35), 1)
    s.poly([(x, y), (x + w, y), (x + w, y + h), (x, y + h)], color, mix(color, 0.3), 1.2)


# ======================================================================
# 01 片头
# ======================================================================
def scene_title():
    s = Svg()
    s.text(96, 100, "真真", 40, RED, SERIF, 900)
    s.text(190, 100, "纸模沙盘 · 风格样张", 26, MUTED, SANS)
    tag(s, 96, 330, "专题")
    s.text(90, 520, "中亚的水", 150, INK, SERIF, 900)
    s.add(f'<rect x="98" y="560" width="120" height="8" fill="{RED}"/>')
    s.text(98, 630, "两条河、五个国家，和一片正在消失的海", 40, MUTED, SANS)
    s.text(98, 690, "2026 年 12 月", 30, MUTED, SANS)

    iso = Iso(1400, 290, 50)
    N = 10
    s.add(f'<ellipse cx="1400" cy="880" rx="520" ry="70" fill="url(#soft)"/>')
    box(s, iso, 0, 0, -1, N, N, 1, BOARD, notop=True, layers=3)

    S0 = blob(4.3, 4.6, 3.2, 0.6)
    S1 = blob(4.05, 4.3, 2.35, 1.7)
    S2 = blob(3.75, 3.95, 1.55, 2.9)
    ring_cols = ["#e6dac0", "#dccfb2", "#d3c3a2"]
    # 由深到浅：坑底、内壁、台地、内壁……最后是带洞的板面。台地就是一圈圈旧湖岸。
    s.poly([iso.p(x, y, -0.75) for x, y in S2], ring_cols[2])
    lakes = (blob(3.05, 3.2, 0.62, 4.0), blob(4.35, 4.5, 0.8, 5.1))
    for w in lakes:
        s.poly([iso.p(x, y, -0.74) for x, y in w], WATER, mix(WATER, 0.3), 1.2)
    pit(s, iso, S2, -0.5, -0.75, ring_cols[2])
    s.rings([[iso.p(x, y, -0.5) for x, y in S1], [iso.p(x, y, -0.5) for x, y in S2]], ring_cols[1])
    pit(s, iso, S1, -0.25, -0.5, ring_cols[1])
    s.rings([[iso.p(x, y, -0.25) for x, y in S0], [iso.p(x, y, -0.25) for x, y in S1]], ring_cols[0])
    pit(s, iso, S0, 0, -0.25, ring_cols[0])
    # 搁浅的船：在最外一圈台地上找个靠前、放得下的位置
    k = 0.95

    def fits(x, y):
        foot = [(x - 0.1, y - 0.1), (x + 1.1 * k, y - 0.1), (x + 1.1 * k, y + 0.44 * k), (x - 0.1, y + 0.44 * k)]
        return all(pip(p, S0) and not pip(p, S1) for p in foot)
    cands = [(4 + i * 0.05, 4 + j * 0.05) for i in range(80) for j in range(80)]
    bx, by = min((c for c in cands if fits(*c)), key=lambda c: (c[0] - 5.6) ** 2 + (c[1] - 6.6) ** 2)
    ship(s, iso, bx, by, -0.25, k)
    sq = [iso.p(0, 0), iso.p(N, 0), iso.p(N, N), iso.p(0, N)]
    s.rings([sq, [iso.p(x, y, 0) for x, y in S0]], BOARD, mix(BOARD, 0.45), 1.2)
    s.line(iso.p(0, N), iso.p(N, N), lift(BOARD, 0.6), 1.6)
    s.line(iso.p(N, 0), iso.p(N, N), lift(BOARD, 0.6), 1.6)

    # 田
    for fx, fy, fw, fd in ((6.3, 7.3, 2.9, 2.1), (0.6, 7.4, 2.2, 1.9)):
        s.poly([iso.p(fx, fy), iso.p(fx + fw, fy), iso.p(fx + fw, fy + fd), iso.p(fx, fy + fd)], "#d7d3a6", mix("#d7d3a6", 0.3), 1)
        r = fy + 0.25
        while r < fy + fd:
            s.line(iso.p(fx + 0.1, r), iso.p(fx + fw - 0.1, r), mix("#d7d3a6", 0.22), 2)
            r += 0.3
    # 河：地面上的窄槽，流到旧湖岸就断了
    rivers = [[(10, 6.2), (8.9, 6.0), (8.1, 5.3), (6.6, 5.0)],
              [(3.4, 10), (3.7, 8.9), (4.5, 8.5), (4.6, 7.0)]]
    for r in rivers:
        r = until_inside(r, S0)
        s.poly([iso.p(x, y) for x, y in ribbon(r, 0.36)], mix(BOARD, 0.32))
        s.poly([iso.p(x + 0.03, y + 0.03) for x, y in ribbon(r, 0.24)], WATER)
    # 坝
    box_shadow(s, iso, 8.65, 5.55, 0, 0.22, 1.0, 0.35)
    box(s, iso, 8.65, 5.55, 0, 0.22, 1.0, 0.35, RED)
    # 房、树
    house(s, iso, 7.6, 2.0, 0.8, 0.6, 0.42, 0.3)
    house(s, iso, 8.7, 2.9, 0.7, 0.55, 0.38, 0.28)
    house(s, iso, 1.6, 6.0, 0.75, 0.6, 0.4, 0.28)
    for tx, ty, kk in ((1.0, 1.4, 1.0), (1.8, 0.8, 0.85), (0.8, 2.4, 0.9), (9.1, 1.0, 0.9), (9.3, 4.4, 1.0),
                       (0.7, 5.2, 0.8), (5.9, 9.3, 0.9), (2.6, 9.4, 0.8)):
        tree(s, iso, tx, ty, 0, kk)

    lx, ly = iso.p(4.35, 4.5, -0.74)
    s.text(lx + 62, ly + 12, "咸海", 30, INK, SANS, 700, halo=ring_cols[2])
    leader(s, iso.p(9.75, 6.17), (1640, 790), "锡尔河", 28)
    leader(s, iso.p(3.45, 9.8), (1080, 720), "阿姆河", 28, "end")
    s.save("01-片头.svg")


# ======================================================================
# 02 大数字
# ======================================================================
def scene_number():
    s = Svg()
    header(s, "第一部分 · 消失的海")
    s.text(104, 360, "1960 → 2014", 38, MUTED, SERIF, 700)
    extruded(s, 96, 640, [("约", 96), ("90", 330, 12), ("%", 170, 8)], RED, mix(RED, 0.45), 26)
    s.text(104, 740, "咸海水面缩小的比例", 48, INK, SERIF, 700)
    s.text(104, 796, "以 1960 年的水面为准", 30, MUTED)

    iso = Iso(1330, 345, 64)
    s.add(f'<ellipse cx="1335" cy="745" rx="470" ry="80" fill="url(#soft)"/>')
    box(s, iso, -0.3, -0.3, -0.55, 6.1, 6.1, 0.55, BOARD, layers=2)
    g0, g1, gh = 0.3, 5.2, 0.9                      # 1960 年的水体：只留虚线轮廓
    k = math.sqrt(0.1) * (g1 - g0)                 # 一成面积
    sx, sy = g0 + 0.15, g0 + 0.15                  # 剩下的水靠后角
    P = iso.p
    fill = WATER
    # 虚体的后面三个面
    s.poly([P(g0, g0, 0), P(g1, g0, 0), P(g1, g0, gh), P(g0, g0, gh)], fill, op=0.08)
    s.poly([P(g0, g0, 0), P(g0, g1, 0), P(g0, g1, gh), P(g0, g0, gh)], fill, op=0.08)
    s.poly([P(g0, g0, 0), P(g1, g0, 0), P(g1, g1, 0), P(g0, g1, 0)], fill, op=0.18)
    for a, b in ((P(g0, g0, 0), P(g1, g0, 0)), (P(g0, g0, 0), P(g0, g1, 0)), (P(g0, g0, 0), P(g0, g0, gh))):
        s.line(a, b, mix(WATER, 0.4), 1.6, "6 7", 0.6)
    ship(s, iso, 3.3, 3.6, 0, 1.1)
    ship(s, iso, 1.6, 4.2, 0, 0.8)
    box_shadow(s, iso, sx, sy, 0, k, k, gh)
    box(s, iso, sx, sy, 0, k, k, gh, WATER, top=lift(WATER, 0.15))
    # 虚体前面三个面
    s.poly([P(g1, g0, 0), P(g1, g1, 0), P(g1, g1, gh), P(g1, g0, gh)], fill, op=0.10)
    s.poly([P(g0, g1, 0), P(g1, g1, 0), P(g1, g1, gh), P(g0, g1, gh)], fill, op=0.10)
    s.poly([P(g0, g0, gh), P(g1, g0, gh), P(g1, g1, gh), P(g0, g1, gh)], fill, op=0.06)
    dark = mix(WATER, 0.45)
    for a, b in ((P(g0, g0, gh), P(g1, g0, gh)), (P(g1, g0, gh), P(g1, g1, gh)), (P(g1, g1, gh), P(g0, g1, gh)),
                 (P(g0, g1, gh), P(g0, g0, gh)), (P(g1, g0, 0), P(g1, g1, 0)), (P(g0, g1, 0), P(g1, g1, 0)),
                 (P(g1, g0, 0), P(g1, g0, gh)), (P(g1, g1, 0), P(g1, g1, gh)), (P(g0, g1, 0), P(g0, g1, gh))):
        s.line(a, b, dark, 2, "8 7")
    leader(s, P(g1, g0 + 0.8, gh), (1770, 300), "1960 年的水面", 30, "end")
    leader(s, P(sx + k * 0.5, sy + k * 0.5, gh), (1090, 290), "如今剩下的", 30, "end")
    note(s, "示例数据")
    subtitle(s, "半个多世纪里，咸海的水面缩小了大约九成")
    s.save("02-大数字.svg")


# ======================================================================
# 03 柱状图
# ======================================================================
POP = [("乌兹别克斯坦", 3700), ("哈萨克斯坦", 2030), ("塔吉克斯坦", 1060), ("吉尔吉斯斯坦", 720), ("土库曼斯坦", 700)]


def scene_bars():
    s = Svg()
    header(s, "第二部分 · 谁在用水", "中亚五国人口")
    s.text(104, 330, "五国合计约", 36, MUTED)
    extruded(s, 96, 480, [("8200", 150), ("万", 64, 10)], RED, mix(RED, 0.45), 14)
    s.text(104, 570, "乌兹别克斯坦一国", 36, INK)
    s.text(104, 622, "占了四成多", 36, INK)
    s.text(104, 700, "单位：万人", 26, MUTED)

    iso = Iso(1235, 515, 60)
    L, D, HW = 9.6, 3.2, 4.6
    per = 1.05 / 1000
    s.add(f'<ellipse cx="1330" cy="880" rx="430" ry="60" fill="url(#soft)"/>')
    box(s, iso, -0.25, -0.25, -0.35, L + 0.25, D + 0.25, 0.35, BOARD, layers=1)
    box(s, iso, -0.25, -0.25, 0, L + 0.25, 0.25, HW, PAPER, hl=False)
    box(s, iso, -0.25, 0, 0, 0.25, D, HW, PAPER, hl=False)
    for v in (1000, 2000, 3000, 4000):
        z = v * per
        s.line(iso.p(0, 0, z), iso.p(L, 0, z), FAINT, 1.4, "5 6")
        s.line(iso.p(0, 0, z), iso.p(0, D, z), FAINT, 1.4, "5 6")
        x, y = iso.p(-0.25, D, z)
        s.text(x - 12, y + 9, str(v), 24, MUTED, SANS, 400, "end")
    bars = []
    for i, (name, v) in enumerate(POP):
        bars.append((0.55 + 1.8 * i, 1.0, 1.1, v * per, name, v, i == 0))
    for x, y, w, h, *_ in bars:
        box_shadow(s, iso, x, y, 0, w, w, h, 0.13)
    for x, y, w, h, name, v, hi in sorted(bars, key=lambda b: b[0] + b[1]):
        box(s, iso, x, y, 0, w, w, h, RED if hi else "#d9c39a")
    for x, y, w, h, name, v, hi in bars:
        tx, ty = iso.p(x + w / 2, y + w / 2, h)
        s.text(tx, ty - 26, str(v), 40, RED if hi else INK, SERIF, 700, "middle", halo=PAPER)
        nx, ny = iso.p(x, D + 0.1, 0)
        s.text(nx - 6, ny + 30, name, 28, INK if hi else MUTED, SANS, 700 if hi else 400, "end")
    note(s, "示例数据，取近年估计")
    subtitle(s, "五个国家里，乌兹别克斯坦人口最多")
    s.save("03-柱状图.svg")


# ======================================================================
# 04 地图：五国板块，高度表示人口
# ======================================================================
def pip(pt, poly):
    x, y = pt
    inside = False
    n = len(poly)
    j = n - 1
    for i in range(n):
        xi, yi = poly[i]
        xj, yj = poly[j]
        if (yi > y) != (yj > y) and x < (xj - xi) * (y - yi) / (yj - yi) + xi:
            inside = not inside
        j = i
    return inside


def simplify(pts, eps):
    """道格拉斯—普克抽稀（闭合环）。"""
    def rdp(seq):
        if len(seq) < 3:
            return seq
        a, b = seq[0], seq[-1]
        dx, dy = b[0] - a[0], b[1] - a[1]
        m = math.hypot(dx, dy) or 1e-9
        best, idx = -1, 0
        for i in range(1, len(seq) - 1):
            p = seq[i]
            d = abs(dy * (p[0] - a[0]) - dx * (p[1] - a[1])) / m
            if d > best:
                best, idx = d, i
        if best <= eps:
            return [a, b]
        return rdp(seq[:idx + 1])[:-1] + rdp(seq[idx:])
    k = max(range(len(pts)), key=lambda i: math.dist(pts[0], pts[i]))
    return rdp(pts[:k + 1])[:-1] + rdp(pts[k:] + [pts[0]])[:-1]


def scene_map():
    s = Svg()
    header(s, "第二部分 · 谁在用水", "五国人口，乌兹别克斯坦最多")
    view = json.load(open(os.path.join(REPO, "data/map/views/zhongya.json"), encoding="utf-8"))
    pop = dict((n, v) for n, v in POP)
    regions = {r["id"]: r for r in view["regions"] if r["name"] in pop}
    hgt = {k: 10 + pop[r["name"]] * 0.017 for k, r in regions.items()}
    V0, V1, U0, U1 = 40, 920, 330, 1480
    UC, SC, TILT, Y0 = (U0 + U1) / 2, 1.3, 0.5, 340

    def f(v):
        return 0.86 + 0.14 * (v - V0) / (V1 - V0)

    def P(u, v, z=0.0):
        k = SC * f(v)
        return (960 + (u - UC) * k, Y0 + (v - V0) * SC * TILT - z * k)

    # 经纬网画在桌面上
    pr = view["projection"]

    def lonlat(lon, lat):
        n, F, rho0, k = pr["n"], pr["F"], pr["rho0"], pr["k"]
        rho = F / math.tan(math.pi / 4 + math.radians(lat) / 2) ** n
        th = n * math.radians(lon - pr["lon0"])
        return pr["x0"] + k * rho * math.sin(th), pr["y0"] - k * (rho0 - rho * math.cos(th))

    def inside(u, v):
        return U0 - 60 <= u <= U1 + 60 and V0 - 30 <= v <= V1 + 10
    for lat in (40, 45, 50):
        pts = [lonlat(lon / 2, lat) for lon in range(90, 190)]
        s.pline([P(u, v) for u, v in pts if inside(u, v)], FAINT, 1.3, "4 7")
    for lon in range(55, 90, 5):
        pts = [lonlat(lon, lat / 2) for lat in range(70, 112)]
        s.pline([P(u, v) for u, v in pts if inside(u, v)], FAINT, 1.3, "4 7")

    polys = [(rid, simplify(poly, 1.6)) for rid, r in regions.items() for poly in r["polygons"]]
    polys = [(rid, p) for rid, p in polys if len(p) >= 3]
    bbox = {id(p): (min(a for a, _ in p), min(b for _, b in p), max(a for a, _ in p), max(b for _, b in p)) for _, p in polys}

    def owner(pt, me):
        for rid, p in polys:
            if rid == me:
                continue
            x0, y0, x1, y1 = bbox[id(p)]
            if x0 <= pt[0] <= x1 and y0 <= pt[1] <= y1 and pip(pt, p):
                return rid
        return None

    for rid, p in polys:                     # 桌面上的影子：底面整体往右下挪，挪多少看高度
        h = hgt[rid]
        s.poly([P(u + 0.45 * h, v + 0.4 * h) for u, v in p], SHADE, op=0.12)

    tops = {"UZB": RED}
    for rid, p in sorted(polys, key=lambda t: hgt[t[0]]):
        h = hgt[rid]
        col = tops.get(rid, "#efe3cc")
        # 立面：逐边看朝向和邻居高度，再把相邻、同明暗、同底高的边连成一条带子画，免得一段一段起缝
        runs, cur, key0 = [], [], None
        sg = 1 if area(p) > 0 else -1
        L = len(p)
        for i, (a, b, n) in enumerate(outward(p)):
            m = math.hypot(*n) or 1
            nx, ny = n[0] / m, n[1] / m
            # 明暗按前后各 4 个点连成的弦的朝向算：锯齿状的边界不会一段亮一段暗
            c0, c1 = p[(i - 4) % L], p[(i + 5) % L]
            ex, ey = c1[0] - c0[0], c1[1] - c0[1]
            em = math.hypot(ex, ey) or 1
            sx, sy = (ey / em * sg, -ex / em * sg)
            key = None
            if ny >= 0.05:
                mid = ((a[0] + b[0]) / 2 + nx * 1.6, (a[1] + b[1]) / 2 + ny * 1.6)
                o = owner(mid, rid)
                zl = hgt[o] if o else 0.0
                if zl < h:
                    key = (zl, round((1 - (sx * -0.5 + sy * 0.87)) / 2 * 3))
            if key != key0 and cur:
                runs.append((key0, cur))
                cur = []
            if key is not None:
                cur = cur or [a]
                cur.append(b)
            key0 = key
        if cur:
            runs.append((key0, cur))
        runs.sort(key=lambda r: sum(q[1] for q in r[1]) / len(r[1]))
        for (zl, q), chain in runs:
            c = mix(col, 0.08 + 0.3 * q / 3)
            s.poly([P(*pt, h) for pt in chain] + [P(*pt, zl) for pt in reversed(chain)], c, c, 0.6)
        s.poly([P(u, v, h) for u, v in p], col, mix(col, 0.45), 1.3)

    anchors = {"KAZ": (930, 330), "UZB": (720, 590), "TKM": (640, 760), "KGZ": (1235, 610), "TJK": (1075, 765)}
    for rid, (u, v) in anchors.items():
        r = regions[rid]
        x, y = P(u, v, hgt[rid])
        hi = rid in tops
        s.text(x, y - 6, r["name"], 28, "#ffffff" if hi else INK, SANS, 700, "middle", halo=RED if hi else "#efe3cc")
        s.text(x, y + 34, f"{pop[r['name']]} 万", 32, "#ffffff" if hi else RED, SERIF, 700, "middle",
               halo=RED if hi else "#efe3cc")
    note(s, "示意图，未经审定；板块高度表示人口（示例数据）", 96, 940)
    subtitle(s, "板块越高，人口越多")
    s.save("04-地图.svg")


# ======================================================================
# 05 时间线：四个水槽
# ======================================================================
def scene_timeline():
    s = Svg()
    header(s, "第一部分 · 消失的海", "咸海的半个世纪")
    iso = Iso(600, 300, 62)
    step, size = 3.9, 2.2
    L = 3 * step + size + 0.6
    s.add(f'<ellipse cx="1040" cy="930" rx="560" ry="50" fill="url(#soft)"/>')
    box(s, iso, 0, 0, -0.35, L, size + 0.6, 0.35, BOARD, layers=1)
    xs = [0.3 + i * step for i in range(4)]
    for i in range(3):
        a = iso.p(xs[i] + size + 0.15, 0.3 + size / 2)
        b = iso.p(xs[i + 1] - 0.15, 0.3 + size / 2)
        s.line(a, b, mix(BOARD, 0.35), 3, "2 9")
    y0 = 0.3
    stations = [
        ("1960", "大规模引水种棉开始", [(0, 0, 2.0, 2.0, 1.0)], []),
        ("1987", "湖面退缩，分成南北两片", [(0, 0, 0.75, 2.0, 0.45), (1.15, 0.35, 0.85, 1.65, 0.32)], []),
        ("2005", "北面筑坝，北咸海回升", [(0, 0, 0.75, 2.0, 0.62), (1.25, 0.6, 0.75, 1.4, 0.2)], [(0.8, 0, 0.18, 2.0, 0.7)]),
        ("2014", "南咸海东盆地第一次干涸", [(0, 0, 0.75, 2.0, 0.62), (1.6, 1.35, 0.4, 0.65, 0.1)], [(0.8, 0, 0.18, 2.0, 0.7)]),
    ]
    for i, (yr, txt, waters, dams) in enumerate(stations):
        x0 = xs[i]
        box_shadow(s, iso, x0, y0, 0, size, size, 1.2)
        # 水槽：底板、盐壳、后两面槽壁
        box(s, iso, x0, y0, 0, size, size, 0.12, PAPER_DEEP)
        s.poly([iso.p(x0 + 0.1, y0 + 0.1, 0.121), iso.p(x0 + 2.1, y0 + 0.1, 0.121),
                iso.p(x0 + 2.1, y0 + 2.1, 0.121), iso.p(x0 + 0.1, y0 + 2.1, 0.121)], "#ebe6da", "#d6cfbf", 1)
        box(s, iso, x0, y0, 0.12, size, 0.1, 1.15, CARD, hl=False)
        box(s, iso, x0, y0 + 0.1, 0.12, 0.1, size - 0.1, 1.15, CARD, hl=False)
        items = [(wx, wy, w, d, h, WATER) for wx, wy, w, d, h in waters] + [(wx, wy, w, d, h, RED) for wx, wy, w, d, h in dams]
        for wx, wy, w, d, h, c in sorted(items, key=lambda t: t[0] + t[1]):
            box(s, iso, x0 + 0.1 + wx, y0 + 0.1 + wy, 0.12, w, d, h, c, top=lift(c, 0.15) if c == WATER else None)
        # 前两面槽壁画成半透明，看得见水
        P = iso.p
        xa, xb, ya, yb, za, zb = x0, x0 + size, y0, y0 + size, 0.12, 1.27
        s.poly([P(xb, ya, za), P(xb, yb, za), P(xb, yb, zb), P(xb, ya, zb)], "#ffffff", mix(CARD, 0.45), 1.2, op=0.18)
        s.poly([P(xa, yb, za), P(xb, yb, za), P(xb, yb, zb), P(xa, yb, zb)], "#ffffff", mix(CARD, 0.45), 1.2, op=0.24)
        s.pline([P(xa, ya, zb), P(xb, ya, zb), P(xb, yb, zb), P(xa, yb, zb), P(xa, ya, zb)], mix(CARD, 0.45), 1.4)
        tx, ty = P(x0 + size, y0, zb)
        s.line((tx + 6, ty - 4), (tx + 46, ty - 40), INK, 1.6)
        s.text(tx + 52, ty - 72, yr, 50, RED, SERIF, 700)
        s.text(tx + 52, ty - 32, txt, 28, INK, SANS, 500, halo=PAPER)
    note(s, "示例：年份与事件按公开报道整理，样张未逐项核对")
    subtitle(s, "从开始大规模引水，到东盆地第一次见底，用了五十多年")
    s.save("05-时间线.svg")


# ======================================================================
# 06 要点：悬在不同高度的厚卡片
# ======================================================================
def scene_cards():
    s = Svg()
    header(s, "第一部分 · 消失的海", "海是怎么干的")
    cards = [
        ("1", "上游引水", ["两条河的水大量", "引去浇棉花和稻田"], 70),
        ("2", "入湖锐减", ["流到湖里的水", "一年比一年少"], 45),
        ("3", "越干越咸", ["蒸发多于补给", "湖面退缩、盐分变浓"], 22),
    ]
    x, y, w, h = 130, 300, 500, 410
    for i, (num, head, body, lz) in enumerate(cards):
        cx, cy = x + i * 580, y + i * 70
        slab_card(s, cx, cy, w, h, 18, CARD, lz)
        extruded(s, cx + 44, cy + 150, [(num, 130)], RED, mix(RED, 0.45), 12)
        s.text(cx + 150, cy + 128, head, 52, INK, SERIF, 700)
        s.add(f'<rect x="{cx + 44}" y="{cy + 190}" width="{w - 88}" height="2" fill="{FAINT}"/>')
        for j, line in enumerate(body):
            s.text(cx + 44, cy + 260 + j * 52, line, 34, MUTED)
    note(s, "卡片离桌面越高，影子越远越淡；镜头平移时高的卡片移得多（视差）", 96, 900)
    subtitle(s, "棉田越开越多，湖就越来越小")
    s.save("06-要点卡片.svg")


# ======================================================================
# 00 规范
# ======================================================================
def scene_spec():
    s = Svg()
    s.text(96, 120, "纸模沙盘 · 风格规范", 60, INK, SERIF, 900)
    s.text(100, 172, "所有物件像桌上的纸板模型；同一台轴测相机、同一盏灯；字留在屏幕平面。", 30, MUTED)

    def panel(x, y, w, h, title):
        s.add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="10" fill="{CARD}" fill-opacity="0.55" '
              f'stroke="{FAINT}" stroke-width="1.2"/>')
        s.text(x + 28, y + 50, title, 34, INK, SERIF, 700)

    # A 相机与光
    panel(96, 220, 860, 380, "① 相机与光")
    iso = Iso(330, 440, 80)
    box_shadow(s, iso, 0, 0, 0, 1.2, 1.2, 1.2, 0.16)
    box(s, iso, 0, 0, 0, 1.2, 1.2, 1.2, RED)
    gx, gy = 470, 540                                   # 坐标轴小图
    for (ex, ey), lab, off in (((C30, 0.5), "x", (10, 10)), ((-C30, 0.5), "y", (-24, 10)), ((0, -1), "z", (-8, -10))):
        e = (gx + ex * 56, gy + ey * 56)
        s.line((gx, gy), e, SLATE, 2.4)
        s.text(e[0] + off[0], e[1] + off[1], lab, 24, SLATE, SANS, 700)
    s.line((150, 300), (205, 345), OCHRE, 4)
    s.add(f'<polygon points="212,351 194,346 203,333" fill="{OCHRE}"/>')
    s.text(128, 310, "光", 26, OCHRE, SANS, 700)
    rows = [("顶面", RED, "本色"), ("左前面", mix(RED, tone(0, 1)), "混 6% 深褐"),
            ("右前面", mix(RED, tone(1, 0)), "混 22% 深褐"), ("影子", SHADE, "深褐 15%，落右下")]
    for i, (k, c, v) in enumerate(rows):
        yy = 320 + i * 58
        s.add(f'<rect x="560" y="{yy - 28}" width="34" height="34" rx="4" fill="{c}"'
              + (' fill-opacity="0.3"' if k == "影子" else "") + "/>")
        s.text(610, yy, k, 28, INK, SANS, 700)
        s.text(720, yy, v, 26, MUTED)
    s.text(560, 565, "等轴测，x、y 轴各偏 30°，无透视", 24, MUTED)

    # B 色板
    panel(980, 220, 844, 380, "② 色板（沿用报纸配色）")
    iso = Iso(0, 0, 46)
    sw = [("报纸红", RED), ("纸", PAPER), ("底板", BOARD), ("水", WATER), ("赭", OCHRE), ("石板", SLATE), ("橄榄", OLIVE)]
    for i, (n, c) in enumerate(sw):
        cx = 1050 + i * 108
        iso.ox, iso.oy = cx + 20, 330
        box(s, iso, 0, 0, 0, 1, 1, 1.2, c)
        s.text(cx + 20, 450, n, 24, INK, SANS, 700, "middle")
        s.text(cx + 20, 480, c, 18, MUTED, SANS, 400, "middle")
    s.text(1008, 560, "暗面不加黑，往深褐 #2b2119 里混；高光只给顶面两条前棱。", 24, MUTED)

    # C 文字
    panel(96, 630, 860, 300, "③ 字留在屏幕平面")
    iso = Iso(250, 770, 50)
    box_shadow(s, iso, 0, 0, 0, 1.6, 1.6, 1.4)
    box(s, iso, 0, 0, 0, 1.6, 1.6, 1.4, WATER)
    leader(s, iso.p(0.8, 0.8, 1.4), (380, 705), "平放，引线连过去", 26)
    s.text(110, 905, "✓ 读得清，版式检查照旧", 26, "#2f6b3a", SANS, 700)
    iso2 = Iso(760, 770, 50)
    box(s, iso2, 0, 0, 0, 1.6, 1.6, 1.4, WATER)
    a = iso2.p(0.15, 1.6, 0.75)
    s.add(f'<text font-family="{SANS}" font-size="24" font-weight="700" fill="{INK}" '
          f'transform="matrix({C30:.3f},0.5,0,1,{a[0]:.1f},{a[1]:.1f})">贴斜面</text>')
    s.text(660, 905, "✗ 歪斜难读", 26, RED, SANS, 700)

    # D 动作
    panel(980, 630, 844, 300, "④ 动作")
    iso = Iso(1110, 770, 50)
    s.poly([iso.p(0, 0, 0), iso.p(1, 0, 0), iso.p(1, 1, 0), iso.p(0, 1, 0)], SHADE, op=0.1)
    box(s, iso, 0, 0, 0, 1, 1, 0.9, RED)
    for a, b in ((iso.p(0, 1, 0.9), iso.p(0, 1, 2.0)), (iso.p(1, 1, 0.9), iso.p(1, 1, 2.0)), (iso.p(1, 0, 0.9), iso.p(1, 0, 2.0))):
        s.line(a, b, RED, 1.6, "5 6")
    s.pline([iso.p(0, 1, 2.0), iso.p(1, 1, 2.0), iso.p(1, 0, 2.0), iso.p(0, 0, 2.0), iso.p(0, 1, 2.0)], RED, 1.6, "5 6")
    s.text(1110, 900, "长出：自下而上", 24, INK, SANS, 700, "middle")
    iso = Iso(1380, 800, 50)
    s.add(f'<ellipse cx="1380" cy="838" rx="55" ry="20" fill="{SHADE}" fill-opacity="0.16"/>')
    box(s, iso, 0, 0, 2.0, 1, 1, 0.7, OCHRE)
    for dx in (-30, 0, 30):
        s.line((1380 + dx, 735), (1380 + dx, 790), MUTED, 1.6, "3 6")
    s.text(1380, 900, "落下：带影子，轻弹", 24, INK, SANS, 700, "middle")
    for i, (lab, op, ln) in enumerate((("远", 0.35, 30), ("中", 0.6, 60), ("近", 0.95, 95))):
        x0, y0 = 1560 + i * 26, 700 + i * 50
        s.add(f'<rect x="{x0}" y="{y0}" width="120" height="70" rx="6" fill="{SLATE}" fill-opacity="{op}"/>')
        s.line((x0 + 135, y0 + 35), (x0 + 135 + ln, y0 + 35), INK, 2.4)
        s.add(f'<polygon points="{x0 + 145 + ln},{y0 + 35} {x0 + 133 + ln},{y0 + 28} {x0 + 133 + ln},{y0 + 42}" fill="{INK}"/>')
        s.text(x0 + 60, y0 + 46, lab, 26, "#ffffff", SANS, 700, "middle")
    s.text(1700, 900, "视差：近快远慢", 24, INK, SANS, 700, "middle")
    s.text(96, 1010, "只用多边形、渐变、透明度；没有模糊和滤镜，Typst 能照画。数据为示例。", 26, MUTED)
    s.save("00-规范.svg")


INDEX = """<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>纸模沙盘 · 三维风格样张</title>
<style>
body{margin:0;background:#2b2119;color:#f6f1e6;font-family:"Noto Sans CJK SC","Microsoft YaHei",sans-serif}
main{max-width:1500px;margin:0 auto;padding:32px}
h1{font-family:"Source Han Serif SC","Source Han Serif CN",serif;font-weight:900;margin:0 0 8px}
p{color:#cfc4b0;margin:0 0 28px}
figure{margin:0 0 40px}
img{width:100%;display:block;border-radius:6px;box-shadow:0 10px 30px rgba(0,0,0,.35)}
figcaption{margin-top:10px;color:#cfc4b0}
</style></head><body><main>
<h1>纸模沙盘 · 三维风格样张</h1>
<p>每一张都是 1920×1080 的成片画面；字幕条和“示例数据”是为了看整体效果。</p>
%s
</main></body></html>
"""


def main():
    os.makedirs(OUT, exist_ok=True)
    scene_spec()
    scene_title()
    scene_number()
    scene_bars()
    scene_map()
    scene_timeline()
    scene_cards()
    caps = [("00-规范.svg", "规范：相机、光、色板、字、动作"), ("01-片头.svg", "片头：等高线纸层做的咸海沙盘"),
            ("02-大数字.svg", "大数字：立体字＋虚实水体对比"), ("03-柱状图.svg", "柱状图：带墙角的轴测柱"),
            ("04-地图.svg", "地图：五国板块按人口抬高，正北朝上"), ("05-时间线.svg", "时间线：四个水槽"),
            ("06-要点卡片.svg", "要点：悬在不同高度的厚卡片")]
    figs = "\n".join(f'<figure><img src="{f}" alt="{c}"><figcaption>{c}</figcaption></figure>' for f, c in caps)
    with open(os.path.join(OUT, "index.html"), "w", encoding="utf-8") as fh:
        fh.write(INDEX.replace("%s", figs))


if __name__ == "__main__":
    main()
