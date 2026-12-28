import Foundation

// 自动命名前的安全过滤：源码/构建文件绝不该被 AI 改名（改名会断 import / 编译，如 develop.py→import_site-xxx.py），
// 开发/依赖目录里的文件也一律跳过。用于「后台盯梢」与「批量整理」；单文件手动改名不调此函数（尊重用户显式意图）。
enum FileFilter {
    // 源码 / 构建 / 样式 / 工程配置类扩展名 —— 改名会破坏代码或工程
    static let codeExt: Set<String> = [
        "py", "pyc", "pyi", "pyx", "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte",
        "swift", "go", "rs", "java", "kt", "kts", "scala", "groovy",
        "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm",
        "rb", "php", "pl", "pm", "lua", "r", "jl", "dart", "ex", "exs", "erl", "hs", "clj", "elm",
        "sh", "bash", "zsh", "fish", "bat", "cmd", "ps1",
        "sql", "graphql", "gql", "proto", "xml", "xsd",
        "css", "scss", "sass", "less", "styl",
        "toml", "lock", "gradle", "cmake", "mk", "xcconfig", "podspec", "gemspec", "bazel", "bzl", "gyp", "gypi"
    ]
    // 开发 / 依赖 / 构建产物目录 —— 路径里出现任一段即跳过其下所有文件
    static let devDirs: Set<String> = [
        "node_modules", ".git", ".svn", ".hg", "venv", ".venv", "env", ".env", "virtualenv",
        "site-packages", "__pycache__", ".build", "build", "dist", "target", ".next", ".nuxt", "out",
        "vendor", "Pods", "Carthage", "DerivedData", ".gradle", ".idea", ".vscode", "obj",
        ".tox", "coverage", ".pytest_cache", ".mypy_cache", ".cargo", ".dart_tool",
        "cmake-build-debug", "cmake-build-release", "bower_components", ".terraform"
    ]
    // 内容索引也不进入应用包/工程包内部；否则 Downloads 里放一个 .app 会展开成成千上万个无意义条目。
    static let indexPackageDirs: Set<String> = [
        "Applications", ".app", ".framework", ".xcodeproj", ".xcworkspace", ".playground", ".xcarchive"
    ]
    // 开发副本目录（git worktree 的惯用存放处）：里面是同一批源码的重复拷贝，成批增删会反复触发整树重扫。
    // 只影响内容索引；浏览和 AI 改名照旧，所以不并进 devDirs。
    static let indexCopyDirs: Set<String> = ["_worktrees"]
    // 一定是包的扩展名（访达里当文件的目录）：列表现在把它们当文件显示，但它们的名字是 App / 工程 / 资料库的身份，绝不让 AI 改。
    // 刻意不含 pages / numbers / key：新格式是单文件（zip），属于正常文档，仍可命名。
    static let packageExt: Set<String> = [
        "app", "framework", "bundle", "plugin", "xcodeproj", "xcworkspace", "xcarchive", "playground",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band",
        "sparsebundle", "kext", "dsym", "appex", "prefpane", "saver", "wdgt", "qlgenerator", "mdimporter"
    ]
    // 无扩展名的常见构建/工程文件名
    static let buildFiles: Set<String> = [
        "makefile", "dockerfile", "cmakelists.txt", "rakefile", "gemfile", "podfile",
        "brewfile", "procfile", "vagrantfile", "jenkinsfile", ".gitignore", ".dockerignore"
    ]

    static func shouldSkipForNaming(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") { return true }                                  // 点文件
        if codeExt.contains(url.pathExtension.lowercased()) { return true }      // 源码 / 配置扩展名
        if packageExt.contains(url.pathExtension.lowercased()) { return true }   // 包（常见扩展名的快路径）
        if (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { return true }   // 其余包（.rtfd、.pvm、.utm…）以系统判定为准
        if buildFiles.contains(name.lowercased()) { return true }               // 无扩展名构建文件
        if !devDirs.isDisjoint(with: Set(url.pathComponents)) { return true }   // 路径含开发目录段
        return false
    }

    /// 内容搜索与 AI 改名是两个不同安全边界：源码可以被搜索，但开发/依赖目录和应用包不展开索引。
    static func shouldSkipForIndexing(_ url: URL) -> Bool {
        let components = url.pathComponents
        if url.lastPathComponent.hasPrefix(".") { return true }
        if !devDirs.isDisjoint(with: Set(components)) { return true }
        if !indexCopyDirs.isDisjoint(with: Set(components)) { return true }
        if components.contains(where: { c in
            indexPackageDirs.contains(c) || indexPackageDirs.contains(where: { c.hasSuffix($0) })
        }) { return true }
        return false
    }
}
