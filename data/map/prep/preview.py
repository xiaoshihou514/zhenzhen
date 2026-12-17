"""给每个视野出一张预览 PNG，并用一份独立实现的换算（只读 JSON 里的参数）核对 test_points。

用法（在远端）：uv run --frozen python preview.py <视野目录> <输出目录>
需要 typst 与字体目录（环境变量 ZZ_FONTS，默认 $ZZ_HOME/fonts）。
"""
from __future__ import annotations

import json
import math
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent

# 演示：着色与标注。地点坐标只在预览里写死；正式出片时由 zz 查地名库。
DEMOS = {
    "zhongguo": [("", ["中国"], [("北京", 116.4074, 39.9042), ("台北", 121.5654, 25.0330)]),
                 ("-yinba", ["印度", "巴基斯坦"], [("新德里", 77.2090, 28.6139), ("伊斯兰堡", 73.0479, 33.6844)])],
    "dongya": [("", ["日本"], [("东京", 139.6917, 35.6895), ("北京", 116.4074, 39.9042)]),
               ("-zhongguo", ["中国"], [("台北", 121.5654, 25.0330), ("香港", 114.1694, 22.3193)])],
    "riben": [("", ["日本"], [("东京", 139.6917, 35.6895), ("大阪", 135.5023, 34.6937)])],
    "chaoxian-bandao": [("", ["韩国"], [("首尔", 126.9780, 37.5665), ("平壤", 125.7625, 39.0392)])],
    "dongnanya": [("", ["菲律宾"], [("马尼拉", 120.9842, 14.5995), ("河内", 105.8342, 21.0278)])],
    "yatai": [("", ["澳大利亚", "中国"], [("悉尼", 151.2093, -33.8688), ("北京", 116.4074, 39.9042)])],
    "shijie": [("", ["美国"], [("华盛顿", -77.0369, 38.9072), ("北京", 116.4074, 39.9042)])],
    "zhongya": [("", ["哈萨克斯坦", "乌兹别克斯坦", "吉尔吉斯斯坦", "塔吉克斯坦", "土库曼斯坦"],
                 [("阿斯塔纳", 71.4704, 51.1605), ("塔什干", 69.2401, 41.2995), ("阿什哈巴德", 58.3261, 37.9601)]),
                ("-zhongguo", ["中国"], [("乌鲁木齐", 87.6168, 43.8256), ("喀什", 75.9898, 39.4677)])],
}


def project(p, lon, lat):
    """只用 JSON 里的参数换算，与说明第 4 节的公式一致（Zig 侧照此实现）。"""
    dlon = (lon - p["lon0"] + 180.0) % 360.0 - 180.0
    lam = math.radians(dlon)
    phi = math.radians(lat)
    if p["kind"] == "lcc":
        n, F, rho0 = p["n"], p["F"], p["rho0"]
        rho = F / math.tan(math.pi / 4 + phi / 2) ** n
        X, Y = rho * math.sin(n * lam), rho0 - rho * math.cos(n * lam)
    else:
        A1, A2, A3, A4 = 1.340264, -0.081106, 0.000893, 0.003796
        th = math.asin(math.sqrt(3) / 2 * math.sin(phi))
        X = 2 * math.sqrt(3) * lam * math.cos(th) / (3 * (9 * A4 * th ** 8 + 7 * A3 * th ** 6 + 3 * A2 * th ** 2 + A1))
        Y = A4 * th ** 9 + A3 * th ** 7 + A2 * th ** 3 + A1 * th
    return p["x0"] + p["k"] * X, p["y0"] - p["k"] * Y


def check(name, p, pts):
    worst = 0.0
    for t in pts:
        x, y = project(p, t["lon"], t["lat"])
        worst = max(worst, abs(x - t["x"]), abs(y - t["y"]))
    assert worst < 1e-3, (name, worst)
    return worst


def main():
    views = Path(sys.argv[1])
    out = Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    zz_home = Path(os.environ["ZZ_HOME"])
    fonts = os.environ.get("ZZ_FONTS", str(zz_home / "fonts"))
    typst = os.environ.get("TYPST", "typst")
    root = Path("/")
    for f in sorted(views.glob("*.json")):
        v = json.loads(f.read_text(encoding="utf-8"))
        w = check(v["name"], v["projection"], v["test_points"])
        if "inset" in v:
            check(v["name"] + "附图", v["inset"]["projection"], v["inset"]["test_points"])
        print(f"{v['name']}：test_points 核对通过（最大偏差 {w:.2e} 像素）")
        for suffix, hl, pins in DEMOS.get(f.stem, []):
            demo = {"highlight": hl, "pins": []}
            for label, lon, lat in pins:
                x, y = project(v["projection"], lon, lat)
                demo["pins"].append({"x": round(x, 1), "y": round(y, 1), "label": label})
            dpath = out / f"{f.stem}{suffix}.demo.json"
            dpath.write_text(json.dumps(demo, ensure_ascii=False), encoding="utf-8")
            png = out / f"{f.stem}{suffix}.png"
            cmd = [typst, "compile", "--root", str(root), "--font-path", fonts, "--ignore-system-fonts",
                   "--ppi", "72", "--input", f"view={f.resolve()}", "--input", f"demo={dpath.resolve()}",
                   str(HERE / "preview.typ"), str(png)]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                print(r.stderr)
                raise SystemExit(f"typst 失败：{f.stem}{suffix}")
            print(f"  → {png.name}")


if __name__ == "__main__":
    main()
