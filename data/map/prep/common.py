"""地图预处理的公用部分：中文名表、投影公式、读数据。

投影公式与 data/map/说明.md 第 4 节逐字对应；Zig 侧照此实现。
"""
from __future__ import annotations

import math
import os
from pathlib import Path

import numpy as np
import shapefile
from shapely.geometry import shape

ROOT = Path(__file__).resolve().parents[3]          # 仓库根
MAPDIR = ROOT / "data" / "map"
SRC = Path(os.environ.get("MAPSRC", MAPDIR / "src"))  # Natural Earth 原始文件所在（不进仓库）

W, H = 1920, 1080

# ---------------------------------------------------------------------------
# 国家与地区的标准中文简称。默认取 Natural Earth 的 NAME_ZH，这里只列需要改的。
# 依据：外交部“国家和组织”栏目与新华社通行写法；地区称谓与报纸相同。
# ---------------------------------------------------------------------------
NAME_OVERRIDE = {
    "CHN": "中国",
    "TWN": "中国台湾",
    "HKG": "中国香港",
    "MAC": "中国澳门",
    "KAS": "克什米尔",
    "KOR": "韩国",
    "PRK": "朝鲜",
    "ARE": "阿联酋",
    "SAU": "沙特阿拉伯",
    "COD": "刚果（金）",
    "COG": "刚果（布）",
    "CAF": "中非",
    "BIH": "波黑",
    "IOA": "澳大利亚印度洋领地",
    "FLK": "马尔维纳斯群岛（福克兰群岛）",
    "ESB": "英属泽凯利亚基地区",
    "WSB": "英属阿克罗蒂里基地区",
    "ALD": "奥兰群岛",
    "USA": "美国",
    "GBR": "英国",
    "RUS": "俄罗斯",
    "MNG": "蒙古国",
}

# 中国的下级区域
PARENT = {"TWN": "CHN", "HKG": "CHN", "MAC": "CHN"}


def zh_name(a3: str, ne_name: str | None = None) -> str:
    return NAME_OVERRIDE.get(a3) or ne_name or a3


# ---------------------------------------------------------------------------
# 投影：单位球上的正算（经纬度 → X, Y），再线性换算到画面像素：
#   x = x0 + k * X
#   y = y0 - k * Y
# 经差 Δλ = λ - λ0 先归到 [-180°, 180°)。
# ---------------------------------------------------------------------------
EE_A1, EE_A2, EE_A3, EE_A4 = 1.340264, -0.081106, 0.000893, 0.003796
EE_M = math.sqrt(3.0) / 2.0


def wrap_dlon(dlon):
    return (np.asarray(dlon, dtype=float) + 180.0) % 360.0 - 180.0


def lcc_constants(lat0, lat1, lat2):
    p0, p1, p2 = (math.radians(v) for v in (lat0, lat1, lat2))
    t = lambda p: math.tan(math.pi / 4 + p / 2)
    if abs(p1 - p2) < 1e-12:
        n = math.sin(p1)
    else:
        n = math.log(math.cos(p1) / math.cos(p2)) / math.log(t(p2) / t(p1))
    F = math.cos(p1) * t(p1) ** n / n
    rho0 = F / t(p0) ** n
    return n, F, rho0


def lcc_xy(dlon, lat, lat0, lat1, lat2):
    """dlon 为已经归好的经差（度）。返回单位球上的 X, Y。"""
    n, F, rho0 = lcc_constants(lat0, lat1, lat2)
    phi = np.radians(np.asarray(lat, dtype=float))
    rho = F / np.tan(np.pi / 4 + phi / 2) ** n
    theta = n * np.radians(np.asarray(dlon, dtype=float))
    return rho * np.sin(theta), rho0 - rho * np.cos(theta)


def eqearth_xy(dlon, lat):
    lam = np.radians(np.asarray(dlon, dtype=float))
    phi = np.radians(np.asarray(lat, dtype=float))
    th = np.arcsin(EE_M * np.sin(phi))
    th2 = th * th
    th6 = th2 * th2 * th2
    X = 2 * math.sqrt(3) * lam * np.cos(th) / (3 * (9 * EE_A4 * th6 * th2 + 7 * EE_A3 * th6 + 3 * EE_A2 * th2 + EE_A1))
    Y = th * (EE_A1 + EE_A2 * th2 + th6 * (EE_A3 + EE_A4 * th2))
    return X, Y


class Projection:
    """一个视野的投影：参数 + 缩放平移。"""

    def __init__(self, kind, lon0, lat0=None, lat1=None, lat2=None):
        self.kind, self.lon0 = kind, lon0
        self.lat0, self.lat1, self.lat2 = lat0, lat1, lat2
        self.k, self.x0, self.y0 = 1.0, 0.0, 0.0

    def unit(self, dlon, lat):
        if self.kind == "lcc":
            return lcc_xy(dlon, lat, self.lat0, self.lat1, self.lat2)
        return eqearth_xy(dlon, lat)

    def px_rel(self, dlon, lat):
        X, Y = self.unit(dlon, lat)
        return self.x0 + self.k * X, self.y0 - self.k * Y

    def px(self, lon, lat):
        return self.px_rel(wrap_dlon(np.asarray(lon, dtype=float) - self.lon0), lat)

    def fit(self, lon_w, lon_e, lat_s, lat_n, rect):
        """让经纬度范围（按边界密集取点）正好放进画面矩形 rect=(x0,y0,x1,y1)，居中。"""
        lons = np.linspace(lon_w, lon_e, 400)
        lats = np.linspace(lat_s, lat_n, 400)
        bl = np.concatenate([lons, lons, np.full(400, lon_w), np.full(400, lon_e)])
        bt = np.concatenate([np.full(400, lat_s), np.full(400, lat_n), lats, lats])
        X, Y = self.unit(bl - self.lon0, bt)   # 范围不跨切割经线，直接相减
        self.fit_unit(X, Y, rect)

    def fit_unit(self, X, Y, rect):
        """让单位球坐标点集正好放进画面矩形 rect=(x0,y0,x1,y1)，居中。"""
        bw, bh = X.max() - X.min(), Y.max() - Y.min()
        rx0, ry0, rx1, ry1 = rect
        self.k = min((rx1 - rx0) / bw, (ry1 - ry0) / bh)
        cx, cy = (X.max() + X.min()) / 2, (Y.max() + Y.min()) / 2
        self.x0 = (rx0 + rx1) / 2 - self.k * cx
        self.y0 = (ry0 + ry1) / 2 + self.k * cy

    def to_json(self):
        d = {"kind": self.kind, "lon0": self.lon0}
        if self.kind == "lcc":
            n, F, rho0 = lcc_constants(self.lat0, self.lat1, self.lat2)
            d.update({"lat0": self.lat0, "lat1": self.lat1, "lat2": self.lat2,
                      "n": round(n, 12), "F": round(F, 12), "rho0": round(rho0, 12)})
        d.update({"k": round(self.k, 6), "x0": round(self.x0, 4), "y0": round(self.y0, 4)})
        return d

    def reload(self):
        """按写进 JSON 的取整参数重设，保证 test_points 与 JSON 参数完全一致。"""
        self.k, self.x0, self.y0 = round(self.k, 6), round(self.x0, 4), round(self.y0, 4)

    def pyproj_check(self, lon, lat):
        """用 pyproj 独立核对单位球公式（返回 X, Y）。"""
        from pyproj import Proj
        if self.kind == "lcc":
            p = Proj(proj="lcc", lat_0=self.lat0, lat_1=self.lat1, lat_2=self.lat2, lon_0=self.lon0, R=1.0)
        else:
            p = Proj(proj="eqearth", lon_0=self.lon0, R=1.0)
        return p(lon, lat)


# ---------------------------------------------------------------------------
# 读 Natural Earth
# ---------------------------------------------------------------------------
def reader(name):
    return shapefile.Reader(str(SRC / name / f"{name}.shp"), encoding="utf-8")


def features(name):
    r = reader(name)
    for rec, sh in zip(r.records(), r.shapes()):
        if sh.shapeType == 0:
            continue
        yield rec.as_dict(), shape(sh.__geo_interface__)
