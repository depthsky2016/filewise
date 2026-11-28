import SwiftUI
import AppKit
import FilewiseCore

struct AICollaborationSettings: View {
    @State private var collaboration = CollaborationStore.shared
    @State private var copied = ""
    private let command = "/Applications/Filewise.app/Contents/Resources/filewise-mcp"
    private var config: String { "{\n  \"mcpServers\": {\n    \"filewise\": { \"command\": \"\(command)\" }\n  }\n}" }
    private var brief: String { L("你正在通过 Filewise 与用户协作管理本地文件。先调用 filewise_list_workspaces，只在用户授权的工作区内工作。用 directory_context、find_files 和 file_info 读取元数据；不要默认读取正文或扫描工作区外路径。对移动、改名、建目录只能调用 filewise_create_plan：向用户解释计划与影响，并等待明确确认。不要用 shell 的 mv、rm 或直接修改 Filewise 数据。Filewise 原则：范围受限、计划先行、用户可见、可回退。") }
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    Label(L("让 AI 成为有边界的文件协作者"), systemImage: "person.2.badge.gearshape").font(.title3.weight(.semibold))
                    Text(L("Filewise 不是把全盘文件交给 AI，而是提供统一协作边界：AI 先知道可访问范围，再理解目录，最后提交可解释的计划。用户始终掌握批准与回退。"))
                        .foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }
            Section(L("授权范围")) {
                HStack { Text(L("已授权 %lld 个工作区", collaboration.workspaces.count)).foregroundStyle(.secondary); Spacer(); Button(L("添加工作区…")) { collaboration.addFromPicker() }; Button(L("刷新")) { collaboration.refresh() }.controlSize(.small) }
                if collaboration.workspaces.isEmpty { Label(L("先授权一个工作文件夹，外部 AI 才能开始协作。"), systemImage: "lock.fill").font(.caption).foregroundStyle(.orange) }
                ForEach(collaboration.workspaces, id: \.id) { workspace in
                    HStack { Label(workspace.name, systemImage: "folder.badge.person.crop").help(workspace.path); Spacer(); Button(L("移除")) { collaboration.remove(workspace) }.buttonStyle(.borderless).foregroundStyle(.red) }
                }
                Text(L("只允许这些文件夹及其子目录；不默认扫描全盘，不上传文件内容。")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("AI 可调用的能力")) {
                item(L("了解范围"), L("列出授权工作区，读取目录和文件元数据；不读取正文。"), "lock.shield")
                item(L("定位文件"), L("按文件名在授权工作区查找，自动跳过开发缓存。"), "magnifyingglass")
                item(L("生成计划"), L("为移动、改名、建目录创建计划；计划本身不会改动文件。"), "list.clipboard")
                item(L("理解历史"), L("读取 Filewise 已记录的事务，解释此前的改变。"), "clock.arrow.circlepath")
            }
            Section(L("接入外部 AI")) {
                Text(L("支持 MCP 的 AI 软件可通过本机 stdio 接入；不需开放端口、登录云端或授予全盘权限。")).font(.caption).foregroundStyle(.secondary)
                Text(config).font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                HStack { Button(L("复制 MCP 配置")) { copy(config, L("已复制 MCP 配置")) }; Button(L("复制协作说明")) { copy(brief, L("已复制协作说明")) }; if !copied.isEmpty { Text(copied).font(.caption).foregroundStyle(.green) } }
                Text(L("当前 MCP 开放：工作区、目录上下文、文件名查找、文件元数据、创建计划和事务历史。写入执行与正文读取保持关闭。")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("协作流程")) {
                Label(L("1. 用户授权工作区"), systemImage: "1.circle.fill")
                Label(L("2. AI 读取受限目录上下文"), systemImage: "2.circle.fill")
                Label(L("3. AI 提交计划，用户审阅后决定执行"), systemImage: "3.circle.fill")
            }
        }.formStyle(.grouped).padding().onAppear { collaboration.refresh() }
    }
    @ViewBuilder private func item(_ title: String, _ detail: String, _ icon: String) -> some View { Label { VStack(alignment: .leading, spacing: 2) { Text(title); Text(detail).font(.caption).foregroundStyle(.secondary) } } icon: { Image(systemName: icon).foregroundStyle(.tint) } }
    private func copy(_ value: String, _ label: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string); copied = label }
}
