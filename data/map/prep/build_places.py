"""生成地名库 data/places.json（locate 查的就是它）。

来源：Natural Earth 10m 居民点（坐标、英文名、当地文字）+ 本文件里人工核对过的中文名与补充条目。
中文名规则：标准中文名；外国地名用新华社译名；有争议的用中方名称；地区称谓与报纸相同
（台湾的城市写“中国台湾”，香港写“中国香港”，澳门写“中国澳门”）。

用法（在远端）：uv run --frozen python build_places.py [输出文件]
"""
from __future__ import annotations

import json
import re
import sys
import unicodedata
from pathlib import Path

from common import ROOT, features, zh_name

# ---------------------------------------------------------------------------
# 首都：取 Natural Earth 里标为 Admin-0 capital 的点，下面是例外。
# ---------------------------------------------------------------------------
CAPITAL_SKIP = {("KOS", "Pristina"), ("SOL", "Hargeisa"), ("SAH", "Bir Lehlou"), ("MAR", "Laayoune")}
# 在 Natural Earth 里标成首都、但这里只作一般城市（或政府所在地等）处理的
NOT_CAPITAL = {("TWN", "Taipei"), ("PHL", "Baguio"), ("JPN", "Kyoto"), ("ISR", "Tel Aviv"), ("ISR", "Jerusalem"),
               ("ZAF", "Johannesburg"), ("ZAF", "Cape Town"), ("ZAF", "Bloemfontein"), ("CIV", "Abidjan"),
               ("BEN", "Cotonou"), ("NLD", "The Hague"), ("TZA", "Dar es Salaam"), ("LKA", "Colombo"),
               ("BOL", "La Paz"), ("CHL", "Valparaíso"), ("SWZ", "Lobamba"), ("MYS", "Putrajaya")}
# 首都中文名（Natural Earth 的写法与新华社不同的）
CAPITAL_ZH = {
    ("BWA", "Gaborone"): "哈博罗内", ("BLZ", "Belmopan"): "贝尔莫潘", ("DJI", "Djibouti"): "吉布提",
    ("CPV", "Praia"): "普拉亚", ("CRI", "San José"): "圣何塞", ("GTM", "Guatemala City"): "危地马拉城",
    ("COM", "Moroni"): "莫罗尼", ("RWA", "Kigali"): "基加利", ("SAU", "Riyadh"): "利雅得",
    ("SOM", "Mogadishu"): "摩加迪沙", ("SWZ", "Mbabane"): "姆巴巴内", ("SYC", "Victoria"): "维多利亚",
    ("JAM", "Kingston"): "金斯敦", ("NIC", "Managua"): "马那瓜", ("LIE", "Vaduz"): "瓦杜兹",
    ("TZA", "Dar es Salaam"): "达累斯萨拉姆", ("KIR", "Tarawa"): "塔拉瓦", ("KAZ", "Nur-Sultan"): "阿斯塔纳",
    ("USA", "Washington,  D.C."): "华盛顿", ("BRB", "Bridgetown"): "布里奇敦", ("GMB", "Banjul"): "班珠尔",
    ("DOM", "Santo Domingo"): "圣多明各", ("MMR", "Naypyidaw"): "内比都", ("BRN", "Bandar Seri Begawan"): "斯里巴加湾市",
    ("LKA", "Sri Jayawardenepura Kotte"): "科特", ("ATG", "Saint John's"): "圣约翰", ("NZL", "Auckland"): "奥克兰",
}

# ---------------------------------------------------------------------------
# 城市：按国家列 Natural Earth 的英文名 NAME；只写英文名表示 Natural Earth 的中文名已核对无误，
# 写 (英文名, 中文名) 表示改用这里的中文名；同名的加经度提示 (英文名, 中文名, 经度)。
# ---------------------------------------------------------------------------
CITIES = {
    "CHN": ["Shanghai", "Beijing", "Guangzhou", "Shenzhen", "Wuhan", "Tianjin", "Chongqing", ("Shenyeng", "沈阳"),
            "Dongguan", "Chengdu", ("Xian", "西安"), "Nanjing", "Guiyang", "Harbin", "Ürümqi", "Changchun", "Dalian",
            "Hangzhou", "Kunming", "Taiyuan", "Qingdao", "Jinan", "Zhengzhou", "Fuzhou", "Changsha", "Lanzhou",
            "Xiamen", "Shijiazhuang", "Wenzhou", "Nanchang", "Nanning", "Yantai", "Xuzhou", "Haikou", "Baotou",
            "Hefei", ("Suzhou", "宿州", 116.977), "Ningbo", "Tangshan", "Datong", "Wuxi", "Hohhot", "Luoyang",
            "Daqing", ("Suzhou", "苏州", 120.618), "Qiqihar", "Anshan", "Handan", "Shantou", "Zhanjiang", "Weifang",
            "Ganzhou", "Liuzhou", "Quanzhou", "Mianyang", "Changzhou", "Chifeng", ("Mudangiang", "牡丹江"),
            "Xining", "Zhangjiakou", "Zhuhai", "Jiamusi", "Hengyang", "Qinhuangdao", "Yinchuan", "Guilin",
            "Jinzhou", "Nantong", "Foshan", "Yichang", "Dandong", "Rizhao", "Zhenjiang", "Zunyi", "Yancheng",
            "Yueyang", "Wuhu", "Shaoxing", "Beihai", "Lianyungang", "Turpan", "Shihezi", "Korla", "Weihai",
            "Jiujiang", "Yining", "Yangzhou", "Jiangmen", "Kashgar", "Yanji", "Panzhihua", "Jingdezhen",
            "Chengde", "Chaozhou", "Hotan", "Sanya", "Karamay", "Huizhou", "Jiayuguan", "Dunhuang", "Golmud",
            ("Xigaze", "日喀则"), "Lhasa", "Altay", "Aksu", "Baoji", "Xiangyang", "Zhangzhou", "Putian",
            "Jinhua", "Jiaxing", "Huzhou", ("Jiaojing", "台州"), "Xichang", ("Hailar", "海拉尔"), ("Hami", "哈密"),
            ("Kuqa", "库车"), ("Shache", "莎车"), ("Bose", "百色"), ("Yulin", "榆林", 109.733), ("Yulin", "玉林", 110.148),
            "Zhaoqing", "Meizhou", "Shaoguan", "Maoming", "Zigong", "Leshan", "Yibin", "Luzhou", "Nanchong",
            "Xianyang", "Kaifeng", "Anyang", "Xinxiang", "Baoding", "Langfang", "Cangzhou", "Hengshui",
            "Jining", "Linyi", "Heze", "Dezhou", "Zibo", "Tai'an" if False else "Taian", "Bengbu", "Anqing",
            "Huangshi", "Jingzhou", "Shiyan", "Changde", "Zhuzhou", "Chenzhou", "Ulan Hot", "Tongliao",
            "Siping", "Songyuan", "Liaoyang", "Fushun", "Benxi", "Tieling", "Yingkow" if False else ("Yingkow", "营口"),
            "Jilin", "Zhangye", "Wuwei", "Tianshui", "Yuxi", "Mengzi", "Baoshan", "Chuxiong", "Wuzhou",
            ("Tacheng", "塔城")],
    "TWN": ["Taipei", "New Taipei", "Kaohsiung", "Taichung", "Tainan", ("Taoyuan", "桃园"), "Changhua", "Hsinchu",
            "Pingtung", "Keelung", "Chiayi", "Hualien", "Taitung", "Nantou", "Yilan", "Miaoli", "Magong",
            ("Douliou", "斗六")],
    "HKG": ["Hong Kong"],
    "MAC": ["Macau"],
    "JPN": ["Tokyo", ("Ōsaka", "大阪"), "Yokohama", "Nagoya", "Fukuoka", "Sapporo", "Sendai", "Hiroshima", "Kyoto",
            ("Kōbe", "神户"), "Kawasaki", ("Kitakyūshū", "北九州"), "Hamamatsu", "Naha", "Okayama", "Kumamoto",
            "Shizuoka", "Utsunomiya", "Nagano", "Niigata", ("Kagoshima", "鹿儿岛"), "Kanazawa", "Matsuyama",
            ("Ōita", "大分"), "Tokushima", "Wakayama", "Nagasaki", "Gifu", "Asahikawa", "Mito", "Maebashi",
            ("Kōchi", "高知"), "Takamatsu", "Toyama", "Miyazaki", "Akita", "Hakodate", "Aomori", "Morioka",
            "Fukushima", "Yamagata", "Fukui", "Shimonoseki", "Sasebo", "Kushiro", ("Kōfu", "甲府"), "Matsue",
            "Tottori", "Tsu", ("Ōtsu", "大津"), ("Kōriyama", "郡山"), "Obihiro", "Hachinohe", "Iwaki", "Matsumoto"],
    "KOR": ["Seoul", "Busan", ("Incheon", "仁川"), "Daegu", ("Daejeon", "大田"), ("Gwangju", "光州"), "Changwon",
            "Suwon", ("Ulsan", "蔚山"), ("Songnam", "城南"), "Goyang", "Bucheon", "Cheongju", "Ansan", "Jeonju",
            "Pohang", "Jeju", ("Yeosu", "丽水"), "Mokpo", "Gunsan", "Wonju", "Chuncheon", "Gangneung", "Gyeongju"],
    "PRK": ["Pyongyang", ("Nampo", "南浦"), "Hamhung", "Chongjin", "Sunchon", ("Kaesong", "开城"), "Wonsan", "Kanggye",
            "Sinuiju", "Hyeson", "Haeju", "Kimchaek", "Manpo", "Sariwon", "Rason"],
    "MNG": ["Ulaanbaatar", "Erdenet", "Darkhan", "Choibalsan", ("Dund-Us", "科布多"), "Dalandzadgad"],
    "RUS": ["Moscow", ("Vladivostok", "符拉迪沃斯托克（海参崴）"), "Irkutsk", ("Khabarovsk", "哈巴罗夫斯克（伯力）"),
            "Ulan-Ude", "Chita", ("Komsomolsk na Amure", "共青城"), "Bratsk", "Yakutsk",
            ("Blagoveshchensk", "布拉戈维申斯克（海兰泡）"), ("Petropavlovsk-Kamchatsky", "堪察加彼得罗巴甫洛夫斯克"),
            ("Yuzhno Sakhalinsk", "南萨哈林斯克"), "Nakhodka", ("Ussuriysk", "乌苏里斯克（双城子）")],
    "VNM": [("Ho Chi Minh City", "胡志明市"), "Hanoi", "Haiphong", "Can Tho", "Da Nang", ("Hue", "顺化"), "Qui Nhon",
            "Biên Hòa", ("Vinh", "荣市"), "Thái Nguyên", "Nha Trang"],
    "LAO": ["Vientiane"],
    "KHM": ["Phnom Penh"],
    "THA": ["Bangkok"],
    "MMR": ["Yangon", "Mandalay", "Naypyidaw", "Mawlamyine"],
    "MYS": ["Kuala Lumpur", "Putrajaya", ("George Town", "乔治市"), "Kelang", "Johor Bahru", "Malacca", "Ipoh",
            "Kuching", "Kota Kinabalu", "Kota Baharu", "Shah Alam"],
    "SGP": ["Singapore"],
    "IDN": ["Jakarta", "Surabaya", "Bandung", "Bekasi", "Medan", "Palembang", "Semarang", "Makassar", "Bogor",
            ("Bandar Lampung", "班达楠榜", 105.3), "Padang", "Malang", "Pekanbaru", "Denpasar", "Yogyakarta",
            ("Palu", "帕卢"), "Pontianak", "Bandjarmasin", ("Samarinda", "三马林达"), ("Surakarta", "梭罗"),
            ("Banda Aceh", "班达亚齐"), ("Mataram", "马塔兰"), "Jambi", "Manado", "Balikpapan", ("Bengkulu", "明古鲁")],
    "PHL": ["Manila", ("Quezon City", "奎松城"), "Davao", "Cagayan de Oro", ("General Santos", "桑托斯将军城"),
            ("Bacolod", "巴科洛德"), ("Cebu", "宿务"), "Zamboanga", "Iligan", "Baguio", "Batangas"],
    "IND": ["Mumbai", "Delhi", "Kolkata", "Chennai", "Bengaluru", ("Hyderabad", "海得拉巴"), ("Ahmedabad", "艾哈迈达巴德"),
            "Pune"],
    "PAK": ["Karachi", "Lahore"],
    "BGD": ["Chattogram"],
    "USA": ["New York", "Los Angeles", "Chicago", "Miami", "Philadelphia", "Dallas", "Atlanta", "Boston", "Houston",
            "Detroit", "San Francisco", "Denver"],
    "AUS": ["Sydney", "Melbourne"],
    "CAN": ["Toronto", "Vancouver"],
    "BRA": ["São Paulo", "Rio de Janeiro"],
    "TUR": ["Istanbul"],
    "ARE": ["Dubai"],
    "ESP": ["Barcelona"],
    "EGY": [("Alexandria", "亚历山大")],
    "NZL": [("Auckland", "奥克兰")],
    # 中亚五国（首都已按 Admin-0 capital 收录）。中文名一律写明；拿不准的列在 data/map/说明.md 第 6 节待人核对。
    "KAZ": [("Almaty", "阿拉木图"), ("Shymkent", "奇姆肯特"), ("Qaraghandy", "卡拉干达"), ("Taraz", "塔拉兹"),
            ("Pavlodar", "巴甫洛达尔"), ("Oskemen", "厄斯克门"), ("Semey", "塞米伊"), ("Qyzylorda", "克孜勒奥尔达"),
            ("Aqtobe", "阿克托别"), ("Oostanay", "科斯塔奈"), ("Petropavlovsk", "彼得罗巴甫尔"), ("Oral", "乌拉尔斯克"),
            ("Atyrau", "阿特劳"), ("Aqtau", "阿克套"), ("Turkistan", "突厥斯坦"), ("Taldyqorghan", "塔尔迪库尔干"),
            ("Balqash", "巴尔喀什"), ("Baykonur", "拜科努尔"), ("Ekibastuz", "埃基巴斯图兹"), ("Zhangaozen", "扎瑙津"),
            ("Beyneu", "别伊涅乌")],
    "UZB": [("Samarkand", "撒马尔罕"), ("Bukhara", "布哈拉"), ("Fargona", "费尔干纳"), ("Namangan", "纳曼干"),
            ("Andijan", "安集延"), ("Nukus", "努库斯"), ("Urgentch", "乌尔根奇"), ("Khiwa", "希瓦"), ("Qarshi", "卡尔希"),
            ("Navoi", "纳沃伊"), ("Termiz", "铁尔梅兹"), ("Jizzax", "吉扎克"), ("Qoqon", "浩罕"), ("Angren", "安格连")],
    "KGZ": [("Osh", "奥什"), ("Jalal Abad", "贾拉拉巴德"), ("Karakol", "卡拉科尔"), ("Naryn", "纳伦"), ("Talas", "塔拉斯"),
            ("Toktogul", "托克托古尔"), ("Tokmak", "托克马克"), ("Cholpon Ata", "乔尔蓬阿塔")],
    "TJK": [("Khujand", "苦盏"), ("Qurghonteppa", "博赫塔尔"), ("Kulob", "库洛布"), ("Khorugh", "霍罗格"),
            ("Uroteppa", "伊斯塔拉夫尚")],
    "TKM": [("Türkmenabat", "土库曼纳巴德"), ("Daşoguz", "达绍古兹"), ("Mary", "马雷"), ("Balkanabat", "巴尔坎纳巴德"),
            ("Türkmenbaşy", "土库曼巴希")],
}

# 另加的别名：(国家, Natural Earth 英文名) → 别名。中文异译与旧名放这里，locate 也能查到。
EXTRA_ALIASES = {
    ("KAZ", "Shymkent"): ["希姆肯特"],
    ("KAZ", "Oskemen"): ["乌斯季卡缅诺戈尔斯克", "Ust-Kamenogorsk"],
    ("KAZ", "Semey"): ["塞米巴拉金斯克", "Semipalatinsk"],
    ("KAZ", "Aqtobe"): ["阿克托比", "阿克纠宾斯克"],
    ("KAZ", "Oostanay"): ["库斯塔奈", "Kostanay"],
    ("KAZ", "Oral"): ["Uralsk"],
    ("KAZ", "Zhangaozen"): ["Zhanaozen"],
    ("UZB", "Termiz"): ["铁尔米兹"],
    ("UZB", "Qoqon"): ["科坎德", "Kokand"],
    ("TJK", "Khujand"): ["忽毡", "列宁纳巴德"],
    ("TJK", "Qurghonteppa"): ["库尔干秋别", "Kurgan-Tyube", "Bokhtar"],
    ("TKM", "Daşoguz"): ["达沙古兹", "Dashoguz"],
    ("TKM", "Türkmenbaşy"): ["Turkmenbashi", "克拉斯诺沃茨克"],
    ("TKM", "Türkmenabat"): ["Turkmenabat", "查尔朱"],
}
# Natural Earth 给的别名里会误导 locate 的（例如“馬利”是马里的台湾译名），去掉。
ALIAS_DROP = {("TKM", "Mary"): ["馬利"], ("KAZ", "Oral"): ["烏拉爾"]}

# ---------------------------------------------------------------------------
# 人工补充：(编号, 中文名, 所属国家或地区, 经度, 纬度, 种类, 别名)
# 坐标取自公开地名资料（城市取市中心，岛屿取岛的中心），保留 3 位小数。
# ---------------------------------------------------------------------------
CN, TW = "中国", "中国台湾"
MANUAL = [
    # 中国城市（Natural Earth 里没有或位置不准的）
    ("cn-zhongshan", "中山", CN, 113.393, 22.517, "城市", ["Zhongshan"]),
    ("cn-zhoushan", "舟山", CN, 122.207, 29.985, "城市", ["Zhoushan"]),
    ("cn-sansha", "三沙", CN, 112.336, 16.834, "城市", ["Sansha", "三沙市"]),
    ("cn-manzhouli", "满洲里", CN, 117.433, 49.598, "城市", ["Manzhouli"]),
    ("cn-heihe", "黑河", CN, 127.499, 50.245, "城市", ["Heihe"]),
    ("cn-suifenhe", "绥芬河", CN, 131.151, 44.413, "城市", ["Suifenhe"]),
    ("cn-hunchun", "珲春", CN, 130.366, 42.862, "城市", ["Hunchun"]),
    ("cn-erenhot", "二连浩特", CN, 111.977, 43.653, "城市", ["Erenhot", "Erlian"]),
    ("cn-khorgas", "霍尔果斯", CN, 80.420, 44.214, "城市", ["Khorgas", "Horgos"]),
    ("cn-alashankou", "阿拉山口", CN, 82.567, 45.167, "城市", ["Alashankou", "Alataw Pass"]),
    ("cn-ruili", "瑞丽", CN, 97.851, 24.013, "城市", ["Ruili"]),
    ("cn-dongxing", "东兴", CN, 107.972, 21.548, "城市", ["Dongxing"]),
    ("cn-pingxiang-gx", "凭祥", CN, 106.757, 22.094, "城市", ["Pingxiang"]),
    ("cn-nyingchi", "林芝", CN, 94.362, 29.649, "城市", ["Nyingchi"]),
    ("cn-shangri-la", "香格里拉", CN, 99.706, 27.826, "城市", ["Shangri-La"]),
    ("cn-jiuquan", "酒泉", CN, 98.494, 39.733, "城市", ["Jiuquan"]),
    ("cn-mohe", "漠河", CN, 122.538, 52.972, "城市", ["Mohe"]),
    ("cn-yanan", "延安", CN, 109.490, 36.585, "城市", ["Yan'an"]),
    ("cn-zhangjiajie", "张家界", CN, 110.479, 29.117, "城市", ["Zhangjiajie"]),
    ("cn-dali", "大理", CN, 100.226, 25.592, "城市", ["Dali"]),
    ("cn-lijiang", "丽江", CN, 100.227, 26.856, "城市", ["Lijiang"]),
    ("cn-jinghong", "景洪", CN, 100.797, 22.007, "城市", ["Jinghong", "西双版纳"]),
    ("cn-ordos", "鄂尔多斯", CN, 109.781, 39.608, "城市", ["Ordos"]),
    ("cn-wenchang", "文昌", CN, 110.798, 19.543, "城市", ["Wenchang"]),
    ("cn-jiuzhaigou", "九寨沟", CN, 103.918, 33.260, "地点", ["Jiuzhaigou"]),
    # 台湾、福建沿海岛屿与台湾的城市补充
    ("cn-kinmen", "金门", CN, 118.318, 24.436, "岛屿", ["Kinmen", "金門", "金门县", "金门岛"]),
    ("cn-matsu", "马祖列岛", CN, 119.940, 26.160, "岛屿", ["Matsu", "馬祖", "马祖"]),
    ("tw-taiwan-island", "台湾岛", TW, 120.960, 23.700, "岛屿", ["Taiwan", "臺灣", "台湾", "台灣"]),
    ("tw-penghu", "澎湖列岛", TW, 119.580, 23.570, "群岛", ["Penghu", "Pescadores", "澎湖"]),
    ("tw-lanyu", "兰屿", TW, 121.548, 22.045, "岛屿", ["Lanyu", "Orchid Island", "蘭嶼"]),
    ("tw-ludao", "绿岛", TW, 121.490, 22.664, "岛屿", ["Green Island", "綠島"]),
    ("tw-pengjia", "彭佳屿", TW, 122.078, 25.628, "岛屿", ["Pengjia Islet", "彭佳嶼"]),
    # 钓鱼岛及其附属岛屿
    ("cn-diaoyudao", "钓鱼岛", CN, 123.476, 25.743, "岛屿", ["Diaoyu Dao", "Diaoyu Island", "釣魚臺", "钓鱼岛及其附属岛屿", "尖閣諸島", "魚釣島"]),
    ("cn-huangweiyu", "黄尾屿", CN, 123.683, 25.923, "岛屿", ["Huangwei Yu", "黃尾嶼", "久場島"]),
    ("cn-chiweiyu", "赤尾屿", CN, 124.557, 25.923, "岛屿", ["Chiwei Yu", "赤尾嶼", "大正島"]),
    # 南海诸岛
    ("cn-nanhai-zhudao", "南海诸岛", CN, 114.000, 12.000, "群岛", ["South China Sea Islands"]),
    ("cn-dongsha-qundao", "东沙群岛", CN, 116.720, 20.700, "群岛", ["Dongsha Qundao", "Pratas Islands", "東沙群島"]),
    ("cn-dongsha-dao", "东沙岛", CN, 116.720, 20.700, "岛屿", ["Dongsha Dao", "Pratas Island", "東沙島"]),
    ("cn-xisha-qundao", "西沙群岛", CN, 112.000, 16.500, "群岛", ["Xisha Qundao", "Paracel Islands", "西沙群島"]),
    ("cn-yongxingdao", "永兴岛", CN, 112.336, 16.834, "岛屿", ["Yongxing Dao", "Woody Island", "永興島"]),
    ("cn-chenhangdao", "琛航岛", CN, 111.710, 16.450, "岛屿", ["Chenhang Dao", "Duncan Island"]),
    ("cn-zhongjiandao", "中建岛", CN, 111.200, 15.780, "岛屿", ["Zhongjian Dao", "Triton Island"]),
    ("cn-ganquandao", "甘泉岛", CN, 111.590, 16.510, "岛屿", ["Ganquan Dao", "Robert Island"]),
    ("cn-zhongsha-qundao", "中沙群岛", CN, 114.500, 15.900, "群岛", ["Zhongsha Qundao", "Macclesfield Bank", "中沙群島"]),
    ("cn-huangyandao", "黄岩岛", CN, 117.760, 15.150, "岛屿", ["Huangyan Dao", "民主礁", "Scarborough Shoal", "黃岩島"]),
    ("cn-nansha-qundao", "南沙群岛", CN, 114.300, 10.000, "群岛", ["Nansha Qundao", "Spratly Islands", "南沙群島"]),
    ("cn-taipingdao", "太平岛", CN, 114.366, 10.377, "岛屿", ["Taiping Dao", "Itu Aba", "太平島"]),
    ("cn-zhongyedao", "中业岛", CN, 114.284, 11.054, "岛屿", ["Zhongye Dao", "Thitu Island", "中業島"]),
    ("cn-yongshujiao", "永暑礁", CN, 112.890, 9.550, "岛礁", ["Yongshu Jiao", "Fiery Cross Reef"]),
    ("cn-meijijiao", "美济礁", CN, 115.530, 9.900, "岛礁", ["Meiji Jiao", "Mischief Reef", "美濟礁"]),
    ("cn-zhubijiao", "渚碧礁", CN, 114.070, 10.920, "岛礁", ["Zhubi Jiao", "Subi Reef"]),
    ("cn-renaijiao", "仁爱礁", CN, 115.870, 9.730, "岛礁", ["Ren'ai Jiao", "Second Thomas Shoal", "仁愛礁"]),
    ("cn-xianbinjiao", "仙宾礁", CN, 116.470, 9.750, "岛礁", ["Xianbin Jiao", "Sabina Shoal", "仙賓礁"]),
    ("cn-huayangjiao", "华阳礁", CN, 112.860, 8.860, "岛礁", ["Huayang Jiao", "Cuarteron Reef"]),
    ("cn-chiguajiao", "赤瓜礁", CN, 114.280, 9.710, "岛礁", ["Chigua Jiao", "Johnson South Reef"]),
    ("cn-nanxunjiao", "南薰礁", CN, 114.330, 10.200, "岛礁", ["Nanxun Jiao", "Gaven Reefs"]),
    ("cn-dongmenjiao", "东门礁", CN, 114.497, 9.914, "岛礁", ["Dongmen Jiao", "Hughes Reef"]),
    ("cn-zengmu-ansha", "曾母暗沙", CN, 112.280, 3.970, "岛礁", ["Zengmu Ansha", "James Shoal"]),
    ("cn-hainan-dao", "海南岛", CN, 109.800, 19.200, "岛屿", ["Hainan Island"]),
    ("cn-tianchi", "长白山天池（白头山天池）", "中国、朝鲜", 128.060, 42.005, "湖泊", ["长白山天池", "白头山天池", "Tianchi", "Heaven Lake", "백두산 천지"]),
    # 日本、朝鲜半岛
    ("jp-chiba", "千叶", "JPN", 140.123, 35.605, "城市", ["Chiba", "千葉"]),
    ("jp-saitama", "埼玉", "JPN", 139.646, 35.861, "城市", ["Saitama", "さいたま"]),
    ("jp-nara", "奈良", "JPN", 135.805, 34.685, "城市", ["Nara"]),
    ("jp-yokosuka", "横须贺", "JPN", 139.672, 35.281, "城市", ["Yokosuka", "横須賀"]),
    ("jp-okinawa-island", "冲绳岛", "JPN", 127.900, 26.500, "岛屿", ["Okinawa", "沖縄本島"]),
    ("jp-ishigaki", "石垣岛", "JPN", 124.180, 24.400, "岛屿", ["Ishigaki", "石垣島"]),
    ("jp-miyako", "宫古岛", "JPN", 125.300, 24.760, "岛屿", ["Miyako", "宮古島"]),
    ("jp-yonaguni", "与那国岛", "JPN", 122.990, 24.460, "岛屿", ["Yonaguni", "与那国島"]),
    ("jp-tsushima", "对马岛", "JPN", 129.320, 34.420, "岛屿", ["Tsushima", "対馬"]),
    ("jp-hokkaido", "北海道", "JPN", 142.800, 43.400, "岛屿", ["Hokkaido"]),
    ("jp-okinotori", "冲之鸟礁", "JPN", 136.080, 20.420, "岛礁", ["Okinotorishima", "沖ノ鳥島"]),
    ("jp-fukushima-daiichi", "福岛第一核电站", "JPN", 141.033, 37.421, "地点", ["Fukushima Daiichi", "福島第一原子力発電所"]),
    ("kr-sejong", "世宗", "KOR", 127.289, 36.480, "城市", ["Sejong", "세종"]),
    ("kr-jeju-island", "济州岛", "KOR", 126.550, 33.380, "岛屿", ["Jeju Island", "제주도"]),
    ("kr-panmunjom", "板门店", "朝鲜、韩国", 126.677, 37.956, "地点", ["Panmunjom", "판문점"]),
    ("kp-yongbyon", "宁边", "PRK", 125.920, 39.800, "地点", ["Yongbyon", "영변"]),
    ("kp-punggye-ri", "丰溪里", "PRK", 129.080, 41.280, "地点", ["Punggye-ri", "풍계리"]),
    ("kp-sohae", "东仓里", "PRK", 124.705, 39.660, "地点", ["Sohae", "Tongchang-ri", "동창리"]),
    ("ru-sakhalin", "萨哈林岛（库页岛）", "RUS", 142.800, 50.000, "岛屿", ["Sakhalin", "库页岛", "Сахалин"]),
    ("ru-south-kurils", "南千岛群岛", "RUS", 146.700, 44.300, "群岛", ["北方四岛", "South Kuril Islands", "Northern Territories", "北方領土"]),
    ("ru-novosibirsk", "新西伯利亚", "RUS", 82.921, 55.030, "城市", ["Novosibirsk", "Новосибирск"]),
    ("ru-saint-petersburg", "圣彼得堡", "RUS", 30.316, 59.939, "城市", ["Saint Petersburg", "Санкт-Петербург"]),
    ("ru-magadan", "马加丹", "RUS", 150.800, 59.561, "城市", ["Magadan", "Магадан"]),
    # 东南亚
    ("vn-ha-long", "下龙", "VNM", 107.084, 20.951, "城市", ["Ha Long", "Hạ Long"]),
    ("vn-cam-ranh", "金兰湾", "VNM", 109.200, 11.900, "地点", ["Cam Ranh Bay", "Vịnh Cam Ranh"]),
    ("la-luang-prabang", "琅勃拉邦", "LAO", 102.135, 19.886, "城市", ["Luang Prabang"]),
    ("kh-siem-reap", "暹粒", "KHM", 103.860, 13.362, "城市", ["Siem Reap"]),
    ("kh-sihanoukville", "西哈努克市", "KHM", 103.529, 10.627, "城市", ["Sihanoukville"]),
    ("kh-ream", "云壤", "KHM", 103.640, 10.510, "地点", ["Ream"]),
    ("th-chiang-mai", "清迈", "THA", 98.993, 18.788, "城市", ["Chiang Mai", "เชียงใหม่"]),
    ("th-phuket", "普吉", "THA", 98.392, 7.880, "城市", ["Phuket", "ภูเก็ต"]),
    ("th-pattaya", "芭堤雅", "THA", 100.877, 12.927, "城市", ["Pattaya", "พัทยา"]),
    ("th-hat-yai", "合艾", "THA", 100.474, 7.009, "城市", ["Hat Yai", "หาดใหญ่"]),
    ("mm-lashio", "腊戍", "MMR", 97.750, 22.933, "城市", ["Lashio"]),
    ("mm-myitkyina", "密支那", "MMR", 97.396, 25.383, "城市", ["Myitkyina"]),
    ("mm-kyaukphyu", "皎漂", "MMR", 93.552, 19.429, "城市", ["Kyaukphyu"]),
    ("mm-laukkai", "老街", "MMR", 98.900, 23.680, "城市", ["Laukkai", "果敢老街"]),
    ("id-jayapura", "查亚普拉", "IDN", 140.718, -2.533, "城市", ["Jayapura"]),
    ("id-ambon", "安汶", "IDN", 128.181, -3.695, "城市", ["Ambon"]),
    ("id-kupang", "古邦", "IDN", 123.607, -10.178, "城市", ["Kupang"]),
    ("id-batam", "巴淡", "IDN", 104.030, 1.130, "城市", ["Batam"]),
    ("id-nusantara", "努山塔拉", "IDN", 116.700, -0.970, "城市", ["Nusantara", "印尼新首都"]),
    ("ph-subic", "苏比克湾", "PHL", 120.280, 14.800, "地点", ["Subic Bay"]),
    ("ph-puerto-princesa", "公主港", "PHL", 118.735, 9.740, "城市", ["Puerto Princesa"]),
    ("ph-luzon", "吕宋岛", "PHL", 121.000, 16.000, "岛屿", ["Luzon"]),
    ("ph-palawan", "巴拉望岛", "PHL", 118.700, 9.800, "岛屿", ["Palawan"]),
    ("ph-mindanao", "棉兰老岛", "PHL", 125.000, 7.500, "岛屿", ["Mindanao"]),
    ("xx-kalimantan", "加里曼丹岛", "印度尼西亚、马来西亚、文莱", 114.000, 0.500, "岛屿", ["Borneo", "婆罗洲"]),
    ("id-sumatra", "苏门答腊岛", "IDN", 101.500, -0.500, "岛屿", ["Sumatra"]),
    ("id-java", "爪哇岛", "IDN", 110.000, -7.300, "岛屿", ["Java"]),
    # 南亚、克什米尔
    ("kashmir-srinagar", "斯利那加", "克什米尔", 74.797, 34.084, "城市", ["Srinagar"]),
    ("pk-gwadar", "瓜达尔", "PAK", 62.325, 25.126, "城市", ["Gwadar"]),
    ("pk-peshawar", "白沙瓦", "PAK", 71.578, 34.008, "城市", ["Peshawar"]),
    ("pk-rawalpindi", "拉瓦尔品第", "PAK", 73.047, 33.598, "城市", ["Rawalpindi"]),
    # 美洲、大洋洲
    ("us-seattle", "西雅图", "USA", -122.332, 47.606, "城市", ["Seattle"]),
    ("us-honolulu", "火奴鲁鲁", "USA", -157.858, 21.307, "城市", ["Honolulu", "檀香山"]),
    ("us-anchorage", "安克雷奇", "USA", -149.900, 61.218, "城市", ["Anchorage"]),
    ("us-guam", "关岛", "USA", 144.794, 13.444, "岛屿", ["Guam"]),
    ("us-saipan", "塞班岛", "USA", 145.750, 15.190, "岛屿", ["Saipan"]),
    ("us-hawaii", "夏威夷", "USA", -155.500, 19.600, "岛屿", ["Hawaii"]),
    ("au-perth", "珀斯", "AUS", 115.861, -31.952, "城市", ["Perth"]),
    ("au-brisbane", "布里斯班", "AUS", 153.026, -27.470, "城市", ["Brisbane"]),
    ("au-darwin", "达尔文", "AUS", 130.842, -12.463, "城市", ["Darwin"]),
    # 海域、海峡、运河
    ("sea-donghai", "东海", "", 125.0, 29.0, "海域", ["East China Sea"]),
    ("sea-nanhai", "南海", "", 115.0, 13.0, "海域", ["South China Sea"]),
    ("sea-huanghai", "黄海", "", 123.6, 35.6, "海域", ["Yellow Sea"]),
    ("sea-bohai", "渤海", "", 120.2, 38.8, "海域", ["Bohai Sea"]),
    ("sea-japan", "日本海", "", 134.5, 40.5, "海域", ["Sea of Japan"]),
    ("sea-okhotsk", "鄂霍次克海", "", 149.0, 53.0, "海域", ["Sea of Okhotsk"]),
    ("sea-philippine", "菲律宾海", "", 132.0, 20.0, "海域", ["Philippine Sea"]),
    ("sea-bengal", "孟加拉湾", "", 88.5, 15.0, "海域", ["Bay of Bengal"]),
    ("sea-arabian", "阿拉伯海", "", 64.0, 15.0, "海域", ["Arabian Sea"]),
    ("sea-andaman", "安达曼海", "", 96.5, 11.5, "海域", ["Andaman Sea"]),
    ("sea-thailand", "泰国湾", "", 101.6, 10.3, "海域", ["Gulf of Thailand"]),
    ("sea-beibu", "北部湾", "", 107.9, 20.2, "海域", ["Beibu Gulf", "Gulf of Tonkin"]),
    ("sea-java", "爪哇海", "", 111.5, -5.0, "海域", ["Java Sea"]),
    ("sea-sulu", "苏禄海", "", 120.3, 8.6, "海域", ["Sulu Sea"]),
    ("sea-celebes", "苏拉威西海", "", 122.5, 3.6, "海域", ["Celebes Sea"]),
    ("sea-banda", "班达海", "", 127.5, -5.6, "海域", ["Banda Sea"]),
    ("sea-arafura", "阿拉弗拉海", "", 135.5, -9.6, "海域", ["Arafura Sea"]),
    ("sea-coral", "珊瑚海", "", 155.0, -16.0, "海域", ["Coral Sea"]),
    ("sea-tasman", "塔斯曼海", "", 160.0, -38.0, "海域", ["Tasman Sea"]),
    ("sea-bering", "白令海", "", -178.0, 58.0, "海域", ["Bering Sea"]),
    ("sea-mediterranean", "地中海", "", 18.0, 34.3, "海域", ["Mediterranean Sea"]),
    ("sea-red", "红海", "", 38.5, 20.5, "海域", ["Red Sea"]),
    ("sea-persian-gulf", "波斯湾", "", 51.5, 27.0, "海域", ["Persian Gulf"]),
    ("sea-black", "黑海", "", 34.0, 43.2, "海域", ["Black Sea"]),
    ("sea-baltic", "波罗的海", "", 19.0, 57.0, "海域", ["Baltic Sea"]),
    ("sea-caspian", "里海", "", 51.0, 41.5, "海域", ["Caspian Sea"]),
    ("sea-caribbean", "加勒比海", "", -75.0, 15.0, "海域", ["Caribbean Sea"]),
    ("sea-mexico", "墨西哥湾", "", -90.0, 25.0, "海域", ["Gulf of Mexico"]),
    ("ocean-pacific", "太平洋", "", 170.0, 15.0, "海域", ["Pacific Ocean"]),
    ("ocean-indian", "印度洋", "", 80.0, -18.0, "海域", ["Indian Ocean"]),
    ("ocean-atlantic", "大西洋", "", -40.0, 25.0, "海域", ["Atlantic Ocean"]),
    ("ocean-arctic", "北冰洋", "", 160.0, 82.0, "海域", ["Arctic Ocean"]),
    ("strait-taiwan", "台湾海峡", "", 119.6, 24.0, "海峡", ["Taiwan Strait", "臺灣海峽"]),
    ("strait-korea", "朝鲜海峡", "", 129.0, 34.5, "海峡", ["Korea Strait", "对马海峡"]),
    ("strait-malacca", "马六甲海峡", "", 99.6, 4.2, "海峡", ["Strait of Malacca"]),
    ("strait-bashi", "巴士海峡", "", 121.0, 21.0, "海峡", ["Bashi Channel"]),
    ("strait-qiongzhou", "琼州海峡", "", 110.2, 20.2, "海峡", ["Qiongzhou Strait"]),
    ("strait-miyako", "宫古海峡", "", 125.7, 25.2, "海峡", ["Miyako Strait"]),
    ("strait-tsugaru", "津轻海峡", "", 140.5, 41.45, "海峡", ["Tsugaru Strait"]),
    ("strait-hormuz", "霍尔木兹海峡", "", 56.4, 26.6, "海峡", ["Strait of Hormuz"]),
    ("strait-bab-el-mandeb", "曼德海峡", "", 43.4, 12.6, "海峡", ["Bab-el-Mandeb"]),
    ("canal-suez", "苏伊士运河", "EGY", 32.35, 30.5, "运河", ["Suez Canal"]),
    ("canal-panama", "巴拿马运河", "PAN", -79.7, 9.1, "运河", ["Panama Canal"]),
]


def slug(s: str) -> str:
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode()
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")


def main():
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "data" / "places.json"
    country_ne = {}
    iso2 = {}
    for d, g in features("ne_10m_admin_0_countries_chn"):
        country_ne[d["ADM0_A3"]] = d["NAME_ZH"]
        iso2[d["ADM0_A3"]] = (d["ISO_A2_EH"] if d["ISO_A2_EH"] not in ("-99", "") else d["ADM0_A3"]).lower()
    iso2.update({"TWN": "tw", "HKG": "hk", "MAC": "mo", "CHN": "cn"})

    def cname(a3):
        return zh_name(a3, country_ne.get(a3))

    ne = []
    for d, g in features("ne_10m_populated_places"):
        ne.append(d)
    by = {}
    for d in ne:
        by.setdefault((d["ADM0_A3"], d["NAME"]), []).append(d)

    places, seen_ids, problems = [], set(), []

    def aliases_of(d, zh):
        al = []
        for k in ("NAME_EN", "NAME", "NAMEASCII", "NAMEALT", "NAME_ZHT"):
            v = (d.get(k) or "").strip()
            for part in v.split("|"):
                part = part.strip()
                if part and part != zh and part not in al:
                    al.append(part)
        a3 = d["ADM0_A3"]
        local = {"JPN": "NAME_JA", "KOR": "NAME_KO", "PRK": "NAME_KO", "VNM": "NAME_VI", "RUS": "NAME_RU",
                 "IDN": "NAME_ID", "THA": None, "KAZ": "NAME_RU", "UZB": "NAME_RU", "KGZ": "NAME_RU",
                 "TJK": "NAME_RU", "TKM": "NAME_RU"}.get(a3)
        if local and d.get(local) and d[local] not in al:
            al.append(d[local])
        for x in EXTRA_ALIASES.get((a3, d["NAME"]), []):
            if x != zh and x not in al:
                al.append(x)
        al = [x for x in al if x not in ALIAS_DROP.get((a3, d["NAME"]), [])]
        if d.get("NAME_ZH") and d["NAME_ZH"] != zh and d["NAME_ZH"] not in al and a3 not in ("TWN", "HKG", "MAC"):
            pass  # Natural Earth 的中文名有误时不当别名
        return al

    def add(pid, name, country, lon, lat, kind, aliases):
        base = pid
        i = 2
        while pid in seen_ids:
            pid = f"{base}-{i}"
            i += 1
        seen_ids.add(pid)
        places.append({"id": pid, "name": name, "country": country, "lon": round(lon, 4), "lat": round(lat, 4),
                       "aliases": aliases, "kind": kind})

    used = set()
    # 首都
    for d in ne:
        a3, nm = d["ADM0_A3"], d["NAME"]
        if "Admin-0 capital" not in d["FEATURECLA"] or (a3, nm) in CAPITAL_SKIP:
            continue
        kind = "城市" if (a3, nm) in NOT_CAPITAL else "首都"
        zh = CAPITAL_ZH.get((a3, nm), d["NAME_ZH"])
        add(f"{iso2.get(a3, a3.lower())}-{slug(d['NAME_EN'] or nm)}", zh, cname(a3), d["LONGITUDE"], d["LATITUDE"],
            kind, aliases_of(d, zh))
        used.add((a3, nm, round(d["LONGITUDE"], 2)))
    # 城市
    for a3, items in CITIES.items():
        for it in items:
            if isinstance(it, str):
                nm, zh, hint = it, None, None
            elif len(it) == 2:
                (nm, zh), hint = it, None
            else:
                nm, zh, hint = it
            cands = by.get((a3, nm), [])
            if hint is not None:
                cands = [c for c in cands if abs(c["LONGITUDE"] - hint) < 0.05]
            if not cands:
                problems.append(f"找不到 {a3} {nm}")
                continue
            d = max(cands, key=lambda c: c["POP_MAX"] or 0)
            key = (a3, nm, round(d["LONGITUDE"], 2))
            if key in used:
                # 已作为首都收录；有人工中文名时改名
                if zh:
                    for p in places:
                        if p["lon"] == round(d["LONGITUDE"], 4) and p["lat"] == round(d["LATITUDE"], 4):
                            p["name"] = zh
                continue
            used.add(key)
            zh = zh or d["NAME_ZH"]
            kind = "城市"
            add(f"{iso2.get(a3, a3.lower())}-{slug(d['NAME_EN'] or nm)}", zh, cname(a3), d["LONGITUDE"], d["LATITUDE"],
                kind, aliases_of(d, zh))
    # 人工补充
    for pid, name, country, lon, lat, kind, al in MANUAL:
        if len(country) == 3 and country.isupper():
            country = cname(country)
        add(pid, name, country, lon, lat, kind, al)

    # 自查：同名同国只留一个
    names = {}
    for p in places:
        names.setdefault((p["name"], p["country"]), []).append(p["id"])
    for k, v in names.items():
        if len(v) > 1:
            problems.append(f"重名：{k} {v}")
    out.write_text(json.dumps(places, ensure_ascii=False, indent=1), encoding="utf-8")
    print(f"{len(places)} 条 → {out}")
    from collections import Counter
    print(Counter(p["kind"] for p in places))
    print(Counter(p["country"] for p in places).most_common(15))
    for pr in problems:
        print("！", pr)


if __name__ == "__main__":
    main()
