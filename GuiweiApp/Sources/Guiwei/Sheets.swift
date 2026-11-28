import SwiftUI
import FilewiseCore

// ⇧⌘G：和地址栏共用同一套路径解析与补全（PathInput / PathEntryModel）。
// 路径不存在时弹窗保持打开、就地提示；输入的是文件路径则进入父文件夹并选中它。
struct GoToSheet: View {
    @Environment(BrowserState.self) private var s
    var body: some View { GoToContent(base: s.current, showHidden: s.showHidden) }
}

private struct GoToContent: View {
    @Environment(BrowserState.self) private var s
    @State private var model: PathEntryModel
    init(base: URL, showHidden: Bool) {
        _model = State(initialValue: PathEntryModel(text: "", base: base, showHidden: showHidden))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("前往文件夹")).font(.headline)
            PathEntryView(model: model, placeholder: L("/Users/… 或 ~/Downloads"),
                          onGo: { r in s.goTo(r); s.showGoTo = false },
                          onCancel: { s.showGoTo = false })
                .frame(width: 380)
            HStack {
                Spacer()
                Button(L("取消")) { s.showGoTo = false }
                Button(L("前往")) { go() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
    private func go() {
        switch model.commit() {
        case .empty: s.showGoTo = false
        case .notFound: break
        case let r: s.goTo(r); s.showGoTo = false
        }
    }
}

struct ConnectServerSheet: View {
    @Environment(BrowserState.self) private var s
    @State private var addr = ""
    @State private var user = ""
    @State private var password = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("连接服务器")).font(.headline)
            Text(L("SMB / AFP / NFS / FTP / WebDAV 都由 macOS 原生挂载——密码走系统钥匙串，Filewise 不经手。挂上后直接在这里整理。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(width: 400)
            HStack(spacing: 6) {
                ForEach(["smb://", "afp://", "https://", "ftp://", "nfs://", "sftp://"], id: \.self) { p in
                    Button(String(p.dropLast(3))) { if !addr.contains("://") { addr = p + addr } else { addr = p + addr.components(separatedBy: "://").last! } }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
            TextField(L("smb://192.168.1.2/共享  或  https://dav.jianguoyun.com/dav/"), text: $addr)
                .textFieldStyle(.roundedBorder).frame(width: 400).onSubmit { connect() }
            TextField(L("用户名（可选）"), text: $user)
                .textFieldStyle(.roundedBorder).frame(width: 400)
            SecureField(L("密码"), text: $password)
                .textFieldStyle(.roundedBorder).frame(width: 400)
            if !s.recentServers.isEmpty {
                Text(L("最近")).font(.caption).foregroundStyle(.secondary)
                ForEach(s.recentServers.prefix(5), id: \.self) { r in
                    Button { addr = r } label: {
                        HStack(spacing: 6) { Image(systemName: "clock").font(.caption2); Text(r).lineLimit(1).truncationMode(.middle) }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button(L("取消")) { s.showConnectServer = false }
                Button(L("连接")) { connect() }.keyboardShortcut(.defaultAction).disabled(addr.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
    private func connect() {
        s.connectToServer(addr, user: user.isEmpty ? nil : user, password: password.isEmpty ? nil : password)
        s.showConnectServer = false
    }
}

struct BatchRenameSheet: View {
    @Environment(BrowserState.self) private var s
    @State private var find = ""
    @State private var replace = ""
    @State private var prefix = ""
    @State private var addSeq = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("批量改名规则")).font(.headline)
            Text(L("对当前文件夹的文件生成建议，应用前可逐个编辑/取消。")).font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow { Text(L("查找")).frame(width: 60, alignment: .trailing); TextField(L("要替换的文字"), text: $find).textFieldStyle(.roundedBorder) }
                GridRow { Text(L("替换为")).frame(width: 60, alignment: .trailing); TextField(L("替换成"), text: $replace).textFieldStyle(.roundedBorder) }
                GridRow { Text(L("前缀")).frame(width: 60, alignment: .trailing); TextField(L("加在最前"), text: $prefix).textFieldStyle(.roundedBorder) }
                GridRow { Text(""); Toggle(L("追加序号 _001 _002"), isOn: $addSeq) }
            }.frame(width: 360)
            HStack {
                Spacer()
                Button(L("取消")) { s.showBatchRename = false }
                Button(L("生成建议")) {
                    s.applyBatchRule(find: find, replace: replace, prefix: prefix, addSeq: addSeq)
                    s.showBatchRename = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}
