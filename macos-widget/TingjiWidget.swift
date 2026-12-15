import Cocoa
import SwiftUI
import Combine
import WebKit

// MARK: - Service Controller

struct SpawnError: Error {
    let message: String
}

enum ServiceState: Equatable {
    case stopped
    case starting
    case running(pid: Int32)
    case stopping
    case error(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .starting, .stopping: return true
        default: return false
        }
    }
}

struct ServerEndpoint {
    let scheme: String
    let host: String
    let port: Int

    var openHost: String {
        (host == "0.0.0.0" || host == "::" || host.isEmpty) ? "localhost" : host
    }

    var baseURL: URL {
        URL(string: "\(scheme)://\(openHost):\(port)")!
    }

    var liveURL: URL {
        URL(string: "\(scheme)://\(openHost):\(port)/live")!
    }
}

@MainActor
final class TingjiServiceManager: ObservableObject {
    @Published var state: ServiceState = .stopped
    @Published var endpoint: ServerEndpoint = ServerEndpoint(scheme: "http", host: "0.0.0.0", port: 8000)
    @Published var lastMessage: String?

    let projectDir: String
    private var pollTimer: Timer?
    private let fileManager = FileManager.default

    init(projectDir: String) {
        self.projectDir = projectDir
        self.endpoint = Self.readEndpoint(projectDir: projectDir)
        refreshStatus()
        startPolling()
    }

    private var pidFileURL: URL {
        URL(fileURLWithPath: projectDir).appendingPathComponent("logs/tingji.pid")
    }

    private var logFileURL: URL {
        URL(fileURLWithPath: projectDir).appendingPathComponent("logs/tingji.out")
    }

    private var venvUvicornPath: String {
        URL(fileURLWithPath: projectDir).appendingPathComponent(".venv/bin/uvicorn").path
    }

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatus()
            }
        }
    }

    func refreshStatus() {
        if state.isBusy { return }
        endpoint = Self.readEndpoint(projectDir: projectDir)

        if let pid = readRunningPid() {
            state = .running(pid: pid)
            lastMessage = nil
            return
        }

        let port = endpoint.port
        Task { [weak self] in
            let externalPid = await Task.detached {
                Self.findListeningTingjiPid(port: port)
            }.value
            guard let self = self, !self.state.isBusy else { return }
            if let pid = externalPid {
                self.state = .running(pid: pid)
                self.lastMessage = nil
            } else {
                if case .error = self.state {
                    // 保留错误提示直到下次操作
                } else {
                    self.state = .stopped
                }
            }
        }
    }

    func toggleService() {
        guard !state.isBusy else { return }
        if state.isRunning {
            stopService()
        } else {
            startService()
        }
    }

    func startService(onReady: (@MainActor () -> Void)? = nil) {
        guard !state.isBusy else { return }
        endpoint = Self.readEndpoint(projectDir: projectDir)

        if let pid = readRunningPid() {
            state = .running(pid: pid)
            onReady?()
            return
        }

        state = .starting
        lastMessage = nil

        let projectDir = self.projectDir
        let uvicornPath = self.venvUvicornPath
        let pidURL = self.pidFileURL
        let logURL = self.logFileURL
        let currentEndpoint = self.endpoint

        Task { [weak self] in
            let result = await Task.detached {
                Self.spawnUvicorn(
                    projectDir: projectDir,
                    uvicornPath: uvicornPath,
                    pidURL: pidURL,
                    logURL: logURL,
                    endpoint: currentEndpoint
                )
            }.value

            switch result {
            case .failure(let err):
                self?.state = .error(err.message)
                self?.lastMessage = err.message
            case .success(let pid):
                let (alive, ready, tail) = await Task.detached { () -> (Bool, Bool, String?) in
                    var isReady = false
                    for _ in 0..<30 {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        if kill(pid, 0) != 0 {
                            break
                        }
                        if await Self.checkPortReady(port: currentEndpoint.port) {
                            isReady = true
                            break
                        }
                    }
                    let stillAlive = (kill(pid, 0) == 0)
                    if stillAlive {
                        return (true, isReady, nil)
                    } else {
                        let lastLine = Self.readLastLogLine(logURL: logURL) ?? "启动后异常退出，请查看日志"
                        try? FileManager.default.removeItem(at: pidURL)
                        return (false, false, lastLine)
                    }
                }.value

                guard let self = self else { return }
                if alive {
                    self.state = .running(pid: pid)
                    self.lastMessage = ready ? nil : "进程已启动，端口初始化中"
                    onReady?()
                } else {
                    let msg = tail ?? "启动失败"
                    self.state = .error(msg)
                    self.lastMessage = msg
                }
            }
        }
    }

    func stopService(completion: (() -> Void)? = nil) {
        guard !state.isBusy else {
            completion?()
            return
        }

        let knownPid: Int32? = {
            if case .running(let p) = state { return p }
            return readRunningPid()
        }()

        state = .stopping
        lastMessage = nil

        let pidURL = self.pidFileURL
        let port = self.endpoint.port

        Task { [weak self] in
            await Task.detached {
                var pidsToKill: Set<Int32> = []
                if let p = knownPid { pidsToKill.insert(p) }
                if let filePid = Self.readPidFile(pidURL: pidURL) { pidsToKill.insert(filePid) }
                if let listenPid = Self.findListeningTingjiPid(port: port) { pidsToKill.insert(listenPid) }

                for pid in pidsToKill where pid > 1 {
                    kill(pid, SIGTERM)
                }

                for _ in 0..<15 {
                    let anyAlive = pidsToKill.contains { $0 > 1 && kill($0, 0) == 0 }
                    if !anyAlive { break }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }

                for pid in pidsToKill where pid > 1 && kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }

                try? FileManager.default.removeItem(at: pidURL)
            }.value

            self?.state = .stopped
            self?.lastMessage = nil
            completion?()
        }
    }

    func openInExternalBrowser(_ url: URL) {
        if state.isRunning {
            NSWorkspace.shared.open(url)
        } else {
            startService {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func openLogFile() {
        if !fileManager.fileExists(atPath: logFileURL.path) {
            try? fileManager.createDirectory(at: logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fileManager.createFile(atPath: logFileURL.path, contents: Data())
        }
        NSWorkspace.shared.open(logFileURL)
    }

    func openProjectFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: projectDir))
    }

    // MARK: - Helpers

    private func readRunningPid() -> Int32? {
        guard let pid = Self.readPidFile(pidURL: pidFileURL) else { return nil }
        if pid > 1 && kill(pid, 0) == 0 {
            return pid
        }
        return nil
    }

    nonisolated private static func readPidFile(pidURL: URL) -> Int32? {
        guard let text = try? String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int32(text),
              pid > 1 else {
            return nil
        }
        return pid
    }

    nonisolated private static func readLastLogLine(logURL: URL) -> String? {
        guard let content = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let lines = content
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last
    }

    nonisolated private static func readEndpoint(projectDir: String) -> ServerEndpoint {
        let configURL = URL(fileURLWithPath: projectDir).appendingPathComponent("config.yaml")
        guard let content = try? String(contentsOf: configURL, encoding: .utf8) else {
            return ServerEndpoint(scheme: "http", host: "0.0.0.0", port: 8000)
        }

        var inServer = false
        var inSSL = false
        var host = "0.0.0.0"
        var port = 8000
        var sslEnabled = false

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.components(separatedBy: "#").first ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            let indent = line.prefix { $0 == " " }.count
            if indent == 0 {
                inServer = (trimmed == "server:")
                inSSL = false
                continue
            }
            guard inServer else { continue }

            if indent == 2 {
                inSSL = (trimmed == "ssl:")
                if trimmed.hasPrefix("host:") {
                    host = trimmed.replacingOccurrences(of: "host:", with: "")
                        .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
                } else if trimmed.hasPrefix("port:") {
                    let pStr = trimmed.replacingOccurrences(of: "port:", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if let p = Int(pStr) { port = p }
                }
            } else if indent >= 4 && inSSL {
                if trimmed.hasPrefix("enabled:") {
                    let val = trimmed.replacingOccurrences(of: "enabled:", with: "")
                        .trimmingCharacters(in: .whitespaces).lowercased()
                    sslEnabled = (val == "true" || val == "yes" || val == "1")
                }
            }
        }

        return ServerEndpoint(scheme: sslEnabled ? "https" : "http", host: host, port: port)
    }

    nonisolated private static func spawnUvicorn(
        projectDir: String,
        uvicornPath: String,
        pidURL: URL,
        logURL: URL,
        endpoint: ServerEndpoint
    ) -> Result<Int32, SpawnError> {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: uvicornPath) else {
            return .failure(SpawnError(message: "未找到 .venv 环境，请先在项目目录执行 ./run.sh"))
        }

        let configURL = URL(fileURLWithPath: projectDir).appendingPathComponent("config.yaml")
        let exampleURL = URL(fileURLWithPath: projectDir).appendingPathComponent("config.yaml.example")
        if !fm.fileExists(atPath: configURL.path), fm.fileExists(atPath: exampleURL.path) {
            try? fm.copyItem(at: exampleURL, to: configURL)
        }

        let logsDir = logURL.deletingLastPathComponent()
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: Data())
        }

        var sslArgs = ""
        if endpoint.scheme == "https" {
            let certPath = URL(fileURLWithPath: projectDir).appendingPathComponent("certs/cert.pem").path
            let keyPath = URL(fileURLWithPath: projectDir).appendingPathComponent("certs/key.pem").path
            if fm.fileExists(atPath: certPath) && fm.fileExists(atPath: keyPath) {
                sslArgs = " --ssl-keyfile \"\(keyPath)\" --ssl-certfile \"\(certPath)\""
            }
        }

        let home = NSHomeDirectory()
        let fullPath = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let escapedDir = projectDir.replacingOccurrences(of: "\"", with: "\\\"")
        let cmd = """
        export PATH="\(fullPath):$PATH"
        cd "\(escapedDir)" || exit 1
        if [ -f .env ]; then set -a; source .env; set +a; fi
        nohup .venv/bin/uvicorn app.main:app --host "\(endpoint.host)" --port \(endpoint.port) --workers 1\(sslArgs) >> logs/tingji.out 2>&1 < /dev/null &
        PID=$!
        echo "$PID" > logs/tingji.pid
        echo "$PID"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = ["-c", cmd]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if proc.terminationStatus == 0, let pidLine = output.components(separatedBy: .newlines).last, let pid = Int32(pidLine) {
                return .success(pid)
            }
            return .failure(SpawnError(message: output.isEmpty ? "启动失败" : output))
        } catch {
            return .failure(SpawnError(message: error.localizedDescription))
        }
    }

    nonisolated private static func checkPortReady(port: Int) async -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !out.isEmpty
        } catch {
            return false
        }
    }

    nonisolated private static func findListeningTingjiPid(port: Int) -> Int32? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let out = String(data: data, encoding: .utf8) ?? ""
            for line in out.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if let pid = Int32(t), pid > 1 {
                    if isTingjiProcess(pid: pid) {
                        return pid
                    }
                }
            }
        } catch {}
        return nil
    }

    nonisolated private static func isTingjiProcess(pid: Int32) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-p", "\(pid)", "-o", "command="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let out = String(data: data, encoding: .utf8) ?? ""
            return out.contains("uvicorn") && out.contains("app.main")
        } catch {
            return false
        }
    }
}

// MARK: - Embedded Native Main Window (WKWebView)

enum MainWindowMode {
    case companion  // 腾讯会议右侧伴生窄栏（396px 贴右 + 置顶）
    case full       // 会后宽屏双栏复盘（1220x820 居中）
}

@MainActor
final class TingjiMainWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    private let manager: TingjiServiceManager
    private var window: NSWindow?
    private var webView: WKWebView?
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var layoutMode: MainWindowMode = .full
    private var isPinned: Bool = false
    private let audioCapturer = NativeAudioCapturer()

    init(manager: TingjiServiceManager) {
        self.manager = manager
        super.init()
    }

    func open(url: URL, mode: MainWindowMode? = nil) {
        let isFirstOpen = (window == nil)
        let win = ensureWindow()
        if let targetMode = mode {
            applyLayoutMode(targetMode, animated: !isFirstOpen)
        }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        if manager.state.isRunning {
            load(url: url)
        } else {
            showStartingPlaceholder()
            manager.startService { [weak self] in
                self?.load(url: url)
            }
        }
    }

    func applyLayoutMode(_ mode: MainWindowMode, animated: Bool = true) {
        layoutMode = mode
        guard let win = window else { return }
        let screen = win.screen ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetFrame: NSRect
        switch mode {
        case .companion:
            let w: CGFloat = 396
            let pad: CGFloat = 12
            let h = max(560, vf.height - pad * 2)
            targetFrame = NSRect(x: vf.maxX - w - pad, y: vf.minY + pad, width: w, height: h)
            isPinned = true
            win.title = "听记 · 会议伴生"
        case .full:
            let w = min(1220, vf.width - 48)
            let h = min(820, vf.height - 48)
            targetFrame = NSRect(
                x: vf.midX - w / 2,
                y: vf.midY - h / 2,
                width: w,
                height: h
            )
            isPinned = false
            win.title = "听记 Tingji（本机离线）"
        }

        win.level = isPinned ? .floating : .normal
        win.setFrame(targetFrame, display: true, animate: animated)
        refreshToolbarButtons()
    }

    func toggleLayoutMode() {
        applyLayoutMode(layoutMode == .companion ? .full : .companion, animated: true)
    }

    func togglePin() {
        isPinned.toggle()
        window?.level = isPinned ? .floating : .normal
        refreshToolbarButtons()
    }

    private func refreshToolbarButtons() {
        guard let items = window?.toolbar?.items else { return }
        for item in items {
            if item.itemIdentifier == Self.modeID {
                let isComp = (layoutMode == .companion)
                item.label = isComp ? "宽屏复盘" : "伴生窄栏"
                item.toolTip = isComp ? "展开为宽屏双栏复盘模式" : "收窄贴到右侧，与腾讯会议并排同屏看"
                item.image = NSImage(
                    systemSymbolName: isComp ? "arrow.up.left.and.arrow.down.right" : "sidebar.right",
                    accessibilityDescription: item.label
                )
            } else if item.itemIdentifier == Self.pinID {
                item.label = isPinned ? "取消置顶" : "窗口置顶"
                item.toolTip = isPinned ? "已置顶（不会被腾讯会议遮挡），点击取消" : "置顶窗口，方便与腾讯会议同屏查看"
                item.image = NSImage(
                    systemSymbolName: isPinned ? "pin.fill" : "pin",
                    accessibilityDescription: item.label
                )
            }
        }
    }

    func reload() {
        webView?.reload()
    }

    func closeIfOpen() {
        audioCapturer.stop()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        audioCapturer.stop()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }

        let rect = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "听记 Tingji（本机离线）"
        win.minSize = NSSize(width: 360, height: 520)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.collectionBehavior = [.fullScreenAuxiliary]
        win.center()

        // 顶部原生轻量导航工具栏
        let toolbar = NSToolbar(identifier: "TingjiMainToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        win.toolbar = toolbar
        win.toolbarStyle = .unified

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        config.mediaTypesRequiringUserActionForPlayback = []
        let userContent = WKUserContentController()
        userContent.add(self, name: "tingjiAudio")
        let bridgeScript = WKUserScript(
            source: "window.__tingjiNativeAudio = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        userContent.addUserScript(bridgeScript)
        config.userContentController = userContent

        let wv = WKWebView(frame: win.contentView?.bounds ?? rect, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        win.contentView = wv

        self.window = win
        self.webView = wv
        return win
    }

    private func load(url: URL) {
        webView?.load(URLRequest(url: url))
    }

    private func showStartingPlaceholder() {
        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head>
          <meta charset="utf-8" />
          <style>
            :root { color-scheme: light dark; }
            body {
              margin: 0; height: 100vh; display: flex; flex-direction: column;
              align-items: center; justify-content: center; gap: 14px;
              font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif;
              background: transparent; color: #555;
            }
            @media (prefers-color-scheme: dark) { body { color: #ccc; } }
            .spinner {
              width: 30px; height: 30px; border-radius: 50%;
              border: 3px solid rgba(40, 130, 245, 0.22);
              border-top-color: #2882f5;
              animation: spin 0.85s linear infinite;
            }
            @keyframes spin { to { transform: rotate(360deg); } }
            .title { font-size: 15px; font-weight: 600; }
            .sub { font-size: 12.5px; opacity: 0.7; }
          </style>
        </head>
        <body>
          <div class="spinner"></div>
          <div class="title">正在启动本机听记服务…</div>
          <div class="sub">全程本地运行，不依赖在线网站</div>
        </body>
        </html>
        """
        webView?.loadHTMLString(html, baseURL: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        if let url = navigationAction.request.url,
           let host = url.host,
           host != "localhost" && host != "127.0.0.1" && host != manager.endpoint.openHost && url.scheme?.hasPrefix("http") == true {
            // 外部链接交由系统浏览器打开
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    // MARK: - WKScriptMessageHandler (原生双路系统内录桥接)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "tingjiAudio",
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        if action == "start" {
            let modeStr = (body["mode"] as? String) ?? "both"
            let mode = CaptureMode(rawValue: modeStr) ?? .both
            audioCapturer.start(
                mode: mode,
                onChunk: { [weak self] data, sysPeak, micPeak in
                    let b64 = data.base64EncodedString()
                    let sp = String(format: "%.3f", sysPeak)
                    let mp = String(format: "%.3f", micPeak)
                    DispatchQueue.main.async {
                        self?.webView?.evaluateJavaScript(
                            "window.__onNativeAudioChunk && window.__onNativeAudioChunk('\(b64)', \(sp), \(mp));",
                            completionHandler: nil
                        )
                    }
                },
                onError: { [weak self] errMsg, needsPerm in
                    let escaped = errMsg
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "'", with: "\\'")
                        .replacingOccurrences(of: "\n", with: " ")
                    DispatchQueue.main.async {
                        self?.webView?.evaluateJavaScript(
                            "window.__onNativeAudioError && window.__onNativeAudioError('\(escaped)', \(needsPerm ? "true" : "false"));",
                            completionHandler: nil
                        )
                    }
                },
                onStarted: { [weak self] in
                    DispatchQueue.main.async {
                        self?.webView?.evaluateJavaScript(
                            "window.__onNativeAudioStarted && window.__onNativeAudioStarted('\(mode.rawValue)');",
                            completionHandler: nil
                        )
                    }
                }
            )
        } else if action == "stop" {
            audioCapturer.stop()
        } else if action == "openScreenPermission" {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if let httpResponse = navigationResponse.response as? HTTPURLResponse,
           let disp = httpResponse.value(forHTTPHeaderField: "Content-Disposition"),
           disp.lowercased().contains("attachment") {
            decisionHandler(.download)
            return
        }
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // 离开 /live 页面时自动停止原生采集，防止空转
        if let path = webView.url?.path, !path.hasPrefix("/live") {
            audioCapturer.stop()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head><meta charset="utf-8" /><style>
          :root { color-scheme: light dark; }
          body { margin: 0; height: 100vh; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 12px; font-family: -apple-system, sans-serif; color: #666; }
          @media (prefers-color-scheme: dark) { body { color: #ccc; } }
          .title { font-size: 16px; font-weight: 600; }
          .desc { font-size: 13px; opacity: 0.78; max-width: 420px; text-align: center; }
        </style></head>
        <body>
          <div class="title">本地听记服务未连接</div>
          <div class="desc">请先点击桌面挂件的「开启听记」，然后点左上角刷新按钮。</div>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    // MARK: - WKDownloadDelegate

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            if resp == .OK, let dest = panel.url {
                try? FileManager.default.removeItem(at: dest)
                self?.downloadDestinations[ObjectIdentifier(download)] = dest
                completionHandler(dest)
            } else {
                completionHandler(nil)
            }
        }

        if let win = window {
            panel.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            handleChoice(panel.runModal())
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        if let dest = downloadDestinations.removeValue(forKey: key) {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
    }

    // MARK: - WKUIDelegate (文件上传 / 麦克风授权 / 原生弹窗)

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.prompt = "选择音频"

        let finish: (NSApplication.ModalResponse) -> Void = { resp in
            completionHandler(resp == .OK ? panel.urls : nil)
        }

        if let win = window {
            panel.beginSheetModal(for: win, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        if origin.host == "localhost" || origin.host == "127.0.0.1" || origin.host == manager.endpoint.openHost {
            decisionHandler(.grant)
        } else {
            decisionHandler(.prompt)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = "听记提示"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let win = window {
            alert.beginSheetModal(for: win) { _ in completionHandler() }
        } else {
            alert.runModal()
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "请确认"
        alert.informativeText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let win = window {
            alert.beginSheetModal(for: win) { resp in
                completionHandler(resp == .alertFirstButtonReturn)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        if let win = window {
            alert.beginSheetModal(for: win) { resp in
                completionHandler(resp == .alertFirstButtonReturn ? input.stringValue : nil)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    // MARK: - Toolbar Actions

    @objc private func toolbarBack() { webView?.goBack() }
    @objc private func toolbarForward() { webView?.goForward() }
    @objc private func toolbarReload() { webView?.reload() }
    @objc private func toolbarHome() { open(url: manager.endpoint.baseURL) }
    @objc private func toolbarLive() { open(url: manager.endpoint.liveURL, mode: .companion) }
    @objc private func toolbarToggleMode() { toggleLayoutMode() }
    @objc private func toolbarTogglePin() { togglePin() }
}

extension TingjiMainWindowController: NSToolbarDelegate {
    private static let backID = NSToolbarItem.Identifier("back")
    private static let forwardID = NSToolbarItem.Identifier("forward")
    private static let reloadID = NSToolbarItem.Identifier("reload")
    private static let homeID = NSToolbarItem.Identifier("home")
    private static let liveID = NSToolbarItem.Identifier("live")
    private static let modeID = NSToolbarItem.Identifier("mode")
    private static let pinID = NSToolbarItem.Identifier("pin")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.backID, Self.forwardID, Self.reloadID, .flexibleSpace, Self.homeID, Self.liveID, Self.modeID, Self.pinID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.target = self
        switch itemIdentifier {
        case Self.backID:
            item.label = "返回"
            item.toolTip = "返回上一页"
            item.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "返回")
            item.action = #selector(toolbarBack)
        case Self.forwardID:
            item.label = "前进"
            item.toolTip = "前进下一页"
            item.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "前进")
            item.action = #selector(toolbarForward)
        case Self.reloadID:
            item.label = "刷新"
            item.toolTip = "刷新页面"
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新")
            item.action = #selector(toolbarReload)
        case Self.homeID:
            item.label = "会议列表"
            item.toolTip = "回到听记主页"
            item.image = NSImage(systemSymbolName: "house", accessibilityDescription: "主页")
            item.action = #selector(toolbarHome)
        case Self.liveID:
            item.label = "实时录音"
            item.toolTip = "贴右伴生窄栏开始实时录音"
            item.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "实时录音")
            item.action = #selector(toolbarLive)
        case Self.modeID:
            let isComp = (layoutMode == .companion)
            item.label = isComp ? "宽屏复盘" : "伴生窄栏"
            item.toolTip = isComp ? "展开为宽屏双栏复盘模式" : "收窄贴到右侧，与腾讯会议并排同屏看"
            item.image = NSImage(
                systemSymbolName: isComp ? "arrow.up.left.and.arrow.down.right" : "sidebar.right",
                accessibilityDescription: item.label
            )
            item.action = #selector(toolbarToggleMode)
        case Self.pinID:
            item.label = isPinned ? "取消置顶" : "窗口置顶"
            item.toolTip = isPinned ? "已置顶，点击取消" : "置顶窗口，方便与腾讯会议同屏查看"
            item.image = NSImage(
                systemSymbolName: isPinned ? "pin.fill" : "pin",
                accessibilityDescription: item.label
            )
            item.action = #selector(toolbarTogglePin)
        default:
            return nil
        }
        return item
    }
}

// MARK: - SwiftUI Widget View

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

struct WidgetCardView: View {
    @ObservedObject var manager: TingjiServiceManager
    var onOpenHome: () -> Void
    var onOpenLive: () -> Void
    var onHide: () -> Void

    private var statusColor: Color {
        switch manager.state {
        case .running: return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .starting, .stopping: return Color(red: 1.0, green: 0.62, blue: 0.04)
        case .error: return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .stopped: return Color.secondary.opacity(0.6)
        }
    }

    private var statusSubtitle: String {
        switch manager.state {
        case .running:
            return "本机运行中 · :\(manager.endpoint.port)"
        case .starting:
            return "正在启动服务…"
        case .stopping:
            return "正在关闭服务…"
        case .stopped:
            return "已停止 · 纯本地"
        case .error:
            return "启动异常，点击查看日志"
        }
    }

    private var actionButtonTitle: String {
        switch manager.state {
        case .running: return "关闭听记"
        case .starting: return "启动中…"
        case .stopping: return "关闭中…"
        case .stopped, .error: return "开启听记"
        }
    }

    var body: some View {
        ZStack {
            VisualEffectBackground(material: .popover, blendingMode: .behindWindow)

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(statusColor.opacity(0.22))
                            .frame(width: 24, height: 24)
                        Circle()
                            .fill(statusColor)
                            .frame(width: 9, height: 9)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text("听记 Tingji")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.primary)
                        Text(statusSubtitle)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .onTapGesture {
                                if case .error = manager.state {
                                    manager.openLogFile()
                                }
                            }
                    }

                    Spacer()

                    Button(action: onHide) {
                        Image(systemName: "minus")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 22, height: 22)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("收起到顶部菜单栏")
                }

                Button(action: { manager.toggleService() }) {
                    HStack(spacing: 7) {
                        if manager.state.isBusy {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: manager.state.isRunning ? "power" : "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(actionButtonTitle)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .foregroundColor(manager.state.isRunning ? .primary : .white)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                manager.state.isRunning
                                    ? Color.primary.opacity(0.10)
                                    : Color(red: 0.16, green: 0.52, blue: 0.96)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                manager.state.isRunning ? Color.primary.opacity(0.12) : Color.clear,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(manager.state.isBusy)

                HStack(spacing: 8) {
                    QuickActionButton(
                        title: "打开听记",
                        systemImage: "macwindow",
                        action: onOpenHome
                    )
                    QuickActionButton(
                        title: "实时录音",
                        systemImage: "waveform",
                        action: onOpenLive
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
        }
        .frame(width: 248, height: 138)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
        )
    }
}

struct QuickActionButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .foregroundColor(.primary.opacity(0.88))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.13 : 0.06))
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Floating Widget Panel

final class FloatingWidgetPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var manager: TingjiServiceManager!
    private var mainWindowController: TingjiMainWindowController!
    private var panel: FloatingWidgetPanel!
    private var statusItem: NSStatusItem!
    private var cancellables = Set<AnyCancellable>()

    private let posXKey = "tingji.widget.posX"
    private let posYKey = "tingji.widget.posY"
    private let alwaysOnTopKey = "tingji.widget.alwaysOnTop"

    private var alwaysOnTop: Bool {
        get {
            if UserDefaults.standard.object(forKey: alwaysOnTopKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: alwaysOnTopKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: alwaysOnTopKey)
            applyWindowLevel()
            rebuildMenu()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let projectDir = Bundle.main.object(forInfoDictionaryKey: "TingjiProjectDir") as? String
            ?? ProcessInfo.processInfo.environment["TINGJI_PROJECT_DIR"]
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Tingji").path

        setupStandardMainMenu()
        manager = TingjiServiceManager(projectDir: projectDir)
        mainWindowController = TingjiMainWindowController(manager: manager)
        setupFloatingPanel()
        setupStatusItem()

        manager.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
                self?.rebuildMenu()
            }
            .store(in: &cancellables)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel?.orderFront(nil)
        rebuildMenu()
        return true
    }

    // 注册基础 Edit/Window 菜单，确保内置窗口里 Cmd+C/V/X/A/Z/W/R 均生效
    private func setupStandardMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出听记挂件", action: #selector(menuQuitKeepService), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "视图")
        let reloadItem = NSMenuItem(title: "刷新页面", action: #selector(menuReloadMainWindow), keyEquivalent: "r")
        reloadItem.target = self
        viewMenu.addItem(reloadItem)
        viewMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupFloatingPanel() {
        let size = NSSize(width: 248, height: 138)
        let origin = loadSavedOrigin(for: size)
        panel = FloatingWidgetPanel(contentRect: NSRect(origin: origin, size: size))
        panel.delegate = self

        let rootView = WidgetCardView(
            manager: manager,
            onOpenHome: { [weak self] in
                guard let self = self else { return }
                self.mainWindowController.open(url: self.manager.endpoint.baseURL, mode: .full)
            },
            onOpenLive: { [weak self] in
                guard let self = self else { return }
                self.mainWindowController.open(url: self.manager.endpoint.liveURL, mode: .companion)
            },
            onHide: { [weak self] in
                self?.toggleWidgetVisibility()
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hostingView

        applyWindowLevel()
        panel.orderFront(nil)
    }

    private func loadSavedOrigin(for size: NSSize) -> NSPoint {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
            let x = defaults.double(forKey: posXKey)
            let y = defaults.double(forKey: posYKey)
            let point = NSPoint(x: x, y: y)
            let rect = NSRect(origin: point, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
                return point
            }
        }
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            return NSPoint(x: vf.maxX - size.width - 24, y: vf.maxY - size.height - 24)
        }
        return NSPoint(x: 900, y: 700)
    }

    func windowDidMove(_ notification: Notification) {
        guard (notification.object as? NSWindow) == panel, let origin = panel?.frame.origin else { return }
        UserDefaults.standard.set(origin.x, forKey: posXKey)
        UserDefaults.standard.set(origin.y, forKey: posYKey)
    }

    private func applyWindowLevel() {
        panel?.level = alwaysOnTop ? .floating : .normal
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        switch manager.state {
        case .running:
            symbolName = "waveform.circle.fill"
        case .starting, .stopping:
            symbolName = "waveform.badge.ellipsis"
        case .stopped, .error:
            symbolName = "waveform.circle"
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "听记") {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let configured = image.withSymbolConfiguration(config) ?? image
            configured.isTemplate = true
            button.image = configured
        }
        button.title = manager.state.isRunning ? " 听" : ""
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let statusText: String
        switch manager.state {
        case .running(let pid):
            statusText = "● 本机运行中 (PID \(pid) · :\(manager.endpoint.port))"
        case .starting:
            statusText = "◐ 正在启动…"
        case .stopping:
            statusText = "◐ 正在关闭…"
        case .stopped:
            statusText = "○ 已停止"
        case .error(let msg):
            statusText = "✕ 异常: \(msg.prefix(28))"
        }

        let statusItemRow = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusItemRow.isEnabled = false
        menu.addItem(statusItemRow)
        menu.addItem(.separator())

        let toggleTitle = manager.state.isRunning ? "关闭听记服务" : "开启听记服务"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggleService), keyEquivalent: "s")
        toggleItem.target = self
        toggleItem.isEnabled = !manager.state.isBusy
        menu.addItem(toggleItem)

        let openHome = NSMenuItem(title: "打开听记（宽屏复盘）", action: #selector(menuOpenHome), keyEquivalent: "o")
        openHome.target = self
        menu.addItem(openHome)

        let openLive = NSMenuItem(title: "实时伴生记录（右侧窄栏）", action: #selector(menuOpenLive), keyEquivalent: "l")
        openLive.target = self
        menu.addItem(openLive)

        let openBrowser = NSMenuItem(title: "在外部浏览器中打开（备用）", action: #selector(menuOpenExternalBrowser), keyEquivalent: "")
        openBrowser.target = self
        menu.addItem(openBrowser)

        menu.addItem(.separator())

        let visible = panel?.isVisible ?? false
        let showWidget = NSMenuItem(
            title: visible ? "隐藏桌面挂件" : "显示桌面挂件",
            action: #selector(menuToggleWidget),
            keyEquivalent: "w"
        )
        showWidget.target = self
        menu.addItem(showWidget)

        let pinItem = NSMenuItem(title: "桌面挂件置顶显示", action: #selector(menuTogglePin), keyEquivalent: "")
        pinItem.target = self
        pinItem.state = alwaysOnTop ? .on : .off
        menu.addItem(pinItem)

        let resetPos = NSMenuItem(title: "重置挂件位置到右上角", action: #selector(menuResetPosition), keyEquivalent: "")
        resetPos.target = self
        menu.addItem(resetPos)

        menu.addItem(.separator())

        let openLog = NSMenuItem(title: "查看运行日志", action: #selector(menuOpenLog), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)

        let openDir = NSMenuItem(title: "打开项目目录", action: #selector(menuOpenFolder), keyEquivalent: "")
        openDir.target = self
        menu.addItem(openDir)

        menu.addItem(.separator())

        let quitOnly = NSMenuItem(title: "退出挂件（保留后台服务）", action: #selector(menuQuitKeepService), keyEquivalent: "q")
        quitOnly.target = self
        menu.addItem(quitOnly)

        let stopAndQuit = NSMenuItem(title: "停止服务并退出挂件", action: #selector(menuStopAndQuit), keyEquivalent: "")
        stopAndQuit.target = self
        menu.addItem(stopAndQuit)

        statusItem.menu = menu
    }

    @objc private func menuToggleService() {
        manager.toggleService()
    }

    @objc private func menuOpenHome() {
        mainWindowController.open(url: manager.endpoint.baseURL, mode: .full)
    }

    @objc private func menuOpenLive() {
        mainWindowController.open(url: manager.endpoint.liveURL, mode: .companion)
    }

    @objc private func menuOpenExternalBrowser() {
        manager.openInExternalBrowser(manager.endpoint.baseURL)
    }

    @objc private func menuReloadMainWindow() {
        mainWindowController.reload()
    }

    @objc private func menuToggleWidget() {
        toggleWidgetVisibility()
    }

    @objc private func menuTogglePin() {
        alwaysOnTop.toggle()
    }

    @objc private func menuResetPosition() {
        UserDefaults.standard.removeObject(forKey: posXKey)
        UserDefaults.standard.removeObject(forKey: posYKey)
        if let panel = panel {
            let origin = loadSavedOrigin(for: panel.frame.size)
            panel.setFrameOrigin(origin)
            panel.orderFront(nil)
            rebuildMenu()
        }
    }

    @objc private func menuOpenLog() {
        manager.openLogFile()
    }

    @objc private func menuOpenFolder() {
        manager.openProjectFolder()
    }

    @objc private func menuQuitKeepService() {
        NSApp.terminate(nil)
    }

    @objc private func menuStopAndQuit() {
        mainWindowController.closeIfOpen()
        if manager.state.isRunning {
            manager.stopService {
                NSApp.terminate(nil)
            }
        } else {
            NSApp.terminate(nil)
        }
    }

    private func toggleWidgetVisibility() {
        guard let panel = panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFront(nil)
        }
        rebuildMenu()
    }
}

// MARK: - Main Entry

@main
struct TingjiWidgetMain {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}
