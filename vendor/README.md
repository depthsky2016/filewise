# vendor/

`llama.xcframework/` 是 llama.cpp b9741 官方发布的 `llama-b9741-xcframework.zip` 里的 macOS 切片（arm64 + x86_64，约 10 MB），原样放进来，没有改动。llama.cpp 的许可是 MIT，全文在 `../licenses/llama.cpp-LICENSE.txt`。

`GuiweiApp/Package.swift` 通过 `.binaryTarget(name: "llama", path: "../vendor/llama.xcframework")` 引用它，`GuiweiApp/Sources/CLlamaBridge/` 是调用它的一层很薄的 C 桥。

想换成自己编译的版本：从 https://github.com/ggml-org/llama.cpp/releases/tag/b9741 下载 `llama-b9741-xcframework.zip`，解压后把里面的 macOS 切片覆盖到这个目录即可。换到别的版本时要同步核对 `Sources/CLlamaBridge/bridge.c` 用到的接口。

`llama.xcframework/` is the macOS slice of the official `llama-b9741-xcframework.zip` from llama.cpp b9741 (arm64 + x86_64, about 10 MB), unmodified. llama.cpp is MIT licensed; the full text is in `../licenses/llama.cpp-LICENSE.txt`. To use your own build, take the zip from https://github.com/ggml-org/llama.cpp/releases/tag/b9741 and replace this directory; if you move to another version, re-check the API used by `Sources/CLlamaBridge/bridge.c`.
