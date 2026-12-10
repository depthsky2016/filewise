<p align="center"><img src="assets/icon-1024.png" width="96" alt="Filewise"></p>

<h1 align="center">Filewise</h1>

<p align="center"><b>按文件里写了什么来起名。免费开源的 Mac 文件整理工具，像 Hazel，但不用写规则，全部在本机完成。</b></p>

<p align="center">
  <a href="https://filewise.gatheon.com/?ct=github-filewise-badge"><img src="https://img.shields.io/badge/%E5%AE%98%E7%BD%91-filewise.gatheon.com-1C6FD1?style=for-the-badge&logo=safari&logoColor=white" height="40" alt="官网: filewise.gatheon.com"></a>
  &nbsp;
  <a href="https://github.com/depthsky2016/filewise/releases/latest"><img src="https://img.shields.io/badge/%E4%B8%8B%E8%BD%BD-%E5%85%8D%E8%B4%B9%20%C2%B7%20Mac-1F1A13?style=for-the-badge&logo=apple&logoColor=white" height="40" alt="下载"></a>
</p>

<p align="center"><a href="README.md">English</a> · 中文 · <a href="https://filewise.gatheon.com/?ct=github-filewise">官网</a> · <a href="https://github.com/depthsky2016/filewise/releases/latest">下载</a></p>

<p align="center">
  <a href="https://github.com/depthsky2016/filewise/stargazers"><img src="https://img.shields.io/github/stars/depthsky2016/filewise?style=flat-square" alt="Stars"></a>
  <a href="https://github.com/depthsky2016/filewise/releases/latest"><img src="https://img.shields.io/github/v/release/depthsky2016/filewise?style=flat-square&label=version" alt="Version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20·%20Apple%20silicon-black?style=flat-square&logo=apple" alt="macOS 14+">
</p>

![Filewise 整理前后的对照表](https://filewise.gatheon.com/assets/shots/filewise-case-2-organized-zh.webp)

```sh
brew install --cask gatheon-apps/tap/filewise
```

## 和 Hazel 有什么不同

Hazel 是 Mac 上老牌的文件夹自动化工具：你写规则（「文件名含『发票』就移到财务」），它照着执行。Filewise 从另一头做起：先读文件内容，再给出名字。一份叫 `扫描件0007.pdf` 的合同不用写任何规则，就能改成 `2026-07-01_房屋租赁合同.pdf`。

| | Hazel | Filewise |
|---|---|---|
| 价格 | 42 美元 | 免费，MIT 开源 |
| 怎么判断 | 按你写的规则 | 读内容（PDF、Office、文本、扫描件和截图）后给出名字 |
| 改之前 | 规则自动执行 | 先出对照表，勾了哪行才改哪行 |
| 在哪里处理 | 本机 | 本机，用本地模型；没有账号，不上传 |

已经有一套好用的 Hazel 规则，就继续用。Filewise 管的是规则写不出来的那些地方：下载、桌面、手机扫进来的文件。

## 它做什么

- 读内容起名。PDF、Office 文档和文本直接读，扫描件和截图用系统自带的 Vision 做中英文文字识别，再按「何时、谁、什么类型、关于什么」起名。
- 先出对照表。每一行写着它读到了什么、建议的新名字和把握高低，勾选之后才会改名。
- 可以撤销。每次改名都记在撤销日志里，一键回到原来的名字。
- 读不懂就保留原名。读出来是乱码或信号太弱的文件，它不会硬编一个名字。
- 不删除文件。它只改名和移动。
- 在后台看着下载和桌面这些文件落地的地方，文件一到就先读好、备好方案，你回头确认即可。
- 也是一个日常能用的文件管理器：标签页、双栏、搜索、预览；在设置里开启内容索引后，还能按文件里的词搜。

官网：https://filewise.gatheon.com

## 一次真实的整理

下面的数字来自官网的一篇实测记录。13 个虚构的演示文件，名字都是 IMG_4821、扫描件0007、下载 (3) 这一类，合计约 2.6 MB。机器是 M3 芯片、16 GB 内存的 Mac。

- 第一次整理用了 21.4 秒，其中包含把本地模型载入内存的时间；模型已经载入后，重新整理同一批文件用了 1.0 秒。
- 9 个文件得到改名建议：6 个准确，1 个大致对，2 个不对。另外 4 个保留了原名。
- 3 个标「高」把握的建议全部正确，错的都在「中」把握里。
- 应用 9 个改名用了 0.1 秒。点撤销后 13 个文件全部回到原名，内容逐个核对过没有变化。

这次测的是 0.8.1 开发过程中的代码，当时的模型是 Qwen2.5-3B；0.9.0 换了默认模型，这组数字没有重测。样本只有 13 个文件，不能当成准确率。完整记录：https://filewise.gatheon.com/guides/real-test-organize-13-files-mac

## 安装

- 官网下载：https://filewise.gatheon.com
- Homebrew：`brew install --cask gatheon-apps/tap/filewise`
- GitHub Releases：本仓库的 Releases 页面

要求 Apple 芯片、macOS 14 或更新。官方安装包已经过 Apple 公证，约 3 MB。模型不在安装包里：首次启动时在本机下载约 2.7 GB 的模型文件，下载地址是 ModelScope 和 Hugging Face。如果你的 Mac 开了 Apple 智能，可以直接用系统模型，不用下载。也可以在设置里改用你自己装的 Ollama。

## 隐私

- 文件的内容、文件名和路径不会上传。读取、文字识别、起名都在本机完成，没有账号。
- 官方安装包默认发送匿名使用统计，内容限于功能使用事件、版本、系统、随机设备 ID 和粗略分桶，不含文件名、路径和内容。可以在设置里关闭。
- 从源码自行构建的版本默认不发送任何统计，统计地址要在构建时显式设置才会生效。设置页里这一段会写明「这个版本没有配置统计地址」。
- 更新检查和模型下载是普通的网络请求。自行构建的版本默认不带自动更新。

官方版的隐私政策：https://filewise.gatheon.com/privacy

## 从源码构建与运行测试

环境：Apple 芯片的 Mac，macOS 14 或更新，Xcode（含命令行工具）。`Package.swift` 声明的最低 Swift 工具链版本是 5.9；本仓库的构建和测试是在 Xcode 27.2（Swift 6.4.2）上验证的。需要 python3（多语言检查脚本用）。第一次构建会从 GitHub 拉取 Sparkle。

运行测试：

```bash
cd GuiweiApp
python3 Localization/loc.py build   # 先生成语言包，部分测试要读它
swift test
```

`swift test` 里有一部分测试会用离屏方式渲染界面，一部分需要真实模型。需要真实模型的测试在没设环境变量时会自动跳过（`FILEWISE_REAL_MODEL=<gguf 路径>`、`FW_PERF_REAL=1`）。只想跑逻辑类测试、不渲染界面时，可以这样：

```bash
swift test --skip Offscreen --skip Hosting --skip PermissionGuide
```

构建 App：

```bash
./build.sh
```

产物是 `dist/Filewise.app`。脚本会做多语言检查、编译、组装、ad-hoc 签名。设置环境变量 `CODESIGN_IDENTITY` 可以换成你自己的签名身份。脚本不会安装到 /Applications，也不做公证，不上传任何东西。

自行构建的版本和官方版有几处不同：

- 不带自动更新。只有同时设置 `FILEWISE_FEED_URL` 和 `FILEWISE_SU_PUBLIC_KEY`，才会写入 Sparkle 的更新源并启动更新器。
- Bundle ID 默认是 `dev.local.filewise`，官方版是另一个，所以系统会把两者当成不同的 App。第一次运行自己构建的版本时，「完全磁盘访问」等权限需要重新授权；用 ad-hoc 签名时，每次重新构建后也要重新授权。可以用 `FILEWISE_BUNDLE_ID` 改成别的值。
- 不发送匿名统计。要接自己的接收端，设置 `FILEWISE_TELEMETRY_ENDPOINT` 和 `FILEWISE_OPTIN_ENDPOINT`。
- 模型不随包，首次启动时下载，和官方的精简版一样。

首次运行时，App 会引导你授予「完全磁盘访问」，它是读取下载、桌面和文稿里文件内容所需要的。

数据保存在 `~/Library/Application Support/Filewise`，删除 App 和这个目录就是清空。

## 目录结构

```
GuiweiApp/                 Swift Package
  Sources/Guiwei/          App 本体：界面、整理引擎、命名、撤销、模型下载、更新
  Sources/FilewiseCore/    界面文案查表等共用代码
  Sources/CLlamaBridge/    调用 llama.cpp 的一层 C 桥
  Sources/FWCLI/           命令行工具 fw
  Sources/FilewiseMCP/     只读的 MCP 接口（实验性）
  Tests/                   单元测试
  Localization/            中英文界面文案与检查脚本 loc.py
vendor/                    预编译的 llama.xcframework（macOS 切片，约 10 MB）
assets/                    应用图标
licenses/                  llama.cpp 与 Sparkle 的许可原文
build.sh                   从源码构建 dist/Filewise.app
install.sh                 读取官方更新清单并安装最新的官方版
```

`Package.swift` 里的 App 目标叫 `Guiwei`，是项目早期的内部名字，产品名一直是 Filewise。

## 模型与许可

默认模型是 Qwen3.5-4B（Q4_K_M，约 2.7 GB），许可是 Apache-2.0，来自 Alibaba Cloud 的 Qwen 团队，GGUF 转换版来自 unsloth/Qwen3.5-4B-GGUF。仓库里没有任何模型权重，下载地址和 sha256 写在 `GuiweiApp/Sources/Guiwei/ModelDownloader.swift`。除此之外，Filewise 也支持 Apple 智能和 Ollama。各模型的许可见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。

## 许可

源码以 MIT 许可发布，见 [LICENSE](LICENSE)。Filewise 的名称与图标不随 MIT 授权，见 [TRADEMARK.md](TRADEMARK.md)。第三方组件和模型的许可见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。

## 作者和其他工具

我白天社畜，晚上和 AI 一起做产品，留给产品的只有晚上两个小时。这一路怎么做的，我都记录在[业余巨头](https://sidegiants.com/?ct=github-filewise)；其他工具和最近在写的东西，在[我的 GitHub 主页](https://github.com/depthsky2016)。

加作者[微信](https://sidegiants.com/wx?p=filewise&s=github) sidegiants，送一款 App 的永久版，有问题也直接找我。

- [Shotbox](https://github.com/depthsky2016/shotbox)：截图后在本机识别图里的字，记得一个词就能搜回原图。
- [Zapthen](https://github.com/depthsky2016/zapthen)：按住右键 0.3 秒叫出面板，搜 App、算算式、翻剪贴板。
- [常新](https://github.com/depthsky2016/freshen)：一次查完 Mac 上所有 App 的更新，点一下装好，旧版留 3 天可还原。

## 反馈

在本仓库提 issue，或写信到 filewise@gatheon.com。
