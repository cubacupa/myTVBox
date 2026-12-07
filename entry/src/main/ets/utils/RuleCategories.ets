/**
 * 规则站（Kazumi 规则）的分类浏览预设。
 *
 * Kazumi 的规则格式只有「搜索 + 选集」，压根没有分类字段——所以规则站的内容在
 * 客户端永远是一坨平的搜索结果。但这类站（尤其 MacCMS 系）自己在网页上有完整的
 * 分类和筛选：`/vodshow/{type}--------{page}---.html`，还带题材/地区/年份参数。
 *
 * 这里用「站点 → 分类列表」的预设把网页上现成的分类接回来：每个分类只要一个
 * 地址模板（@page 换成页码）加四个 XPath（列表项 / 片名 / 详情链接 / 海报）。
 * 规则本身不用改，也不会被第三方规则覆盖。
 *
 * 分页公式对所有 MacCMS 站通用：把 URL 末尾的 3 个短横去掉，插页码，再补 `---`。
 *   1-----------        → 1--------2---        （无筛选）
 *   1---冒险--------    → 1---冒险-----2---    （带题材）
 *   1-日本----------    → 1-日本-------2---    （带地区）
 */

export interface RuleCategory {
  /** 分类显示名（电视上就是 chip 上的字） */
  name: string;
  /** 列表页地址模板，@page 会被替换成页码 */
  url: string;
  /** XPath：一页里的条目容器 */
  list: string;
  /** XPath：条目里的片名（相对容器求值） */
  nameX: string;
  /** XPath：条目里的详情页链接 */
  href: string;
  /** XPath：条目里的海报 img */
  pic: string;
  /**
   * API 型分类（走规则自己的 searchApiConfig，不抓网页）：
   * 把搜索参数里值为 @keyword 的那个键换成 apiParam=apiValue。
   * giriGiriLove 就是这种——站点只给 JSON 接口，没有可抓的分类页。
   */
  apiParam?: string;
  apiValue?: string;
}

/** 7sefun 的列表页结构：div.video.anim > a.video-wrapper > img.videoimg + div.video-name */
const SEVEN_LIST: string = '//div[contains(@class,"video") and contains(@class,"anim")]';
const SEVEN_NAME: string = '//div[@class="video-name"]';
const SEVEN_HREF: string = '//a[@class="video-wrapper"]';
const SEVEN_PIC: string = '//img[@class="videoimg"]';

function seven(name: string, path: string): RuleCategory {
  const c: RuleCategory = {
    name: name,
    url: 'https://www.7sefun.top/vodshow/' + path + '@page---.html',
    list: SEVEN_LIST,
    nameX: SEVEN_NAME,
    href: SEVEN_HREF,
    pic: SEVEN_PIC
  };
  return c;
}

/**
 * aafun（moonci.com）的列表页结构：
 *   li.hl-list-item > a.hl-item-thumb[title|href|data-original] + div.hl-item-title a
 * 分类走 /browse/{type}--------{page}---.html，第 1 页 page 段为空。
 */
const AAFUN_LIST: string = '//li[contains(@class,"hl-list-item")]';
const AAFUN_NAME: string = '//div[contains(@class,"hl-item-title")]/a';
const AAFUN_HREF: string = '//a[contains(@class,"hl-item-thumb")]';
const AAFUN_PIC: string = '//a[contains(@class,"hl-item-thumb")]';

function aafun(name: string, typeId: string): RuleCategory {
  const c: RuleCategory = {
    name: name,
    url: 'https://www.moonci.com/browse/' + typeId + '--------@page---.html',
    list: AAFUN_LIST,
    nameX: AAFUN_NAME,
    href: AAFUN_HREF,
    pic: AAFUN_PIC
  };
  return c;
}

/** aafun 主分类：新番 / 番剧 / 剧场，id 取自首页导航的 /type/{id}.html */
const AAFUN_CATS: RuleCategory[] = [
  aafun('新番', '20'),
  aafun('番剧', '21'),
  aafun('剧场', '22')
];

/**
 * LMM（lmm22.com）的列表页结构：div.video-img-box > div.img-box a[href^="/detail/"]
 *   + img.lazyload[@data-src] + h6.title a
 * 分类走 /type/{en}.html，第 1 页无后缀，第 N 页 /type/{en}_{N}.html，
 * 所以模板用 `_@page`：第 1 页把整段去掉，第 N 页换成 _N。
 */
const LMM_LIST: string = '//div[contains(@class,"video-img-box")]';
const LMM_NAME: string = '//h6[contains(@class,"title")]/a';
const LMM_HREF: string = '//div[contains(@class,"img-box")]//a[@href]';
const LMM_PIC: string = '//img[contains(@class,"lazyload")]';

function lmm(name: string, slug: string): RuleCategory {
  const c: RuleCategory = {
    name: name,
    url: 'https://www.lmm22.com/type/' + slug + '_@page.html',
    list: LMM_LIST,
    nameX: LMM_NAME,
    href: LMM_HREF,
    pic: LMM_PIC
  };
  return c;
}

/** LMM 主分类，slug 取自首页导航的 /type/{en}.html */
const LMM_CATS: RuleCategory[] = [
  lmm('番剧', 'dongman'),
  lmm('日本动漫', 'ribendongman'),
  lmm('国产动漫', 'guochandongman'),
  lmm('欧美动漫', 'oumeidongman'),
  lmm('动态漫画', 'dongtaiman'),
  lmm('电影', 'dianying'),
  lmm('日本特摄剧', 'teshepian'),
  lmm('日本动画电影', 'ribendonghuadianying'),
  lmm('国产动画电影', 'guochandonghuadianying'),
  lmm('欧美动画电影', 'oumeidonghuadianying')
];

/**
 * path 的前缀就是「短横去掉最后 3 个」的结果，所以模板末尾统一再补 `@page---`。
 * 题材用百分号编码写死，避免不同平台 encodeURIComponent 的差异。
 */
const SEVEN_CATS: RuleCategory[] = [
  seven('TV番剧', '1--------'),
  seven('剧场电影', '2--------'),
  seven('特摄剧', '4--------'),
  seven('番剧·日本', '1-%E6%97%A5%E6%9C%AC-------'),
  seven('番剧·异世界', '1---%E5%BC%82%E4%B8%96%E7%95%8C-----'),
  seven('番剧·热血', '1---%E7%83%AD%E8%A1%80-----'),
  seven('番剧·战斗', '1---%E6%88%98%E6%96%97-----'),
  seven('番剧·奇幻', '1---%E5%A5%87%E5%B9%BB-----'),
  seven('番剧·冒险', '1---%E5%86%92%E9%99%A9-----'),
  seven('番剧·恋爱', '1---%E6%81%8B%E7%88%B1-----'),
  seven('番剧·搞笑', '1---%E6%90%9E%E7%AC%91-----'),
  seven('番剧·日常', '1---%E6%97%A5%E5%B8%B8-----'),
  seven('番剧·科幻', '1---%E7%A7%91%E5%B9%BB-----'),
  seven('番剧·校园', '1---%E6%A0%A1%E5%9B%AD-----'),
  seven('番剧·治愈', '1---%E6%B2%BB%E6%84%88-----'),
  seven('番剧·推理', '1---%E6%8E%A8%E7%90%86-----'),
  seven('番剧·机战', '1---%E6%9C%BA%E6%88%98-----'),
  seven('番剧·百合', '1---%E7%99%BE%E5%90%88-----'),
  seven('番剧·后宫', '1---%E5%90%8E%E5%AE%AB-----'),
  seven('番剧·穿越', '1---%E7%A9%BF%E8%B6%8A-----'),
  seven('番剧·Netflix', '1---Netflix-----')
];

/** DM84（动漫巴士 dm84.tv）的列表页结构：li > div.item > a.cover.lazy + a.title + span.desc */
const DM84_LIST: string = '//li/div[contains(@class,"item")]';
const DM84_NAME: string = '//a[contains(@class,"title")]';
const DM84_HREF: string = '//a[contains(@class,"title")]';
const DM84_PIC: string = '//a[contains(@class,"cover")]';

function dm84(name: string, typeId: string): RuleCategory {
  const c: RuleCategory = {
    name: name,
    // 站点会换域名（dm84.tv / dmbus.cc 都是它），所以只写路径，主机名用规则自己的 baseURL。
    // 第 1 页没有页码段（/list-1.html），第 N 页是 /list-1-N.html，
    // 靠 browseCategory 对第 1 页去掉「-.html」里的那个连字符
    url: '/list-' + typeId + '-@page.html',
    list: DM84_LIST,
    nameX: DM84_NAME,
    href: DM84_HREF,
    pic: DM84_PIC
  };
  return c;
}

/** DM84 主分类，id 取自首页导航的 /list-{id}.html */
const DM84_CATS: RuleCategory[] = [
  dm84('国漫', '1'),
  dm84('日漫', '2'),
  dm84('欧美动漫', '3'),
  dm84('电影', '4')
];

/**
 * giriGiriLove（ani.girigirilove.com）没有可抓的分类页——站点是 React SPA，
 * 但它的 JSON 接口自报题材表（`api.php/Vod/get_class`），列表接口也认 `vod_class`。
 * 所以这类分类只给名字：真正请求时把规则搜索参数里的 vod_name 换成 vod_class=题材。
 */
function giri(name: string): RuleCategory {
  const c: RuleCategory = {
    name: name,
    url: '',
    list: '',
    nameX: '',
    href: '',
    pic: '',
    apiParam: 'vod_class',
    apiValue: name
  };
  return c;
}

/** 题材名照抄接口 get_class 的返回（只是把热门的排前面），瞎编一个不存在的题材点进去就是空列表 */
const GIRI_CATS: RuleCategory[] = [
  giri('热血'), giri('奇幻'), giri('冒险'), giri('爱情'), giri('喜剧'),
  giri('剧情'), giri('科幻'), giri('悬疑'), giri('恐怖'), giri('动作'),
  giri('战争'), giri('校园'), giri('后宫'), giri('运动'), giri('职场'),
  giri('百合'), giri('乙女'), giri('机甲'), giri('日常'), giri('魔法少女'),
  giri('异世界'), giri('爱抖露'), giri('音乐'), giri('萌')
];

/** 站点指纹 → 分类列表。用域名子串匹配，换域名（.top/.com）也能命中。 */
function presetsFor(baseURL: string): RuleCategory[] {
  const low: string = baseURL.toLowerCase();
  if (low.indexOf('7sefun') >= 0) {
    return SEVEN_CATS;
  }
  if (low.indexOf('girigirilove') >= 0) {
    return GIRI_CATS;
  }
  if (low.indexOf('dm84') >= 0 || low.indexOf('dmbus') >= 0) {
    return DM84_CATS;
  }
  if (low.indexOf('moonci') >= 0 || low.indexOf('aafun') >= 0) {
    return AAFUN_CATS;
  }
  if (low.indexOf('lmm22') >= 0 || low.indexOf('lmm85') >= 0) {
    return LMM_CATS;
  }
  return [];
}

/**
 * 取某个规则站的分类。规则没人声明分类时返回空数组，调用方据此隐藏入口。
 * 地址优先用规则里的 baseURL，取不到就退回 searchURL 的主机名。
 */
/**
 * 取某个规则站的分类，地址用规则的 baseURL（取不到退回 searchURL 的主机名）。
 * 参数只收字符串：ArkTS 不支持结构化类型，直接传规则对象会编译不过。
 */
export function categoriesFor(baseURL: string, searchURL: string): RuleCategory[] {
  const probe: string = baseURL.length > 0 ? baseURL : searchURL;
  return presetsFor(probe);
}
