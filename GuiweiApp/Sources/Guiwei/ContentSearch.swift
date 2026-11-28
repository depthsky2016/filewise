import SwiftUI
import AppKit
import FilewiseCore

// 「文件内容」范围的说明页（本地内容索引没开启时，窗格里显示它而不是结果列表）。
// 旧的模态搜索窗（⇧⌘F 弹出的 sheet）已并入统一搜索：⇧⌘F 直接把窗格切到「文件内容」范围，结果和别的范围一样在窗格里显示。
struct ContentIndexOffView: View {
    @State private var index = ContentIndex.shared

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 42))
                .foregroundStyle(.tertiary)
            Text(L("本地内容索引尚未开启")).font(.headline)
            Text(L("开启后，Filewise 会在本机抽取文件内容并建立索引。\n文件内容、文件名和路径都不会上传。"))
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("会建立索引的文件夹")).font(.caption).foregroundStyle(.secondary)
                if index.roots.isEmpty {
                    Text(L("（还没有选定文件夹，在设置里添加）")).font(.caption).foregroundStyle(.tertiary)
                } else {
                    ForEach(index.roots, id: \.path) { root in
                        Label((root.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                            .font(.caption).foregroundStyle(.secondary)
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
            .padding(.vertical, 4)
            SettingsLink {
                Label(L("打开设置并开启"), systemImage: "gearshape")
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
