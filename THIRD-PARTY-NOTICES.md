# Filewise 第三方许可声明 / Third-party notices

本文件列出 Filewise 源码依赖和运行时会下载的第三方组件。依据是 `GuiweiApp/Package.swift`、`GuiweiApp/Package.resolved`、`vendor/` 和 `GuiweiApp/Sources/Guiwei/ModelDownloader.swift`、`LocalLLM.swift`。许可全文以各自上游为准，随仓库附了两份原文。

This file lists third-party components the Filewise source depends on or downloads at run time. It is based on `GuiweiApp/Package.swift`, `GuiweiApp/Package.resolved`, `vendor/`, and the model code in `ModelDownloader.swift` and `LocalLLM.swift`. Full license texts are those of the upstream projects; two of them are included verbatim in `licenses/`.

## 一、随源码或随构建产物分发的库

| 名称 | 版本 | 许可 | 用法 | 来源 |
|---|---|---|---|---|
| llama.cpp（含 ggml） | b9741 | MIT | 预编译 `vendor/llama.xcframework`，经 `Sources/CLlamaBridge` 调用，用于在本机跑模型 | https://github.com/ggml-org/llama.cpp |
| Sparkle | 2.9.3 | MIT，另含 bsdiff、sais-lite 等内含组件的各自许可 | SwiftPM 依赖，`Package.resolved` 里的唯一一项；构建时嵌入 App。默认不启用，见 README | https://github.com/sparkle-project/Sparkle |

- llama.cpp 的 MIT 全文：`licenses/llama.cpp-LICENSE.txt`（取自上游 b9741 标签的 `LICENSE`）。
- Sparkle 的许可全文，包括 bsdiff、sais-lite 等外部组件的条款：`licenses/Sparkle-LICENSE.txt`（取自上游 2.9.3 标签的 `LICENSE`）。
- `swift build` 会拉取 Sparkle 源码；除这一项外，`Package.resolved` 里没有别的 SwiftPM 依赖。
- llama.cpp 预编译库里是否还带有它自己的第三方源码（上游仓库的 `vendor/` 目录等），这里没有逐项核对；需要时以上游 b9741 发布页和源码树为准。

构建出来的 `Filewise.app` 会把本文件复制到 `Contents/Resources/THIRD-PARTY-NOTICES.md`，App 的「关于」里可以打开。

## 二、模型

Filewise 的源码仓库不含任何模型权重。模型在你的 Mac 上运行，首次启动时按需下载。

| 名称 | 许可 | 用法 | 来源 |
|---|---|---|---|
| Qwen3.5-4B（Q4_K_M GGUF，约 2.7 GB） | Apache-2.0，版权 Alibaba Cloud / Qwen | 默认的本地模型。首次启动时从 ModelScope（优先）或 Hugging Face 下载，下载地址与 sha256 写在 `ModelDownloader.swift` 的 `defaultModel`。GGUF 转换版来自 unsloth/Qwen3.5-4B-GGUF，其模型卡标注 Apache-2.0，基础模型为 Qwen/Qwen3.5-4B | https://huggingface.co/Qwen/Qwen3.5-4B |
| Qwen2.5-0.5B-Instruct、Qwen3-1.7B | Apache-2.0 | 更早版本留下的可选或兜底模型档，代码里有对应的文件名与清理逻辑；新装默认不再下载它们 | https://huggingface.co/Qwen |
| Qwen2.5-3B-Instruct | Qwen Research License，仅限研究或评估 | 0.9.0 之前的官方发行版默认模型。当前源码里没有它的下载地址，只保留文件名，用于识别老用户机器上已有的旧文件、在新模型跑通后清理。想在自己构建的版本里使用它，请先阅读它的许可，并自行承担合规责任 | https://huggingface.co/Qwen/Qwen2.5-3B-Instruct |
| Apple 智能（系统模型，设备支持时可选） | 随 macOS | 通过系统框架调用，不随仓库或安装包分发 | https://developer.apple.com |
| Ollama（可选，用户自装） | MIT | 用户在设置里填写本机 Ollama 地址后，请求只发往该地址；与本仓库的分发无关 | https://github.com/ollama/ollama |

Qwen Notice：Qwen3.5-4B 以 Apache-2.0 许可发布，版权属于 Alibaba Cloud。许可全文见上表来源页的 `LICENSE`。Filewise 不修改、不再分发权重文件，权重由你的 Mac 直接从上游下载。

OCR 使用 macOS 自带的 Vision 框架，不引入额外的第三方 OCR 库。

## 三、素材

`assets/` 里的应用图标是 Gatheon 自制的，不包含在 MIT 授权里，见 `TRADEMARK.md`。界面使用系统字体，不随仓库分发字体文件。仓库里没有第三方图标、插画、照片或地图数据。

## 四、本仓库自己的许可

Filewise 的源码以 MIT 许可发布，见 `LICENSE`。
