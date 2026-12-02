# GnoixMini

一个 ~2 MB 的 Gnoix 微内核宿主。**不重新发明任何东西**：契约层直接 vendor 自
[`oilycn/Gnoix`](https://github.com/oilycn/Gnoix)，插件用官方 `.gnoixplugin`，
源用官方 `config.json` / `source.json` 格式。

用来弄清两件事：`.gnoixplugin` 到底怎么被加载，以及「源」到底长什么样。

---

## 一、真实架构（从官方二进制里读出来的）

把官方 `Gnoix_latest.ipa` 和 `VideoPlugin.gnoixplugin` 拆开后，得到的事实：

```
Gnoix.app/                      15 MB
├── Gnoix                        237 KB   ← 主可执行，真的只是个壳
└── Frameworks/
    ├── GnoixHostUI.framework    14.5 MB  ← 几乎全部体积都在这
    ├── GnoixPluginKit.framework 1.4 MB   ← 契约层（动态库）
    ├── Kingfisher.framework     1.3 MB   ← 插件依赖，由宿主补
    ├── ZIPFoundation.framework  276 KB   ← 解开 .gnoixplugin
    ├── ZSign.dylib              729 KB   ← ★ 递归重签引擎
    ├── OpenSSL.framework        4.8 MB   ← ZSign 依赖
    ├── CydiaSubstrate.framework 257 KB
    ├── TweakLoader.dylib        241 KB
    ├── LCSwitcher.dylib         280 KB
    └── IDevice.framework        5.2 MB   ← 端内自签 / 配对
```

`.gnoixplugin` 就是一个 ZIP：

```
VideoPlugin.gnoixplugin          2.0 MB
├── manifest.json                 171 B
└── VideoPlugin.framework/
    ├── VideoPlugin              3.5 MB   ← 入口类 GnoixVideoPlugin
    ├── Info.plist                898 B   ← 带 GnoixPluginID / EntryClass / APIVersion
    └── Frameworks/              ← 私有依赖，跟着插件走
        ├── SwiftSoup.framework  1.4 MB
        ├── Kanna.framework      160 KB
        └── SnapKit.framework    205 KB
```

`manifest.json` 全文就这么点：

```json
{
  "id": "video",
  "name": "视频",
  "version": "1.3.25",
  "apiVersion": 1,
  "entryClass": "GnoixVideoPlugin",
  "binaryPath": "VideoPlugin.framework/VideoPlugin"
}
```

### 关键点一：框架名不能改

VideoPlugin 的 `LC_LOAD_DYLIB` 里写着：

```
@rpath/GnoixPluginKit.framework/GnoixPluginKit
```

框架名、可执行名、`CFBundleIdentifier`（`cn.oily.gnoix.pluginkit`）三者任一不符，
dyld 在 `dlopen` 阶段就报 `Library not loaded`，根本进不到 `register()`。
**这个框架必须编成动态库**——静态链接会让宿主和插件各持一份 `ModuleRegistry.shared`，
插件注册进自己那份，宿主永远看不见。

### 关键点二：插件二进制是未签名的

```
VideoPlugin  →  LC_CODE_SIGNATURE: 不存在
```

这就是官方为什么要在 `dlopen` 之前跑 `ZSign`：用用户自己的证书把插件二进制
**连同它的私有依赖 framework** 递归重签一遍，否则 iOS 直接拒绝映射可执行页。

本工程走另一条路：**把插件塞进主包 `Frameworks/`，让侧载工具在装 App 时一起签掉**。
代价是插件版本跟着 App 走，好处是不用把 ZSign + OpenSSL 编进来。
想学重签，去读 `ZSign.dylib` 和 OpenSSL 那 5.5 MB——那才是官方方案。

### 关键点三：Kingfisher 不在插件包里

VideoPlugin 链接了 `@rpath/Kingfisher.framework/Kingfisher`，但包里没有。
它由宿主提供。CI 因此要从官方 IPA 里把 `Kingfisher.framework` 取出来一起装进去。
少了它，`dlopen` 只会甩一句黑话：

```
Library not loaded: @rpath/Kingfisher.framework/Kingfisher
```

本工程的插件页会把这类缺失**提前算出来**，不用等 dyld 报错。

---

## 二、加载链路（每一段都可失败，每段都报原因）

| # | 步骤 | 失败时会看到 |
|---|---|---|
| 1 | 找包（Bundle/Frameworks 或 Documents/Plugins） | 「没有发现任何插件包」 |
| 2 | 读清单（manifest.json，缺失回落 Info.plist） | 「manifest.json 解析失败」 |
| 3 | 校验 `apiVersion` | 「apiVersion 3 与宿主 1 不符」 |
| 4 | 定位 `binaryPath` | 「找不到二进制：…」 |
| 5 | 依赖预检（解析 `LC_LOAD_DYLIB` + `@rpath`） | 逐条列出红色缺失项 |
| 6 | `dlopen`（先 LOCAL 再 GLOBAL） | `dlerror()` 原文 |
| 7 | `NSClassFromString(entryClass)` → `+register()` | 「找不到类 / 没有实现 +register」 |

第 7 步必须走 ObjC 运行时：插件和宿主是分别编译的，Swift 符号不稳定，
`@objc` 类名查找 + 类方法调用是唯一可靠的跨二进制通道。这也是上游把入口协议
标成 `@objc(GnoixPluginEntryPoint)` 的原因。

---

## 三、「源」的两种格式

### A. 内容源订阅 `config.json`（视频源）

```json
{
  "name": "我的自建源订阅",
  "version": "1.0",
  "sites": [
    { "name": "极速影视", "type": "js",  "api": "https://example.com/spiders/jisu.js", "searchable": 1 },
    { "name": "某采集站", "type": "api", "api": "https://cms.example.com/api.php/provide/vod/", "searchable": 1 }
  ]
}
```

`type: api` 走 MacCMS 协议，宿主自动追加：

```
{base}?ac=list
{base}?ac=videolist&t={tid}&pg={page}
{base}?ac=videolist&wd={keyword}&pg={page}
{base}?ac=detail&ids={videoId}
```

`type: js` 是一份跑在 `JavaScriptCore` 里的脚本，兼容三套规范：

- **Gnoix 原生 Spider**：`var spider = { home, category, detail, play, search }`
- **DRpy / TVBox**：`var rule = { title, host, url, 一级, 二级, lazy }`
- **XPTV 扩展**

脚本里可用的内置 API：

| API | 说明 |
|---|---|
| `request(url, opts)` | 同步请求，返回 `.text` / `.status` / `.json()` |
| `pdfa(html, sel)` | 选元素集合（SwiftSoup） |
| `pdfh(html, sel)` | 取文本/属性，`div&&Text`、`a&&href`、`img&&data-original`，支持 `:eq(n)` |
| `pd(html, sel, host)` | 取属性并补全相对路径 |
| `md5` / `base64Encode` / `base64Decode` / `aesDecrypt` / `CryptoJS` | 编解码与加解密 |
| `PC_UA` / `MOBILE_UA` / `IOS_UA` / `UC_UA` | UA 常量 |

选集语法：`集名$播放地址`，集之间 `#`，多线路之间 `$$$` 严格一一对应。

```json
"vod_play_from": "线路1$$$线路2",
"vod_play_url":  "第1集$url1#第2集$url2$$$第1集$url3#第2集$url4"
```

### B. 应用源 `source.json`（IPA 商店源）

AltStore / SideStore 格式，顶层是 `apps[]`，每个 app 带 `versions[]`。

两种格式靠顶层键自动识别（`sites` / `apps`），跟官方源一个路子。
格式不对直接报错，不会静默吞掉。

---

## 四、本工程的边界

- **不内置任何具体影视源地址**。App 里只有一个 `config.example.json`，域名全是 `example.com`。
  源是你自己填的，本工程只提供解析、校验、连通性探测。
- **沙盒导入的插件加载不了**。`Documents/Plugins/` 里的二进制没有签名，iOS 会拒。
  这是平台限制，不是 bug——官方用 ZSign 解决，本工程用「塞进主包」绕过。
  插件页会如实把 `dlerror()` 报出来。
- **模拟器上 VideoPlugin 一定加载失败**。它是设备版 arm64（`LC_BUILD_VERSION` 平台为 iPhoneOS），
  模拟器里平台不匹配。冒烟测试只验宿主能起，不验插件能加载。

---

## 五、构建

推到 `main` 即触发 GitHub Actions：

1. 钉 Xcode 16.x / 16.4
2. 下载官方 `VideoPlugin.gnoixplugin`，解出 framework
3. 克隆 Kingfisher `8.5.0` 源码（官方 IPA 里那份就是 8.5.0），编成动态 framework
4. XcodeGen 生成工程 → 编 Release（未签名）
5. 把 VideoPlugin 拷进 `.app/Frameworks/`
6. 校验：framework 的 Info.plist 是否齐、可执行位、rpath、**ABI 符号**
7. 打 IPA → 挂 Release

第 6 步的 ABI 校验会在装手机之前就回答最关键的问题：我们自己编的
`GnoixPluginKit` 和 `Kingfisher` 能不能满足官方 `VideoPlugin` 的符号期望。
实测结果：VideoPlugin 需要的 **122 个 `GnoixPluginKit` 符号、46 个 `Kingfisher` 符号，全部命中，缺失 0**。

注意 `AutoDecryptImageProcessor` 对 `Kingfisher.ImageProcessor` 的一致性描述符
符号名是 `_$s14GnoixPluginKit25AutoDecryptImageProcessorV10Kingfisher0fG0AAMc` ——
两个模块名都出现在里面，按子串 grep 会误判成 Kingfisher 缺失，实际由 `GnoixPluginKit` 导出。

```bash
# 本机有 Mac 时
brew install xcodegen && xcodegen generate && open GnoixMini.xcodeproj
```

---

## 六、读代码的顺序

1. `Host/PluginLoader.swift` —— 七步加载链路，全文注释
2. `Host/MachOInspector.swift` —— 为什么宿主能提前知道缺哪个库
3. `Host/ZipArchive.swift` —— `.gnoixplugin` 就是个 ZIP，没魔法
4. `Views/RootView.swift` —— Tab 从 `ModuleRegistry` 长出来，Core 不 import 任何模块
5. `Host/SourceStore.swift` —— 两种源格式的解析与探测
