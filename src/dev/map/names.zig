//! 国家与地区的标准中文简称（Natural Earth 的 ADM0_A3 → 中文名）与中国的下级区域。
//! 默认取 Natural Earth 的 NAME_ZH，这里只列需要改的；依据外交部“国家和组织”栏目与新华社通行写法。

pub const Pair = struct { []const u8, []const u8 };

pub const name_override = [_]Pair{
    .{ "ALD", "奥兰群岛" },
    .{ "ARE", "阿联酋" },
    .{ "BIH", "波黑" },
    .{ "CAF", "中非" },
    .{ "CHN", "中国" },
    .{ "COD", "刚果（金）" },
    .{ "COG", "刚果（布）" },
    .{ "ESB", "英属泽凯利亚基地区" },
    .{ "FLK", "马尔维纳斯群岛（福克兰群岛）" },
    .{ "GBR", "英国" },
    .{ "HKG", "中国香港" },
    .{ "IOA", "澳大利亚印度洋领地" },
    .{ "KAS", "克什米尔" },
    .{ "KOR", "韩国" },
    .{ "MAC", "中国澳门" },
    .{ "MNG", "蒙古国" },
    .{ "PRK", "朝鲜" },
    .{ "RUS", "俄罗斯" },
    .{ "SAU", "沙特阿拉伯" },
    .{ "TWN", "中国台湾" },
    .{ "USA", "美国" },
    .{ "WSB", "英属阿克罗蒂里基地区" },
};

pub const parent = [_]Pair{
    .{ "HKG", "CHN" },
    .{ "MAC", "CHN" },
    .{ "TWN", "CHN" },
};
