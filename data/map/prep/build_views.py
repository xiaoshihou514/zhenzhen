"""生成 data/map/views/<视野>.json。

用法（在远端，见说明）：uv run --frozen python build_views.py [输出目录]
"""
from __future__ import annotations

import json
import math
import sys
from pathlib import Path

import numpy as np
import shapely
from shapely.geometry import (GeometryCollection, LineString, MultiLineString, MultiPolygon, Point, Polygon, box)
from shapely.ops import linemerge, unary_union

from common import MAPDIR, PARENT, H, W, Projection, features, wrap_dlon, zh_name
import views_config as C

R_EARTH = 6371008.8
SCREEN_M = 0.5          # 名义比例尺的假设：1920 像素宽的画面在屏幕上约 0.5 米宽


# ---------------------------------------------------------------------------
# 1. 全球区域（经纬度）
# ---------------------------------------------------------------------------
def polys_of(g):
    if g.is_empty:
        return []
    if isinstance(g, Polygon):
        return [g]
    if isinstance(g, MultiPolygon):
        return list(g.geoms)
    if isinstance(g, GeometryCollection):
        out = []
        for x in g.geoms:
            out += polys_of(x)
        return out
    return []


def lines_of(g):
    if g.is_empty:
        return []
    if isinstance(g, LineString):
        return [g]
    if isinstance(g, MultiLineString):
        return list(g.geoms)
    if isinstance(g, GeometryCollection):
        out = []
        for x in g.geoms:
            out += lines_of(x)
        return out
    return []


def mpoly(parts):
    parts = [p for p in parts if not p.is_empty and p.area > 0]
    return MultiPolygon(parts) if parts else MultiPolygon()


def load_world():
    regs = {}
    for d, g in features("ne_10m_admin_0_countries_chn"):
        a3 = d["ADM0_A3"]
        regs[a3] = {"id": a3, "name": zh_name(a3, d["NAME_ZH"]), "parent": PARENT.get(a3),
                    "geom": shapely.make_valid(g), "label": C.LABEL_POINT.get(a3, (d["LABEL_X"], d["LABEL_Y"]))}
    dis = {d["BRK_NAME"]: shapely.make_valid(g) for d, g in features("ne_10m_admin_0_disputed_areas")}
    log = []

    # 黄岩岛：Natural Earth 中国视角数据里是单独的“Scarborough Reef”，并入中国。
    scr = regs.pop("SCR")
    regs["CHN"]["geom"] = unary_union([regs["CHN"]["geom"], scr["geom"]])
    log.append("黄岩岛（Scarborough Reef）并入中国")

    # 台湾省：中国视角数据里台湾已并入中国；按 Natural Earth 的台湾范围分出“中国台湾”（中国的下级区域）。
    # 金门、马祖、乌丘在行政上属福建省，留在“中国”；钓鱼岛及其附属岛屿属台湾省宜兰县，归“中国台湾”。
    tw_area = dis["Taiwan"].buffer(0.02)
    exclude = unary_union([box(117.0, 23.0, 119.2, 27.0), box(119.8, 25.85, 120.7, 26.6), box(119.3, 24.8, 119.6, 25.2)])
    diaoyu_box = box(123.3, 25.6, 124.7, 26.05)
    china, taiwan = [], []
    for p in polys_of(regs["CHN"]["geom"]):
        rp = p.representative_point()
        if diaoyu_box.contains(rp) or (tw_area.contains(rp) and not exclude.contains(rp)):
            taiwan.append(p)
        else:
            china.append(p)
    regs["CHN"]["geom"] = mpoly(china)
    regs["TWN"] = {"id": "TWN", "name": zh_name("TWN"), "parent": "CHN", "geom": mpoly(taiwan),
                   "label": C.LABEL_POINT["TWN"]}
    log.append(f"从中国分出中国台湾：{len(taiwan)} 个多边形")

    # 南千岛群岛（日称“北方四岛”）：Natural Earth 中国视角数据划给日本；按实际管辖改划俄罗斯（待人工比对）。
    kuril = dis["Kuril Is."].buffer(0.02)
    jp_keep, moved = [], []
    for p in polys_of(regs["JPN"]["geom"]):
        (moved if kuril.contains(p.representative_point()) else jp_keep).append(p)
    regs["JPN"]["geom"] = mpoly(jp_keep)
    regs["RUS"]["geom"] = unary_union([regs["RUS"]["geom"], mpoly(moved)])
    log.append(f"南千岛群岛 {len(moved)} 个多边形从日本改划俄罗斯")

    # 补 Natural Earth 缺的小岛
    for name, lon, lat, r, rid in C.EXTRA_ISLANDS:
        circ = Point(lon, lat).buffer(r, 8)
        if regs[rid]["geom"].distance(Point(lon, lat)) > r:
            regs[rid]["geom"] = unary_union([regs[rid]["geom"], circ])
            log.append(f"补画 {name}（{lon}, {lat}）并入 {rid}")

    # 克什米尔：从印度、巴基斯坦中分出，单独成区（分国设色时不着色）。
    ind, pak = regs["IND"]["geom"], regs["PAK"]["geom"]
    k_in = shapely.make_valid(ind.intersection(unary_union([dis["Jammu and Kashmir"], dis["Siachen Glacier"]])))
    k_pk = shapely.make_valid(pak.intersection(unary_union([dis["Gilgit-Baltistan"], dis["Azad Kashmir"]])))
    k_in = mpoly([p for p in polys_of(k_in) if p.area > 1e-4])
    k_pk = mpoly([p for p in polys_of(k_pk) if p.area > 1e-4])
    regs["IND"]["geom"] = mpoly([p for p in polys_of(ind.difference(k_in)) if p.area > 1e-6])
    regs["PAK"]["geom"] = mpoly([p for p in polys_of(pak.difference(k_pk)) if p.area > 1e-6])
    regs["KAS"] = {"id": "KAS", "name": zh_name("KAS"), "parent": None, "geom": unary_union([k_in, k_pk]),
                   "label": C.LABEL_POINT["KAS"]}
    log.append("克什米尔从印度、巴基斯坦分出，单独成区")
    # 印巴停火线：两控制区的分界
    loc = linemerge(lines_of(k_in.boundary.intersection(k_pk.buffer(0.003))))
    kashmir = {"in": k_in, "pk": k_pk, "loc": loc}

    # 断续线：Natural Earth 中国视角的南海九段 + 自行估绘的东海有关线段
    dashes = [g for d, g in features("ne_10m_admin_0_boundary_lines_maritime_indicator_chn")]
    dashes.append(LineString(C.EAST_DASH))
    return regs, kashmir, dashes, log


# ---------------------------------------------------------------------------
# 2. 投影与裁剪
# ---------------------------------------------------------------------------
def to_rel(geom, lon0):
    """把经纬度几何按切割经线（中央经线 +180°）切开，换成经差坐标 (Δλ, φ)。"""
    cut = (lon0 + 180.0 + 180.0) % 360.0 - 180.0
    out = []
    for lo, hi in ((-180.0, cut), (cut, 180.0)):
        if hi - lo < 1e-9:
            continue
        g = geom.intersection(box(lo, -90, hi, 90))
        if g.is_empty:
            continue
        shift = -360.0 * round(((lo + hi) / 2 - lon0) / 360.0)
        out.append(shapely.transform(g, lambda a, s=shift: np.column_stack([a[:, 0] - lon0 + s, a[:, 1]])))
    return out


def project_geom(geom, proj, window, clip):
    """经纬度几何 → 画面像素几何（已裁到 clip 矩形）。"""
    parts = []
    for g in to_rel(geom, proj.lon0):
        g = g.intersection(window)
        if g.is_empty:
            continue
        g = shapely.segmentize(g, 0.5)

        def f(a):
            x, y = proj.px_rel(a[:, 0], a[:, 1])
            return np.column_stack([x, y])
        g = shapely.transform(g, f)
        if g.geom_type in ("Polygon", "MultiPolygon", "GeometryCollection"):
            g = shapely.make_valid(g)
        g = g.intersection(clip)
        if not g.is_empty:
            parts.append(g)
    return unary_union(parts) if parts else GeometryCollection()


def window_for(view_extent, proj, margin=35.0):
    w, e, s, n = view_extent
    lo = max(-180.0, w - proj.lon0 - margin)
    hi = min(180.0, e - proj.lon0 + margin)
    s_min = -89.999 if proj.kind == "eqearth" else -70.0
    return box(lo, max(s_min, s - margin), hi, min(89.999, n + margin))


# ---------------------------------------------------------------------------
# 3. 导出
# ---------------------------------------------------------------------------
def r1(v):
    return round(float(v), 1)


def ring_out(coords):
    pts = []
    for x, y in coords[:-1] if coords[0] == coords[-1] else coords:
        p = [r1(x), r1(y)]
        if not pts or p != pts[-1]:
            pts.append(p)
    if len(pts) > 1 and pts[0] == pts[-1]:
        pts.pop()
    return pts if len(pts) >= 3 else None


def rings_out(g):
    out = []
    for p in polys_of(g):
        for ring in [p.exterior, *p.interiors]:
            r = ring_out(list(ring.coords))
            if r:
                out.append(r)
    return out


def line_out(ls):
    pts = []
    for x, y in ls.coords:
        p = [r1(x), r1(y)]
        if not pts or p != pts[-1]:
            pts.append(p)
    return pts if len(pts) >= 2 else None


def lines_out(g, kind, out, minlen=0.0):
    g = linemerge(lines_of(g)) if lines_of(g) else g
    for ls in lines_of(g):
        if ls.length < minlen:
            continue
        p = line_out(ls)
        if p:
            out.append({"kind": kind, "points": p})


def pair_kind(a, b):
    s = {a, b}
    if s in ({"CHN", "HKG"}, {"CHN", "MAC"}):
        return "特别行政区界"
    if "KAS" in s and (s & {"IND", "PAK"}):
        return "未定界"
    if s == {"PRK", "KOR"}:
        return "军事分界线"
    return "国界"


def build_layer(regs, kashmir, dashes, proj, window, clip, tol, scale_den, min_dot, key_islands=True, crop=None):
    """在一个投影、一个裁剪矩形下生成 regions、lines 与几何（供标注避让用）。"""
    geo = {}
    for rid, r in regs.items():
        g = project_geom(r["geom"], proj, window, clip)
        g = mpoly([p for p in polys_of(g) if p.area > 0.01])
        if not g.is_empty:
            geo[rid] = g
    ids = list(geo)
    # 拓扑一致的简化（共边两侧同样简化）
    try:
        simp = shapely.coverage_simplify(np.array([geo[i] for i in ids], dtype=object), tol)
        geo = {i: shapely.make_valid(g) for i, g in zip(ids, simp)}
    except Exception as e:  # noqa: BLE001
        print("  coverage_simplify 失败，退回逐个简化：", e)
        geo = {i: g.simplify(tol, preserve_topology=True) for i, g in geo.items()}
    # 去掉太小的碎片（重要岛屿随后补点）
    geo = {i: mpoly([p for p in polys_of(g) if p.area >= 0.8]) for i, g in geo.items()}
    # 重要岛屿：不够大就补一个小圆点
    added = []
    if key_islands:
        for name, lon, lat, rid in C.KEY_ISLANDS:
            x, y = proj.px(lon, lat)
            if crop is not None and not crop.contains(Point(x, y)):
                continue
            if not (clip.bounds[0] <= x <= clip.bounds[2] and clip.bounds[1] <= y <= clip.bounds[3]):
                continue
            g = geo.get(rid, MultiPolygon())
            p = Point(float(x), float(y))
            near = [q for q in polys_of(g) if q.distance(p) < min_dot * 1.5]
            if not near or max(q.area for q in near) < math.pi * min_dot * min_dot:
                geo[rid] = mpoly(polys_of(unary_union([g, p.buffer(min_dot, 4)])))
                added.append(name)
    geo = {i: g for i, g in geo.items() if not g.is_empty}

    lines = []
    # 国界与各类界线：两区域共有的边
    ids = list(geo)
    buf = {i: geo[i].buffer(0.35) for i in ids}
    bounds = {i: geo[i].bounds for i in ids}
    coast_cut = {i: [] for i in ids}
    for ai, a in enumerate(ids):
        for b in ids[ai + 1:]:
            ba, bb = bounds[a], bounds[b]
            if ba[2] < bb[0] - 1 or bb[2] < ba[0] - 1 or ba[3] < bb[1] - 1 or bb[3] < ba[1] - 1:
                continue
            shared = geo[a].boundary.intersection(buf[b])
            if shared.is_empty or shared.length < 0.5:
                continue
            coast_cut[a].append(buf[b])
            coast_cut[b].append(buf[a])
            kind = pair_kind(a, b)
            if kind == "特别行政区界":
                other = b if a == "CHN" else a
                limit = 2.0e7 if other == "HKG" else 2.0e6
                if scale_den >= limit:      # 《规范》第九条：比例尺不大于该值可不表示
                    continue
            lines_out(shared, kind, lines, minlen=0.5)
    # 海岸线：各区域边界去掉与邻区共有的部分
    frame_edge = clip.exterior.buffer(0.05)
    coast = []
    for i in ids:
        bd = geo[i].boundary
        if coast_cut[i]:
            bd = bd.difference(unary_union(coast_cut[i]))
        bd = bd.difference(frame_edge)
        coast.append(bd)
    lines_out(unary_union(coast), "海岸线", lines, minlen=1.0)
    # 印巴停火线
    loc = project_geom(kashmir["loc"], proj, window, clip)
    lines_out(loc.simplify(tol), "停火线", lines, minlen=1.0)
    # 断续线：每一段单独一条
    for d in dashes:
        g = project_geom(d, proj, window, clip)
        lines_out(g.simplify(tol / 2), "断续线", lines, minlen=0.5)

    # 克什米尔色带：分国设色时克什米尔不着色，两控制区内沿停火线两侧和同中国接壤的地段以印、巴颜色作色带
    bands = {}
    if "KAS" in geo:
        k_in = project_geom(kashmir["in"], proj, window, clip)
        k_pk = project_geom(kashmir["pk"], proj, window, clip)
        if k_in.area + k_pk.area > 300:
            chn_b = geo["CHN"].buffer(0.6) if "CHN" in geo else GeometryCollection()
            width = 5.0
            for rid, part, other in (("IND", k_in, k_pk), ("PAK", k_pk, k_in)):
                edge = unary_union([part.boundary.intersection(other.buffer(0.6)), part.boundary.intersection(chn_b)])
                band = part.intersection(edge.buffer(width)).simplify(tol)
                band = mpoly([p for p in polys_of(band) if p.area > 1])
                if not band.is_empty:
                    bands[rid] = band

    regions = []
    order = sorted(ids, key=lambda i: (i not in ("CHN", "TWN", "HKG", "MAC"), i))
    for i in order:
        r = regs[i]
        o = {"id": i, "name": r["name"]}
        if r.get("parent"):
            o["parent"] = r["parent"]
        lx, ly = proj.px(*r["label"])
        if clip.contains(Point(float(lx), float(ly))) and geo[i].buffer(3).contains(Point(float(lx), float(ly))):
            o["label"] = [r1(lx), r1(ly)]
        o["polygons"] = rings_out(geo[i])
        if i in bands:
            o["bands"] = rings_out(bands[i])
        if o["polygons"]:
            regions.append(o)
    return regions, lines, geo, added


def nominal_scale(proj):
    """名义比例尺分母：按画面 1920 像素宽约 0.5 米、投影中心附近的比例估算。"""
    m_per_px = R_EARTH / proj.k
    if proj.kind == "eqearth":
        m_per_px = R_EARTH / proj.k   # 赤道附近
    return m_per_px / (SCREEN_M / W)


def label_box(text, kind, x, y, side="右", k=1.0):
    """估算注记在画面上占的矩形（与 mapdraw.typ 的字号一致）。"""
    n = len(text)
    if kind == "海域":
        big = text in ("太平洋", "印度洋", "大西洋", "北冰洋")
        w, h = (n * 26 * 1.6, 30) if big else (n * 19 * 1.25, 24)
        w, h = w * k, h * k
        return box(x - w / 2, y - h / 2, x + w / 2, y + h / 2)
    if kind in ("岛屿", "群岛", "岛礁"):
        w, h = n * 13 * k, 16 * k
        if side == "左":
            return box(x - 5 - w, y - h / 2, x, y + h / 2)
        if side == "上":
            return box(x - w / 2, y - 5 - h, x + w / 2, y)
        if side == "下":
            return box(x - w / 2, y, x + w / 2, y + 5 + h)
        return box(x, y - h / 2, x + 5 + w, y + h / 2)
    if kind == "地区":
        w, h = n * 15 * 1.3, 18
    else:
        w, h = n * 11, 14
    return box(x - w / 2, y - h / 2, x + w / 2, y + h / 2)


def place_labels(proj, frame, avoid=None, level=9, slug=None, scale_den=1e9, inset=False):
    labels = []
    taken = []
    k = 0.8 if inset else 1.0
    inner = frame.buffer(-8, join_style=2)

    def fits(b, check_taken=True):
        if not inner.contains(b):
            return False
        if avoid is not None and avoid.buffer(8).intersects(b):
            return False
        if check_taken and any(t.intersects(b) for t in taken):
            return False
        return True

    def add(text, kind, x, y, side=None, force=False):
        b = label_box(text, kind, x, y, side or "右", k)
        if not fits(b, check_taken=not force):
            if not force or not frame.contains(Point(x, y)):
                return False
        taken.append(b)
        o = {"text": text, "kind": kind, "x": r1(x), "y": r1(y)}
        if side:
            o["side"] = side
        labels.append(o)
        return True

    # 先放岛屿与克什米尔注记（必须标），再放海域名（放不下就换候选位置或省去）
    for text, kind, lon, lat, views, side in C.ISLAND_LABELS:
        if (inset and "inset" in views) or (not inset and slug in views):
            x, y = proj.px(lon, lat)
            add(text, kind, float(x), float(y), side, force=True)
    if not inset:
        for text, kind, lon, lat in C.KASHMIR_LABELS:
            if kind in ("控制区", "界线注记") and scale_den >= 2.5e7:
                continue
            if kind == "地区" and scale_den >= 1.0e8:
                continue
            x, y = proj.px(lon, lat)
            add(text, kind, float(x), float(y), force=True)
        for text, lv, cands in C.SEA_LABELS:
            if lv > level:
                continue
            for lon, lat in cands:
                x, y = proj.px(lon, lat)
                if add(text, "海域", float(x), float(y)):
                    break
    else:
        x, y = proj.px(114.5, 13.0)
        add("南海", "海域", float(x), float(y))
    return labels


def test_points(proj, clip, n=6):
    pts = []
    for name, lon, lat in C.TEST_CANDIDATES:
        x, y = proj.px(lon, lat)
        if clip.contains(Point(float(x), float(y))):
            X, Y = proj.unit(wrap_dlon(lon - proj.lon0), lat)
            Xp, Yp = proj.pyproj_check(lon, lat)
            assert abs(X - Xp) < 1e-9 and abs(Y - Yp) < 1e-9, (name, X, Xp, Y, Yp)
            pts.append({"name": name, "lon": lon, "lat": lat, "x": round(float(x), 4), "y": round(float(y), 4)})
        if len(pts) >= n:
            break
    assert len(pts) >= 5, f"test_points 不足 5 个：{len(pts)}"
    return pts


def sea_outline(proj):
    """Equal Earth 世界图的地球轮廓（海洋只画在里面）。"""
    lat = np.linspace(-90, 90, 181)
    xl, yl = proj.px_rel(np.full_like(lat, -180.0), lat)
    xr, yr = proj.px_rel(np.full_like(lat, 180.0), lat[::-1])
    pts = [[r1(x), r1(y)] for x, y in zip(np.concatenate([xl, xr]), np.concatenate([yl, yr]))]
    return [pts]


def make_proj(spec):
    if spec[0] == "lcc":
        _, lon0, lat0, lat1, lat2 = spec
        return Projection("lcc", lon0, lat0, lat1, lat2)
    return Projection("eqearth", spec[1])


def build_view(v, regs, kashmir, dashes, tol):
    proj = make_proj(v["proj"])
    if v.get("fit_regions") or v.get("fit_points"):
        xs, ys = [], []
        for rid in v.get("fit_regions", []):
            for g in to_rel(regs[rid]["geom"], proj.lon0):
                for p in polys_of(g):
                    if p.representative_point().y < v.get("fit_lat_min", 17.5) and rid in ("CHN", "TWN"):
                        continue   # 南海诸岛由附图表示，不参与主图范围
                    a = np.asarray(p.exterior.coords)
                    X, Y = proj.unit(a[:, 0], a[:, 1])
                    xs.append(X)
                    ys.append(Y)
        for lon, lat in v.get("fit_points", []):
            X, Y = proj.unit(wrap_dlon(lon - proj.lon0), lat)
            xs.append(np.atleast_1d(X))
            ys.append(np.atleast_1d(Y))
        proj.fit_unit(np.concatenate(xs), np.concatenate(ys), v["rect"])
    else:
        proj.fit(*v["extent"], v["rect"])
    proj.reload()
    clip = box(-20, -20, W + 20, H + 20)
    window = window_for(v["extent"], proj)
    den = nominal_scale(proj)
    min_dot = 1.2 if v["slug"] == "shijie" else 1.6
    out = {"name": v["name"], "slug": v["slug"], "width": W, "height": H,
           "projection": proj.to_json(), "nominal_scale": int(round(den, -5)),
           "line_scale": v.get("line_scale", 1.0)}
    inset_box = None
    inset = None
    if v.get("inset"):
        iv = v["inset"]
        ip = make_proj(iv["proj"])
        # 先按单位尺度求附图宽高比，再定附图框
        ip.fit(*iv["extent"], (0, 0, 1000, 1000))
        lon_w, lon_e, lat_s, lat_n = iv["extent"]
        xs, ys = ip.px(np.array([lon_w, lon_e, lon_w, lon_e, (lon_w + lon_e) / 2]), np.array([lat_s, lat_s, lat_n, lat_n, lat_s]))
        aspect = (xs.max() - xs.min()) / (ys.max() - ys.min())
        bh = iv["box_height"]
        bw = round(bh * aspect)
        ax, ay = iv["anchor"]
        bx0, by0 = ax - bw, ay - bh
        ip.fit(*iv["extent"], (bx0 + 4, by0 + 4, ax - 4, ay - 4))
        ip.reload()
        inset_box = box(bx0, by0, ax, ay)
        iwindow = window_for(iv["extent"], ip, margin=10)
        iden = nominal_scale(ip)
        iregions, ilines, igeo, iadded = build_layer(regs, kashmir, dashes, ip, iwindow, inset_box, tol * 0.8, iden, 1.4)
        ilabels = place_labels(ip, inset_box, inset=True)
        inset = {"name": iv["name"], "box": [bx0, by0, bw, bh], "projection": ip.to_json(),
                 "nominal_scale": int(round(iden, -5)),
                 "test_points": test_points(ip, inset_box, 5),
                 "regions": iregions, "lines": ilines, "labels": ilabels}
        print(f"  附图：框 {[bx0, by0, bw, bh]}，补点 {iadded}")
    crop = None
    regions, lines, geo, added = build_layer(regs, kashmir, dashes, proj, window, clip, tol, den, min_dot, crop=crop)
    out["test_points"] = test_points(proj, box(0, 0, W, H))
    if proj.kind == "eqearth" and v["slug"] == "shijie":
        out["sea"] = sea_outline(proj)
    out["regions"] = regions
    out["lines"] = lines
    out["labels"] = place_labels(proj, box(0, 0, W, H), avoid=inset_box, level=C.SEA_LEVEL[v["slug"]],
                                 slug=v["slug"], scale_den=den)
    if inset:
        out["inset"] = inset
    print(f"  补点 {added}；名义比例尺 1:{den:,.0f}")
    return out


def main():
    outdir = Path(sys.argv[1]) if len(sys.argv) > 1 else MAPDIR / "views"
    outdir.mkdir(parents=True, exist_ok=True)
    regs, kashmir, dashes, log = load_world()
    for line in log:
        print("·", line)
    only = sys.argv[2:] or None
    for v in C.VIEWS:
        if only and v["slug"] not in only:
            continue
        tol = 0.5
        while True:
            print(f"{v['name']}（{v['slug']}）简化容差 {tol:.2f} 像素")
            data = build_view(v, regs, kashmir, dashes, tol)
            text = json.dumps(data, ensure_ascii=False, separators=(",", ":"))
            size = len(text.encode())
            print(f"  {size / 1024:.0f} KB")
            if size <= 420 * 1024 or tol > 3:
                break
            tol *= 1.35
        (outdir / f"{v['slug']}.json").write_text(text, encoding="utf-8")


if __name__ == "__main__":
    main()
