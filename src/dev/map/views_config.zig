//! 八个预设视野的配置：投影、必须放进画面的经纬度范围、标注（原先的 data/map/prep/views_config.py，数据照搬）。
//!
//! 坐标一律是 (经度, 纬度)，单位度，东经、北纬为正。

pub const LL = [2]f64;
pub const Rect = [4]f64;

pub const ProjSpec = union(enum) {
    /// (中央经线, 原点纬度, 标准纬线1, 标准纬线2)
    lcc: [4]f64,
    /// 中央经线
    eqearth: f64,
};

pub const Inset = struct {
    name: []const u8,
    proj: ProjSpec,
    /// 西、东、南、北
    extent: Rect,
    /// 附图高度（像素），宽度按比例
    box_height: f64,
    /// 附图右下角（像素）
    anchor: [2]f64,
};

pub const View = struct {
    slug: []const u8,
    name: []const u8,
    proj: ProjSpec,
    extent: Rect,
    rect: Rect,
    inset: ?Inset = null,
    fit_regions: []const []const u8 = &.{},
    fit_points: []const LL = &.{},
    line_scale: f64 = 1.0,
};

/// 画面矩形（像素）：范围按这个矩形等比放进去并居中。四周留出 5% 安全区附近的余量。
pub const RECT_FULL = Rect{ 60, 50, 1860, 1030 };

/// “南海诸岛”附图：位置在画面右下角（安全区内），大小按《公开地图内容表示规范》第六条的四至
/// （东到马尼拉、西到河内、北到北回归线以南的大陆与台湾岛、南到加里曼丹岛上印尼与马来西亚的全部界线）。
pub const INSET_SCS = Inset{
    .name = "南海诸岛",
    .proj = .{ .lcc = .{ 113.0, 12.0, 5.0, 20.0 } },
    .extent = .{ 105.3, 121.6, 0.6, 24.0 },
    .box_height = 400,
    .anchor = .{ 1824, 1026 },
};

/// 每个视野的“必须放进画面”的内容：fit_regions 这些区域的整体范围，加上 fit_points 这些点；
/// 两者都没有时用 extent 的经纬度矩形。extent 同时决定取数据的经纬度窗口（再向外放 35°）。
pub const VIEWS = [_]View{
    .{ .slug = "zhongguo", .name = "中国", .proj = .{ .lcc = .{ 105.0, 35.0, 25.0, 47.0 } }, .extent = .{ 73.4, 135.2, 18.0, 53.7 }, .rect = .{ 60, 40, 1860, 1040 }, .inset = INSET_SCS, .fit_regions = &.{ "CHN", "TWN" } },
    .{ .slug = "dongya", .name = "东亚", .proj = .{ .lcc = .{ 113.0, 35.0, 25.0, 47.0 } }, .extent = .{ 73.4, 146.0, 18.0, 53.7 }, .rect = .{ 60, 40, 1860, 1040 }, .inset = INSET_SCS, .fit_regions = &.{ "CHN", "TWN", "MNG", "PRK", "KOR" }, .fit_points = &.{ .{ 145.8, 43.4 }, .{ 141.9, 45.55 }, .{ 129.6, 31.0 }, .{ 127.7, 26.1 } } },
    .{ .slug = "riben", .name = "日本", .proj = .{ .lcc = .{ 135.0, 36.0, 30.0, 42.0 } }, .extent = .{ 122.5, 146.0, 24.0, 45.6 }, .rect = RECT_FULL, .fit_points = &.{ .{ 122.9, 24.4 }, .{ 124.6, 25.95 }, .{ 145.85, 43.4 }, .{ 141.9, 45.55 }, .{ 129.3, 33.2 }, .{ 131.3, 24.5 }, .{ 140.0, 34.0 } } },
    .{ .slug = "chaoxian-bandao", .name = "朝鲜半岛", .proj = .{ .lcc = .{ 127.5, 38.0, 34.0, 41.0 } }, .extent = .{ 124.0, 131.0, 33.0, 43.1 }, .rect = RECT_FULL, .fit_regions = &.{ "PRK", "KOR" } },
    .{ .slug = "dongnanya", .name = "东南亚", .proj = .{ .lcc = .{ 115.0, 10.0, 4.0, 20.0 } }, .line_scale = 0.85, .extent = .{ 92.0, 141.0, -11.0, 26.5 }, .rect = RECT_FULL, .fit_regions = &.{ "VNM", "LAO", "KHM", "THA", "MMR", "MYS", "SGP", "IDN", "PHL", "BRN", "TLS" }, .fit_points = &.{ .{ 122.0, 25.3 }, .{ 122.45, 24.05 }, .{ 112.0, 3.4 } } },
    // 中亚：五国全境，连同里海东岸与中国新疆西部（到乌鲁木齐以东）。塔吉克斯坦以南的克什米尔北部必然入画，
    // 所以把整个克什米尔（南到 32.3°N）都放进来，注记才不被画面截断。只含中国的一部分，不附南海诸岛附图。
    .{ .slug = "zhongya", .name = "中亚", .proj = .{ .lcc = .{ 67.0, 44.0, 37.0, 51.0 } }, .extent = .{ 46.0, 90.0, 32.0, 56.0 }, .rect = RECT_FULL, .fit_regions = &.{ "KAZ", "UZB", "KGZ", "TJK", "TKM" }, .fit_points = &.{ .{ 89.2, 43.8 }, .{ 75.3, 32.2 } } },
    .{ .slug = "yatai", .name = "亚太", .proj = .{ .eqearth = 140.0 }, .line_scale = 0.65, .extent = .{ 60.0, 210.0, -48.0, 56.0 }, .rect = RECT_FULL },
    .{ .slug = "shijie", .name = "世界", .proj = .{ .eqearth = 150.0 }, .line_scale = 0.5, .extent = .{ -30.0, 330.0, -90.0, 90.0 }, .rect = .{ 24, 24, 1896, 1056 } },
};

/// 海域名：中国大陆地图的通行名称。每个名称可给几个候选位置，取第一个落在画面里（且不被附图遮住）的。
/// 等级：0 大洋（各视野都标），1 主要海域，2 海湾与较小的海，3 海峡（只在区域视野标）。
pub const Sea = struct { text: []const u8, level: u8, cands: []const LL };
pub const SEA_LABELS = [_]Sea{
    .{ .text = "太平洋", .level = 0, .cands = &.{ .{ 170, 20 }, .{ 150, 33 }, .{ 152, 40 }, .{ 138, 20 } } },
    .{ .text = "太平洋", .level = 0, .cands = &.{.{ -120, -25 }} }, // 世界图上东太平洋
    .{ .text = "印度洋", .level = 0, .cands = &.{ .{ 80, -18 }, .{ 95, -8 } } },
    .{ .text = "大西洋", .level = 0, .cands = &.{.{ -40, 28 }} },
    .{ .text = "大西洋", .level = 0, .cands = &.{.{ -15, -22 }} },
    .{ .text = "北冰洋", .level = 0, .cands = &.{.{ 160, 82 }} },
    .{ .text = "南海", .level = 1, .cands = &.{ .{ 115.2, 15.5 }, .{ 115.5, 19.4 } } },
    .{ .text = "东海", .level = 1, .cands = &.{.{ 125.0, 29.0 }} },
    .{ .text = "黄海", .level = 1, .cands = &.{.{ 123.6, 35.6 }} },
    .{ .text = "渤海", .level = 2, .cands = &.{.{ 120.2, 38.8 }} },
    .{ .text = "日本海", .level = 1, .cands = &.{.{ 134.5, 40.5 }} },
    .{ .text = "鄂霍次克海", .level = 1, .cands = &.{.{ 149.0, 53.0 }} },
    .{ .text = "菲律宾海", .level = 1, .cands = &.{.{ 132.0, 20.0 }} },
    .{ .text = "孟加拉湾", .level = 1, .cands = &.{.{ 88.5, 15.0 }} },
    .{ .text = "阿拉伯海", .level = 1, .cands = &.{.{ 64.0, 15.0 }} },
    .{ .text = "安达曼海", .level = 2, .cands = &.{.{ 96.5, 11.5 }} },
    .{ .text = "泰国湾", .level = 2, .cands = &.{.{ 101.6, 10.3 }} },
    .{ .text = "北部湾", .level = 2, .cands = &.{.{ 107.9, 20.2 }} },
    .{ .text = "爪哇海", .level = 2, .cands = &.{.{ 111.5, -5.0 }} },
    .{ .text = "苏禄海", .level = 2, .cands = &.{.{ 120.3, 8.6 }} },
    .{ .text = "苏拉威西海", .level = 2, .cands = &.{.{ 122.5, 3.6 }} },
    .{ .text = "班达海", .level = 2, .cands = &.{.{ 127.5, -5.6 }} },
    .{ .text = "阿拉弗拉海", .level = 2, .cands = &.{.{ 135.5, -9.6 }} },
    .{ .text = "珊瑚海", .level = 1, .cands = &.{.{ 155.0, -16.0 }} },
    .{ .text = "塔斯曼海", .level = 1, .cands = &.{.{ 160.0, -38.0 }} },
    .{ .text = "白令海", .level = 1, .cands = &.{.{ -178.0, 58.0 }} },
    .{ .text = "地中海", .level = 1, .cands = &.{.{ 18.0, 34.3 }} },
    .{ .text = "红海", .level = 2, .cands = &.{.{ 38.5, 20.5 }} },
    .{ .text = "波斯湾", .level = 2, .cands = &.{.{ 51.5, 27.0 }} },
    .{ .text = "里海", .level = 2, .cands = &.{ .{ 51.0, 41.0 }, .{ 50.6, 43.0 }, .{ 51.5, 39.5 } } },
    .{ .text = "黑海", .level = 2, .cands = &.{ .{ 39.0, 43.2 }, .{ 38.0, 44.0 } } },
    .{ .text = "加勒比海", .level = 1, .cands = &.{.{ -75.0, 15.0 }} },
    .{ .text = "墨西哥湾", .level = 1, .cands = &.{.{ -90.0, 25.0 }} },
    .{ .text = "台湾海峡", .level = 3, .cands = &.{.{ 119.6, 24.0 }} },
    .{ .text = "朝鲜海峡", .level = 3, .cands = &.{.{ 129.0, 34.5 }} },
    .{ .text = "马六甲海峡", .level = 3, .cands = &.{.{ 99.6, 4.2 }} },
    .{ .text = "巴士海峡", .level = 3, .cands = &.{.{ 121.0, 21.0 }} },
    .{ .text = "津轻海峡", .level = 3, .cands = &.{.{ 140.5, 41.45 }} },
    .{ .text = "鞑靼海峡", .level = 3, .cands = &.{.{ 141.3, 50.5 }} },
    .{ .text = "望加锡海峡", .level = 3, .cands = &.{.{ 118.0, -2.0 }} },
};

/// 各视野标到哪一级海域名
pub fn seaLevel(slug: []const u8) u8 {
    const Pair = struct { []const u8, u8 };
    const t = [_]Pair{ .{ "shijie", 1 }, .{ "yatai", 1 }, .{ "dongnanya", 3 }, .{ "zhongguo", 2 }, .{ "dongya", 2 }, .{ "riben", 3 }, .{ "chaoxian-bandao", 3 }, .{ "zhongya", 3 } };
    for (t) |p| if (std.mem.eql(u8, p[0], slug)) return p[1];
    return 9;
}

/// 重要岛屿：在所有画面里都不得漏画（不够大时补画一个小圆点，并入所属区域）。
pub const KeyIsland = struct { name: []const u8, lon: f64, lat: f64, rid: []const u8 };
pub const KEY_ISLANDS = [_]KeyIsland{
    .{ .name = "钓鱼岛", .lon = 123.476, .lat = 25.743, .rid = "TWN" },
    .{ .name = "黄尾屿", .lon = 123.683, .lat = 25.923, .rid = "TWN" },
    .{ .name = "赤尾屿", .lon = 124.557, .lat = 25.923, .rid = "TWN" },
    .{ .name = "彭佳屿", .lon = 122.078, .lat = 25.628, .rid = "TWN" },
    .{ .name = "兰屿", .lon = 121.548, .lat = 22.045, .rid = "TWN" },
    .{ .name = "绿岛", .lon = 121.490, .lat = 22.664, .rid = "TWN" },
    .{ .name = "澎湖列岛", .lon = 119.580, .lat = 23.570, .rid = "TWN" },
    .{ .name = "金门岛", .lon = 118.360, .lat = 24.440, .rid = "CHN" },
    .{ .name = "马祖列岛", .lon = 119.940, .lat = 26.160, .rid = "CHN" },
    .{ .name = "东沙岛", .lon = 116.720, .lat = 20.700, .rid = "CHN" },
    .{ .name = "永兴岛", .lon = 112.336, .lat = 16.834, .rid = "CHN" },
    .{ .name = "黄岩岛", .lon = 117.760, .lat = 15.150, .rid = "CHN" },
    .{ .name = "太平岛", .lon = 114.366, .lat = 10.377, .rid = "CHN" },
    .{ .name = "永暑礁", .lon = 112.890, .lat = 9.550, .rid = "CHN" },
    .{ .name = "美济礁", .lon = 115.530, .lat = 9.900, .rid = "CHN" },
    .{ .name = "渚碧礁", .lon = 114.070, .lat = 10.920, .rid = "CHN" },
};

/// Natural Earth 10m 国家数据里没有、需要补的小岛（并入几何）。位置取自公开地名资料的岛屿中心，半径按岛屿实际大小粗取。
pub const ExtraIsland = struct { name: []const u8, lon: f64, lat: f64, r: f64, rid: []const u8 };
pub const EXTRA_ISLANDS = [_]ExtraIsland{
    .{ .name = "赤尾屿", .lon = 124.557, .lat = 25.923, .r = 0.004, .rid = "TWN" },
    .{ .name = "彭佳屿", .lon = 122.078, .lat = 25.628, .r = 0.006, .rid = "TWN" },
    .{ .name = "南竿岛", .lon = 119.940, .lat = 26.155, .r = 0.025, .rid = "CHN" },
    .{ .name = "北竿岛", .lon = 120.000, .lat = 26.225, .r = 0.020, .rid = "CHN" },
    .{ .name = "东引岛", .lon = 120.490, .lat = 26.370, .r = 0.012, .rid = "CHN" },
    .{ .name = "莒光岛", .lon = 119.950, .lat = 25.970, .r = 0.012, .rid = "CHN" },
    .{ .name = "乌丘屿", .lon = 119.450, .lat = 24.990, .r = 0.004, .rid = "CHN" },
    .{ .name = "东沙岛", .lon = 116.720, .lat = 20.700, .r = 0.015, .rid = "CHN" },
};

/// 岛屿与南海诸岛的注记：文字、种类、经纬度、标注的视野（"inset" 是附图）、文字在点的哪一侧。
pub const IslandLabel = struct { text: []const u8, kind: []const u8, lon: f64, lat: f64, views: []const []const u8, side: []const u8 };
pub const ISLAND_LABELS = [_]IslandLabel{
    .{ .text = "钓鱼岛", .kind = "岛屿", .lon = 123.476, .lat = 25.743, .views = &.{ "riben", "dongya", "zhongguo", "dongnanya" }, .side = "下" },
    .{ .text = "赤尾屿", .kind = "岛屿", .lon = 124.557, .lat = 25.923, .views = &.{ "riben", "dongya", "zhongguo", "dongnanya" }, .side = "右" },
    .{ .text = "东沙群岛", .kind = "群岛", .lon = 116.72, .lat = 20.70, .views = &.{ "dongnanya", "inset" }, .side = "右" },
    .{ .text = "西沙群岛", .kind = "群岛", .lon = 112.0, .lat = 16.5, .views = &.{ "dongnanya", "inset" }, .side = "下" },
    .{ .text = "中沙群岛", .kind = "群岛", .lon = 114.6, .lat = 15.9, .views = &.{ "dongnanya", "inset" }, .side = "右" },
    .{ .text = "南沙群岛", .kind = "群岛", .lon = 114.3, .lat = 10.0, .views = &.{ "dongnanya", "inset" }, .side = "右" },
    .{ .text = "黄岩岛", .kind = "岛屿", .lon = 117.76, .lat = 15.15, .views = &.{ "dongnanya", "inset" }, .side = "右" },
    .{ .text = "曾母暗沙", .kind = "岛礁", .lon = 112.28, .lat = 3.97, .views = &.{ "dongnanya", "inset" }, .side = "上" },
};

/// 克什米尔注记（《公开地图内容表示规范》第十二条）；比例尺小于等于 1:2500万 的视野不注控制区与停火线。
pub const PlainLabel = struct { text: []const u8, kind: []const u8, lon: f64, lat: f64 };
pub const KASHMIR_LABELS = [_]PlainLabel{
    .{ .text = "克什米尔", .kind = "地区", .lon = 74.55, .lat = 33.65 },
    .{ .text = "印巴停火线", .kind = "界线注记", .lon = 75.9, .lat = 34.95 },
    .{ .text = "（巴基斯坦实际控制区）", .kind = "控制区", .lon = 74.2, .lat = 35.95 },
    .{ .text = "（印度实际控制区）", .kind = "控制区", .lon = 77.3, .lat = 33.75 },
};

/// 东海有关线段（台湾岛以东的一段断续线）：Natural Earth 没有，自行估绘，见说明。
pub const EAST_DASH = [_]LL{ .{ 122.15, 23.00 }, .{ 122.45, 24.05 } };

/// 区域标注点（Natural Earth 的 LABEL_X/Y 不合适时改）
pub const LabelPoint = struct { []const u8, LL };
pub const LABEL_POINT = [_]LabelPoint{
    .{ "CHN", .{ 104.0, 34.5 } },
    .{ "TWN", .{ 120.95, 23.75 } },
    .{ "HKG", .{ 114.15, 22.38 } },
    .{ "MAC", .{ 113.55, 22.17 } },
    .{ "KAS", .{ 75.6, 34.6 } },
};

pub fn labelPoint(a3: []const u8) ?LL {
    for (LABEL_POINT) |p| if (std.mem.eql(u8, p[0], a3)) return p[1];
    return null;
}

/// 核对点候选：名称、经度、纬度
pub const TestPoint = struct { []const u8, f64, f64 };
pub const TEST_CANDIDATES = [_]TestPoint{
    .{ "北京", 116.4074, 39.9042 },
    .{ "东京", 139.6917, 35.6895 },
    .{ "首尔", 126.9780, 37.5665 },
    .{ "清津", 129.7758, 41.7956 },
    .{ "济州", 126.5312, 33.4996 },
    .{ "新义州", 124.3981, 40.1006 },
    .{ "上海", 121.4737, 31.2304 },
    .{ "台北", 121.5654, 25.0330 },
    .{ "平壤", 125.7625, 39.0392 },
    .{ "釜山", 129.0756, 35.1796 },
    .{ "札幌", 141.3545, 43.0621 },
    .{ "那霸", 127.6809, 26.2124 },
    .{ "乌鲁木齐", 87.6168, 43.8256 },
    .{ "拉萨", 91.1409, 29.6456 },
    .{ "河内", 105.8342, 21.0278 },
    .{ "马尼拉", 120.9842, 14.5995 },
    .{ "新加坡", 103.8198, 1.3521 },
    .{ "雅加达", 106.8456, -6.2088 },
    .{ "曼谷", 100.5018, 13.7563 },
    .{ "悉尼", 151.2093, -33.8688 },
    .{ "新德里", 77.2090, 28.6139 },
    .{ "伦敦", -0.1276, 51.5072 },
    .{ "纽约", -74.0060, 40.7128 },
    .{ "开罗", 31.2357, 30.0444 },
    .{ "布宜诺斯艾利斯", -58.3816, -34.6037 },
    .{ "火奴鲁鲁", -157.8583, 21.3069 },
    .{ "永兴岛", 112.336, 16.834 },
    .{ "三亚", 109.5120, 18.2528 },
    .{ "香港", 114.1694, 22.3193 },
    .{ "黄岩岛", 117.76, 15.15 },
    .{ "太平岛", 114.366, 10.377 },
    .{ "斯里巴加湾市", 114.9398, 4.9031 },
    .{ "曾母暗沙", 112.28, 3.97 },
    // 中亚视野用（排在最后，不影响别的视野已选出的核对点）
    .{ "塔什干", 69.2401, 41.2995 },
    .{ "阿斯塔纳", 71.4704, 51.1605 },
    .{ "比什凯克", 74.5698, 42.8746 },
    .{ "杜尚别", 68.7870, 38.5598 },
    .{ "阿什哈巴德", 58.3261, 37.9601 },
    .{ "喀什", 75.9898, 39.4677 },
};

const std = @import("std");
