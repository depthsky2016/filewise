import SwiftUI
import AppKit
import FilewiseCore

// 同名冲突窗口：逐个冲突对比源与目标（名称 / 大小 / 修改日期 / 较新较旧），选替换 / 跳过 / 保留两者 /
// 合并（仅文件夹对文件夹）/ 停止，可「应用到全部」。键盘全程可完成：Esc = 跳过，Return = 保留两者（QSpace 同款）——
// 两个默认键都落在不丢数据的选项上，按错了也只是多一份或少拷一份，「替换」必须明确点。
struct FileConflictSheet: View {
    @Environment(BrowserState.self) private var s
    let request: ConflictRequest
    @State private var applyAll = false

    var body: some View {
        let c = request.current
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("「%@」已存在", c.destination.lastPathComponent)).font(.headline).lineLimit(2)
                    Text(L("目标文件夹里已经有同名的项目，要怎么处理？")).font(.callout).foregroundStyle(.secondary)
                    if request.conflicts.count > 1 {
                        Text(L("第 %lld 个，共 %lld 个冲突", Int64(request.index + 1), Int64(request.conflicts.count)))
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }

            VStack(spacing: 8) {
                side(title: L("要放入的"), url: c.source, isDir: c.sourceIsDir, size: c.sourceSize, date: c.sourceDate, badge: ageText(c.sourceAge))
                side(title: L("已有的"), url: c.destination, isDir: c.destinationIsDir, size: c.destinationSize, date: c.destinationDate, badge: nil)
            }

            if c.destinationIsDir {
                Text(c.canMerge ? L("替换会把原有的文件夹整个移到废纸篓；合并会把两边的内容放在一起，同名文件保留两者。")
                                : L("替换会把原有的文件夹整个移到废纸篓。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if request.remaining > 0 {
                Toggle(L("应用到全部（还有 %lld 个冲突）", Int64(request.remaining)), isOn: $applyAll)
            }

            HStack(spacing: 8) {
                Button(L("停止")) { request.stop(); s.conflictRequest = nil }
                    .help(L("整次操作都不做"))
                Spacer()
                Button(L("替换")) { choose(.replace) }
                if c.canMerge { Button(L("合并")) { choose(.merge) } }
                Button(L("跳过")) { choose(.skip) }.keyboardShortcut(.cancelAction)
                Button(L("保留两者")) { choose(.keepBoth) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear { request.presented = true }   // 真的弹出来了：askConflicts 的兜底超时不再生效
        // 窗口以任何方式关掉（含所在窗口被关）都等于「停止」；已经问完时 stop() 是空操作。
        // 同时清掉请求，排在后面的冲突请求才能接着弹出来。
        .onDisappear {
            request.stop()
            if s.conflictRequest === request { s.conflictRequest = nil }
        }
    }

    private func choose(_ choice: ConflictChoice) {
        if request.choose(choice, applyToAll: applyAll) { s.conflictRequest = nil }
    }

    private func ageText(_ age: FileConflict.Age) -> String {
        switch age {
        case .newer: return L("较新")
        case .older: return L("较旧")
        case .same: return L("日期相同")
        }
    }

    private func side(title: String, url: URL, isDir: Bool, size: Int64, date: Date?, badge: String?) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: s.icon(url, isDir: isDir)).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    if let badge {
                        Text(badge).font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                }
                Text(url.lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
                Text(detail(isDir: isDir, size: size, date: date)).font(.caption).foregroundStyle(.secondary)
                Text(url.deletingLastPathComponent().path).font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func detail(isDir: Bool, size: Int64, date: Date?) -> String {
        let sizeText = isDir ? L("文件夹") : (size > 0 ? sizeStr(size) : L("零字节"))
        guard let date, !dateStr(date).isEmpty else { return sizeText }
        return L("%@ · 修改于 %@", sizeText, dateStr(date))
    }
}
