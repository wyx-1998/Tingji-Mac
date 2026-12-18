import AppKit

// 只在当前登录用户账号内安装。安装器不控制正在运行的伢记，不接触录音权限。
private let fileManager = FileManager.default
private let account = fileManager.homeDirectoryForCurrentUser
private let support = account.appendingPathComponent("Library/Application Support/YajiMeeting")

private struct Failure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

private func run(_ tool: String, _ args: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    process.environment = ["HOME": account.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "TMPDIR": fileManager.temporaryDirectory.path, "LC_CTYPE": "UTF-8"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else {
        throw Failure(reason: output.isEmpty ? "安装失败，请检查磁盘空间和目录权限。" : String(output.suffix(700)))
    }
    return output
}

private func install() throws -> URL {
    guard let archive = Bundle.main.url(forResource: "payload", withExtension: "zip") else {
        throw Failure(reason: "安装包不完整，请重新下载安装包。")
    }
    _ = try run("/usr/bin/codesign", ["--verify", "--strict", Bundle.main.bundlePath])
    let temp = support.appendingPathComponent(".install-" + UUID().uuidString)
    try fileManager.createDirectory(at: temp, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
    defer { try? fileManager.removeItem(at: temp) }
    _ = try run("/usr/bin/ditto", ["-x", "-k", archive.path, temp.path])
    let python = temp.appendingPathComponent("runtime/python/bin/python3.11").path
    let output = try run(python, ["-I", "-B", temp.appendingPathComponent("install.py").path, "--bundle"])
    let app = URL(fileURLWithPath: output)
    guard app.lastPathComponent == "伢记.app", fileManager.fileExists(atPath: app.path) else {
        throw Failure(reason: "无法确认安装结果，请检查应用程序目录。")
    }
    return app
}

private func alert(_ title: String, _ body: String, _ button: String, _ cancel: String? = nil) -> Bool {
    let box = NSAlert()
    box.messageText = title
    box.informativeText = body
    box.addButton(withTitle: button)
    if let cancel { box.addButton(withTitle: cancel) }
    return box.runModal() == .alertFirstButtonReturn
}

private let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)

if !NSRunningApplication.runningApplications(withBundleIdentifier: "local.yaji.meeting").isEmpty {
    _ = alert("伢记正在运行", "请在会议保存和整理完成后，从伢记菜单退出并停止后台服务，再打开安装器。", "知道了")
    exit(0)
}

guard alert("安装伢记", """
应用、转写服务和音频工具将安装到当前 Mac。升级会保留会议、模型和配置。

首次安装将生成本机签名证书。私钥留在当前用户的登录钥匙串，系统会请你确认代码签名信任。升级时沿用已有身份。首次使用或从临时签名切换时，请按系统提示允许麦克风和系统录音。
""", "同意并安装", "取消") else { exit(0) }

private let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 415, height: 108),
                             styleMask: [.titled], backing: .buffered, defer: false)
panel.title = "正在安装伢记"
panel.center()
private let bar = NSProgressIndicator(frame: NSRect(x: 24, y: 26, width: 367, height: 14))
bar.isIndeterminate = true
bar.startAnimation(nil)
panel.contentView?.addSubview(bar)
private let label = NSTextField(labelWithString: "正在检查运行环境和签名，请留意系统授权提示。")
label.frame = NSRect(x: 24, y: 57, width: 370, height: 22)
panel.contentView?.addSubview(label)
panel.makeKeyAndOrderFront(nil)
DispatchQueue.global(qos: .userInitiated).async {
    let result = Result { try install() }
    DispatchQueue.main.async {
        panel.orderOut(nil)
        NSApp.activate(ignoringOtherApps: true)
        switch result {
        case .success(let url):
            if alert("伢记已安装", "首次转写时需要联网下载语音模型。", "打开伢记", "稍后") {
                NSWorkspace.shared.open(url)
            }
        case .failure(let error):
            _ = alert("未完成安装", error.localizedDescription, "关闭")
        }
        NSApp.terminate(nil)
    }
}
app.run()
