# GnoixMini

一个 ~3 MB 的 Gnoix 微内核宿主。**不重新发明任何东西**：契约层直接 vendor 自
[`oilycn/Gnoix`](https://github.com/oilycn/Gnoix)，插件用官方 `.gnoixplugin`，
源用官方 `config.json` / `source.json` 格式。

用来弄清两件事：`.gnoixplugin` 到底怎么被加载，以及「源」到底长什么样。

> **v2.0.0 变更**：撤掉内嵌的官方 `VideoPlugin`。它的嵌套 framework 无法被侧载工具
> 签名，会在启动 `dlopen` 时被内核 SIGKILL —— 这就是 v1 装上去闪退的原因。
> 现在改由自带的 `GnoixSamplePlugin` 验证加载链路，官方插件改为手动加载 + 崩溃隔离。
> 详见「关键点二」。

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

v1 试过一条捷径：把插件塞进主包 `Frameworks/`，指望侧载工具（SideStore /
Sideloadly）在装 App 时顺手签掉。**这条路是错的，表现就是点开即闪退。**

原因在嵌套那一层：

```
GnoixMini.app/Frameworks/
├── VideoPlugin.framework/            ← 侧载工具会签这一层
│   └── Frameworks/
│       ├── Kanna.framework/          ← 这一层不会被签
│       ├── SnapKit.framework/
│       └── SwiftSoup.framework/
```

侧载工具只递归 `.app` 下第一层的 framework，不会钻进 framework 里再签一层。
宿主启动扫描时把 `VideoPlugin.framework` 扫出来就 `dlopen`，dyld 顺着
`@rpath/Kanna.framework/Kanna` 去映射一个没有签名的镜像 —— 内核直接
**SIGKILL**，进程瞬间消失，`NSSetUncaughtExceptionHandler`、`signal()`、
任何 Swift `catch` 都不会被调用。这就是为什么它「闪退」而不是「报错」。

v2 的结论：**不在启动路径上放任何不是自己编译的二进制。**

- 自带 `Plugins/SamplePlugin`（源码在本仓库），跟着 App 一起编、一起签，
  走完全相同的七步链路，不存在签名主体不一致的问题；
- 官方插件仍然可以装进 `Documents/Plugins/` 学习，但**不自动加载**，
  必须手动点，并且有崩溃隔离（见下）；
- 宿主的 `AppState.bootstrap()` 移进了 `init`，UI 首帧之前注册表就已就绪，
  TabView 不会在运行时改变结构。

### 关键点三：crash guard —— 唯一能兜住 SIGKILL 的办法

SIGKILL 拦不住，那就别在同一个进程里赌。`dlopen` 之前先在 `UserDefaults`
落一个标记并立刻 `synchronize()`，函数返回后清掉：

```swift
armCrashGuard(id)                     // 落盘 "我正在加载 X"
guard let h = dlopen(...) else { ... } // 这里死掉 → 标记留下
registerEntryClass(record)
clearCrashGuard(id)                    // 只有活下来才会走到这
```

下次启动看到标记还在，就判定「上一次是它干的」，直接把该插件标记为
**隔离**并跳过。想再试一次，得由用户在插件详情页手动点「强制重试」。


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

## 三点五、把插件包弄进 App（v2.1 修复「在文件里选不了」）

三条路都能用：

1. 插件页 →「导入 .gnoixplugin」→ 选择器里选**所有文件**。
   `allowedContentTypes` 已改为 `public.item`；自定义扩展名不再被系统静默过滤。
2. 「文件」App 里长按包 → 共享 → **GnoixMini**。App 已声明
   `CFBundleDocumentTypes` + `.gnoixplugin` 的 `UTImportedTypeDeclarations`，
   所以会出现在分享菜单里；`onOpenURL` 直接接住并导入。
3. 「文件」App → 我的 iPhone → GnoixMini → `Plugins/` → 丢进去 → 回插件页点「重新扫描并加载」。

「文件」App 有时会把归档自动解成同名**目录**，导入逻辑也认这种形状：
它会找含 `manifest.json` 的那一层（可能外面还套一层同名目录），再复制到 `Documents/Plugins/`。

注意：能导入 ≠ 能加载。沙盒里的插件二进制没签名，宿主只发现、不自动 `dlopen`。
想加载必须解决签名（官方用 ZSign 重签），这也是本工程的边界所在。

---

## 四、本工程的边界

- **不内置任何具体影视源地址**。App 里只有一个 `config.example.json`，域名全是 `example.com`。
  源是你自己填的，本工程只提供解析、校验、连通性探测。
- **沙盒导入的插件默认不加载**。`Documents/Plugins/` 里的二进制没有签名，iOS 会拒。
  这是平台限制，不是 bug——官方用 ZSign 解决，本工程选择「不碰它就没事」。
  插件页会如实把 `dlerror()` 报出来。
- **不再内嵌官方 VideoPlugin**。它内嵌的 `Kanna/SnapKit/SwiftSoup` 无法被侧载工具签名，
  启动时 `dlopen` 会被内核 SIGKILL。要研究官方插件，请自行导入后手动加载。
- **崩溃现场**写进 `Documents/crash.log`（未捕获异常 + SIGSEGV/ABRT/BUS/ILL）。
  SIGKILL 抓不到——那种情况只能看插件的加载时间线判断死在哪一步。

---

## 五、构建

推到 `main` 即触发 GitHub Actions：

1. 钉 Xcode 16.x / 16.4
2. 克隆 Kingfisher `8.5.0` 源码（官方 IPA 里那份就是 8.5.0），编成动态 framework
3. XcodeGen 生成工程 → 编 Release（未签名）
4. 校验：framework 的 Info.plist 是否齐、插件清单键位、可执行位、rpath、**ABI 符号**
5. 断言宿主二进制**没有** `LC_LOAD_DYLIB` 指向插件（否则 dlopen 链路就是假的）
6. 断言包里**没有** `VideoPlugin.framework`
7. 打 IPA → 挂 Release

第 4 步的 ABI 校验会在装手机之前就回答最关键的问题：我们自己编的
`GnoixPluginKit` 和 `Kingfisher` 能不能满足插件的符号期望。
实测：官方 VideoPlugin 需要的 **122 个 `GnoixPluginKit` 符号、46 个 `Kingfisher` 符号，全部命中，缺失 0**。

注意 `AutoDecryptImageProcessor` 对 `Kingfisher.ImageProcessor` 的一致性描述符
符号名是 `_$s14GnoixPluginKit25AutoDecryptImageProcessorV10Kingfisher0fG0AAMc` ——
两个模块名都出现在里面，按子串 grep 会误判成 Kingfisher 缺失，实际由 `GnoixPluginKit` 导出。

`workflow_dispatch` 会把 `smoke` 一起跑起来：装进 iPhone 16 模拟器、启动、读
`Documents/launch.phase.txt`，**断言最后一行是 `boot.done.modules=1`**。
这是唯一能在装真机之前证明「dlopen → NSClassFromString → +register → 注册表 → 装配 Tab」
整条链真的通了的手段。

```bash
# 本机有 Mac 时
brew install xcodegen && xcodegen generate && open GnoixMini.xcodeproj
```

---

## 六、读代码的顺序

1. `Plugins/SamplePlugin/GnoixSamplePlugin.swift` —— 一个最小可用插件，七步链路的对照物
2. `Host/PluginLoader.swift` —— 七步加载链路 + 崩溃隔离，全文注释
3. `Host/CrashTrap.swift` —— 为什么 SIGKILL 抓不到，以及抓得到的那部分怎么写
4. `Host/MachOInspector.swift` —— 为什么宿主能提前知道缺哪个库
5. `Host/ZipArchive.swift` —— `.gnoixplugin` 就是个 ZIP，没魔法
6. `Views/RootView.swift` —— Tab 从 `ModuleRegistry` 长出来，Core 不 import 任何模块
7. `Host/SourceStore.swift` —— 两种源格式的解析与探测
