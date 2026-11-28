// 入口。第一行必须是权限探针处理：被 PermissionCheck.live 自执行出来的子进程（--permission-probe <kind>）
// 在这里打印 1/0 就退出，不起 SwiftUI / NSApplication（见 Permissions/PermissionGuide.swift）。
PermissionGuide.handleProbeIfNeeded()
GuiweiApp.main()
