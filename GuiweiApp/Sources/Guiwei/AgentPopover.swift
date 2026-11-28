import SwiftUI
import FilewiseCore

// 菜单栏下拉：后台盯梢的开关 + 待确认的命名方案，一眼确认。
struct AgentPopover: View {
    @State private var agent = WatchAgent.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "wand.and.stars").foregroundStyle(.purple)
                Text(L("后台盯梢")).font(.headline)
                Spacer()
                Toggle("", isOn: Binding(get: { agent.enabled }, set: { agent.enabled = $0 }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            Divider()
            Group {
                if !agent.enabled { disabled }
                else if agent.pending.isEmpty { idle }
                else { list }
            }
        }
        .frame(width: 370)
    }

    private var disabled: some View {
        VStack(spacing: 11) {
            Image(systemName: "eye.slash").font(.system(size: 30)).foregroundStyle(.tertiary)
            Text(L("放着不用管，它在后台盯着")).font(.callout).bold()
            Text(L("开启后，Filewise 盯着 Downloads、Desktop——文件一落地就在本地读内容、备好命名方案，你回头一眼确认即可。"))
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text(L("全本地 · 永不自动改名 · 永不删除")).font(.caption2).foregroundStyle(.tertiary)
            Button(L("开启盯梢")) { agent.enabled = true }.buttonStyle(.borderedProminent)
        }
        .padding(22).frame(maxWidth: .infinity)
    }

    private var idle: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 26)).foregroundStyle(.green)
            Text(L("正盯着 Downloads · Desktop")).font(.callout)
            Text(L("有新文件落地、且能认出，建议就出现在这里。")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(maxWidth: .infinity)
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("%lld 个待确认", agent.pending.count)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("全部采用")) { agent.acceptAll() }.controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(agent.pending) { row($0) }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            .frame(maxHeight: 360)
        }
    }

    private func row(_ it: WatchAgent.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").font(.caption2).foregroundStyle(.purple)
                Text(it.recognized).font(.caption).foregroundStyle(.purple).lineLimit(1)
            }
            HStack(spacing: 5) {
                Text(it.oldName).strikethrough().foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                Text(it.newName).fontWeight(.semibold)
            }
            .font(.caption).lineLimit(1).truncationMode(.middle)
            if let err = it.lastError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.red)
                    Text(err).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(L("忽略")) { agent.dismiss(it) }.controlSize(.small)
                Button(it.lastError == nil ? L("采用") : L("重试")) { agent.accept(it) }.controlSize(.small).buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
