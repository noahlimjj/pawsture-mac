import Cocoa
import WebKit
import Network
import Sparkle

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private var dragStartMouse: NSPoint?
    private var dragStartFrame: NSRect?
    private var isDraggingWindow = false
    private var resizeMask: Int = 0 // bitmask: 1=left, 2=right, 4=bottom, 8=top
    var allowsEdgeResize = false
    var onDragFinished: (() -> Void)?

    private func hitResizeMask(at localPoint: NSPoint) -> Int {
        guard allowsEdgeResize else { return 0 }
        let edge: CGFloat = 12.0
        var mask = 0
        if localPoint.x <= edge { mask |= 1 }
        else if localPoint.x >= frame.width - edge { mask |= 2 }
        if localPoint.y <= edge { mask |= 4 }
        else if localPoint.y >= frame.height - edge { mask |= 8 }
        return mask
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved && allowsEdgeResize {
            let mask = hitResizeMask(at: event.locationInWindow)
            if (mask & 3) != 0 && (mask & 12) == 0 {
                NSCursor.resizeLeftRight.set()
            } else if (mask & 12) != 0 && (mask & 3) == 0 {
                NSCursor.resizeUpDown.set()
            } else if mask != 0 {
                NSCursor.crosshair.set()
            }
        }
        switch event.type {
        case .leftMouseDown:
            dragStartMouse = NSEvent.mouseLocation
            dragStartFrame = frame
            resizeMask = hitResizeMask(at: event.locationInWindow)
            if resizeMask != 0 {
                return
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if resizeMask != 0, let startMouse = dragStartMouse, let startFrame = dragStartFrame {
                let current = NSEvent.mouseLocation
                let dx = current.x - startMouse.x
                let dy = current.y - startMouse.y
                var f = startFrame
                let minW: CGFloat = 148, maxW: CGFloat = 780
                let minH: CGFloat = 240, maxH: CGFloat = 820

                if (resizeMask & 2) != 0 { // Right edge
                    f.size.width = min(maxW, max(minW, startFrame.width + dx))
                }
                if (resizeMask & 1) != 0 { // Left edge
                    let newW = min(maxW, max(minW, startFrame.width - dx))
                    f.origin.x = startFrame.maxX - newW
                    f.size.width = newW
                }
                if (resizeMask & 8) != 0 { // Top edge
                    f.size.height = min(maxH, max(minH, startFrame.height + dy))
                }
                if (resizeMask & 4) != 0 { // Bottom edge
                    let newH = min(maxH, max(minH, startFrame.height - dy))
                    f.origin.y = startFrame.maxY - newH
                    f.size.height = newH
                }
                setFrame(f, display: true, animate: false)
                invalidateShadow()
                return
            }
            super.sendEvent(event)

        case .leftMouseUp:
            let wasResizing = resizeMask != 0
            dragStartMouse = nil
            dragStartFrame = nil
            resizeMask = 0
            if wasResizing {
                onDragFinished?()
                return
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, SPUUpdaterDelegate {
    private var panel: FloatingPanel!
    private var webView: WKWebView!
    private var statusItem: NSStatusItem!
    private var toggleMenuItem: NSMenuItem!
    private var isPanelVisible = true
    private var activityToken: NSObjectProtocol?
    private var idleTimer: Timer?
    private var wasSystemIdle = false
    private var updaterController: SPUStandardUpdaterController?
    private var installPendingUpdate: (() -> Void)?
    private let posXKey = "pawsture_panel_x"
    private let posYKey = "pawsture_panel_y"
    private let notesDirKey = "pawsture_notes_dir"
    private let driveTokenKey = "pawsture_drive_token"
    private let launchAgentLabel = "com.pawsture.app"

    private func persistentDriveAuthURL() -> URL {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pawsture")
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("drive_auth.json")
    }

    private func loadStoredDriveAuth() -> (token: String, refresh: String, exp: Double) {
        if let data = try? Data(contentsOf: persistentDriveAuthURL()),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let tok = json["token"] as? String ?? ""
            let ref = json["refresh"] as? String ?? ""
            let exp = json["exp"] as? Double ?? 0
            return (tok, ref, exp)
        }
        return (UserDefaults.standard.string(forKey: driveTokenKey) ?? "", "", 0)
    }

    private func loadStoredDriveToken() -> String {
        let auth = loadStoredDriveAuth()
        if !auth.token.isEmpty {
            if auth.exp > 0 && Date().timeIntervalSince1970 * 1000 > auth.exp {
                return ""
            }
            return auth.token
        }
        return ""
    }

    private func hasAnyDriveAuth() -> Bool {
        let auth = loadStoredDriveAuth()
        if !auth.refresh.isEmpty { return true }
        return !loadStoredDriveToken().isEmpty
    }

    private func saveStoredDriveToken(_ token: String, expMs: Double?, refreshToken: String? = nil) {
        let existingRefresh = loadStoredDriveAuth().refresh
        let finalRefresh = (refreshToken?.isEmpty == false) ? refreshToken! : existingRefresh
        UserDefaults.standard.set(token, forKey: driveTokenKey)
        var obj: [String: Any] = ["token": token]
        if let e = expMs { obj["exp"] = e }
        if !finalRefresh.isEmpty { obj["refresh"] = finalRefresh }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: []) {
            try? data.write(to: persistentDriveAuthURL(), options: .atomic)
        }
    }

    private func refreshAccessTokenIfPossible(completion: @escaping (String?) -> Void) {
        let auth = loadStoredDriveAuth()
        guard !auth.refresh.isEmpty,
              let url = URL(string: "https://pawstureapp.vercel.app/api/drive-token") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["refresh_token": auth.refresh], options: [])
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200,
               let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let newTok = json["access_token"] as? String, !newTok.isEmpty {
                let expiresIn = (json["expires_in"] as? Double) ?? 3500
                let expMs = (Date().timeIntervalSince1970 + max(300, expiresIn - 60)) * 1000
                self.saveStoredDriveToken(newTok, expMs: expMs, refreshToken: auth.refresh)
                completion(newTok)
            } else {
                completion(nil)
            }
        }.resume()
    }

    private func clearStoredDriveToken() {
        UserDefaults.standard.removeObject(forKey: driveTokenKey)
        try? FileManager.default.removeItem(at: persistentDriveAuthURL())
    }

    private var authListener: NWListener?

    private func handleReceivedDriveToken(_ token: String, expMs: Double?, refreshToken: String? = nil) {
        saveStoredDriveToken(token, expMs: expMs, refreshToken: refreshToken)
        isPanelVisible = true
        panel.orderFrontRegardless()
        panel.makeKey()
        let escaped = token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        webView.evaluateJavaScript("window.pawstureDriveTokenReceived && window.pawstureDriveTokenReceived(\"\(escaped)\")")
    }

    private func startDriveAuthFlow() {
        authListener?.cancel()
        authListener = nil
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params)
            self.authListener = listener
            var openedBrowser = false
            listener.stateUpdateHandler = { [weak self] state in
                guard self != nil else { return }
                switch state {
                case .ready:
                    if !openedBrowser, let port = listener.port?.rawValue, port > 0 {
                        openedBrowser = true
                        let urlStr = "https://pawstureapp.vercel.app/drive#connect=1&app=1&cb=\(port)"
                        DispatchQueue.main.async {
                            if let url = URL(string: urlStr) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                case .failed:
                    if !openedBrowser {
                        openedBrowser = true
                        DispatchQueue.main.async {
                            if let url = URL(string: "https://pawstureapp.vercel.app/drive#connect=1&app=1") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global(qos: .userInitiated))
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                    guard let self = self else { conn.cancel(); return }
                    let reqStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let firstLine = reqStr.split(separator: "\r\n").first.map(String.init) ?? ""
                    let parts = firstLine.split(separator: " ")
                    var ok = false
                    if parts.count >= 2 {
                        let path = String(parts[1])
                        if let comps = URLComponents(string: "http://127.0.0.1\(path)"),
                           let token = comps.queryItems?.first(where: { $0.name == "token" })?.value,
                           !token.isEmpty {
                            let expMs = comps.queryItems?.first(where: { $0.name == "exp" })?.value.flatMap { Double($0) }
                            let refTok = comps.queryItems?.first(where: { $0.name == "refresh" })?.value
                            ok = true
                            DispatchQueue.main.async {
                                self.handleReceivedDriveToken(token, expMs: expMs, refreshToken: refTok)
                            }
                        }
                    }
                    let html = ok
                        ? "<!doctype html><html><head><meta charset='utf-8'><title>Pawsture Connected</title></head><body style='font-family:-apple-system,sans-serif;text-align:center;padding:48px;color:#3d3030;background:#fcf8f5;'><h2>Connected to Pawsture</h2><p>Uploading your note automatically — you can close this tab.</p><script>setTimeout(function(){window.close();},450);</script></body></html>"
                        : "<!doctype html><html><body style='font-family:-apple-system,sans-serif;text-align:center;padding:48px;'><h2>Pawsture Auth</h2><p>Missing token — please try Connect Google Drive again.</p></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                    conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                        if ok {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                self.authListener?.cancel()
                                self.authListener = nil
                            }
                        }
                    })
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        } catch {
            if let url = URL(string: "https://pawstureapp.vercel.app/drive#connect=1&app=1") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "pawsture" {
            guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            if let token = comps.queryItems?.first(where: { $0.name == "token" })?.value, !token.isEmpty {
                let expMs = comps.queryItems?.first(where: { $0.name == "exp" })?.value.flatMap { Double($0) }
                handleReceivedDriveToken(token, expMs: expMs)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Prevent macOS App Nap from freezing WKWebView animations & timer in the background
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Keep Pawsture timer and cat animations active"
        )
        setupUpdater()
        setupMainMenu()
        setupMenuBar()
        setupFloatingPanel()
        loadUI()
        startIdleMonitor()
    }

    // Builds without an update key (local dev builds) keep the plain "Get" banner instead.
    private func setupUpdater() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        guard !key.isEmpty else { return }
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    // Pawsture is rarely quit, so a downloaded update is installed while the user is away (or on quit).
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        installPendingUpdate = immediateInstallHandler
        return true
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        updaterController?.checkForUpdates(sender)
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(handlePaste), keyEquivalent: "v")
        pasteItem.target = self
        editMenu.addItem(pasteItem)
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        NSApp.mainMenu = mainMenu
    }

    private func launchAgentURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private func isLaunchAtLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL().path)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let url = launchAgentURL()
        let fm = FileManager.default
        if enabled {
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let appPath = Bundle.main.bundlePath
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": ["/usr/bin/open", appPath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: url, options: .atomic)
            }
        } else {
            try? fm.removeItem(at: url)
        }
    }

    private func startIdleMonitor() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let anyEvent = CGEventType(rawValue: ~0)!
            let idleSec = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
            // A hidden cat would reappear after relaunch, so in that case wait for quit
            if idleSec >= 180.0, self.isPanelVisible, let install = self.installPendingUpdate {
                self.installPendingUpdate = nil
                install()
                return
            }
            if !self.wasSystemIdle && idleSec >= 180.0 {
                self.wasSystemIdle = true
                self.webView.evaluateJavaScript("window.pawstureSetSystemIdle && window.pawstureSetSystemIdle(true)")
            } else if self.wasSystemIdle && idleSec < 10.0 {
                self.wasSystemIdle = false
                self.webView.evaluateJavaScript("window.pawstureSetSystemIdle && window.pawstureSetSystemIdle(false)")
            }
        }
    }

    private func persistentNoteURL() -> URL {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pawsture")
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("notes.json")
    }

    private func persistNoteToDisk(title: String, html: String) {
        let payload: [String: String] = ["title": title, "html": html]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            try? data.write(to: persistentNoteURL(), options: .atomic)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let enabled = isLaunchAtLoginEnabled() ? "true" : "false"
        let folderPath = UserDefaults.standard.string(forKey: notesDirKey) ?? ""
        let folderName = folderPath.isEmpty ? "" : URL(fileURLWithPath: folderPath).lastPathComponent
        var syncObj: [String: Any] = [
            "launchAtLogin": isLaunchAtLoginEnabled(),
            "notesFolderName": folderName,
            "hasDriveToken": hasAnyDriveAuth(),
            "nativeUpdater": updaterController != nil
        ]
        if let data = try? Data(contentsOf: persistentNoteURL()),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            if let t = json["title"] { syncObj["noteTitle"] = t }
            if let h = json["html"] { syncObj["noteHtml"] = h }
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: syncObj, options: []),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            webView.evaluateJavaScript("window.pawstureSyncNative && window.pawstureSyncNative(\(jsonStr))")
        } else {
            webView.evaluateJavaScript("window.pawstureSyncNative && window.pawstureSyncNative({ launchAtLogin: \(enabled) })")
        }
    }

    private func driveApiRequest(id: String, urlStr: String, method: String, contentType: String?, bodyStr: String?, resourceKeys: String?, retried: Bool = false) {
        let token = loadStoredDriveToken()
        if token.isEmpty {
            if !retried && !loadStoredDriveAuth().refresh.isEmpty {
                refreshAccessTokenIfPossible { newTok in
                    if newTok != nil {
                        self.driveApiRequest(id: id, urlStr: urlStr, method: method, contentType: contentType, bodyStr: bodyStr, resourceKeys: resourceKeys, retried: true)
                    } else {
                        DispatchQueue.main.async {
                            self.webView.evaluateJavaScript("window.pawstureDriveResponse && window.pawstureDriveResponse(\"\(id)\", 401, \"{}\")")
                        }
                    }
                }
                return
            }
            DispatchQueue.main.async {
                self.webView.evaluateJavaScript("window.pawstureDriveResponse && window.pawstureDriveResponse(\"\(id)\", 401, \"{}\")")
            }
            return
        }
        guard let url = URL(string: urlStr) else {
            DispatchQueue.main.async {
                self.webView.evaluateJavaScript("window.pawstureDriveResponse && window.pawstureDriveResponse(\"\(id)\", 400, \"{}\")")
            }
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let ct = contentType, !ct.isEmpty {
            req.setValue(ct, forHTTPHeaderField: "Content-Type")
        }
        if let rks = resourceKeys, !rks.isEmpty {
            req.setValue(rks, forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        }
        if let b = bodyStr {
            req.httpBody = b.data(using: .utf8)
        }
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && !retried && !self.loadStoredDriveAuth().refresh.isEmpty {
                self.refreshAccessTokenIfPossible { newTok in
                    if newTok != nil {
                        self.driveApiRequest(id: id, urlStr: urlStr, method: method, contentType: contentType, bodyStr: bodyStr, resourceKeys: resourceKeys, retried: true)
                    } else {
                        self.clearStoredDriveToken()
                        DispatchQueue.main.async {
                            self.webView.evaluateJavaScript("window.pawstureDriveResponse && window.pawstureDriveResponse(\"\(id)\", 401, \"{}\")")
                        }
                    }
                }
                return
            }
            if status == 401 {
                self.clearStoredDriveToken()
            }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let jsonEncoded = (try? JSONSerialization.data(withJSONObject: [text], options: []))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"{}\"]"
            DispatchQueue.main.async {
                self.webView.evaluateJavaScript("window.pawstureDriveResponse && window.pawstureDriveResponse(\"\(id)\", \(status), \(jsonEncoded)[0])")
            }
        }.resume()
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = parameters.allowsMultipleSelection
        NSApp.activate(ignoringOtherApps: true)
        if openPanel.runModal() == .OK {
            completionHandler(openPanel.urls)
        } else {
            completionHandler(nil)
        }
    }

    private func pickNotesFolder() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.prompt = "Choose Folder"
        openPanel.message = "Choose a Google Drive or local folder to save your Pawsture notes"

        let cloudDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
        if let items = try? FileManager.default.contentsOfDirectory(atPath: cloudDir.path), !items.isEmpty {
            openPanel.directoryURL = cloudDir
        } else {
            openPanel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        }

        NSApp.activate(ignoringOtherApps: true)
        if openPanel.runModal() == .OK, let url = openPanel.url {
            UserDefaults.standard.set(url.path, forKey: notesDirKey)
            let name = url.lastPathComponent.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            webView.evaluateJavaScript("window.pawstureSyncNative && window.pawstureSyncNative({ notesFolderName: \"\(name)\" })")
        }
    }

    private func saveNoteFile(title: String, htmlBody: String) {
        var folderPath = UserDefaults.standard.string(forKey: notesDirKey) ?? ""
        if folderPath.isEmpty || !FileManager.default.fileExists(atPath: folderPath) {
            pickNotesFolder()
            folderPath = UserDefaults.standard.string(forKey: notesDirKey) ?? ""
            if folderPath.isEmpty { return }
        }
        let safeTitle = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]", with: "-", options: .regularExpression)
        let baseName = safeTitle.isEmpty ? "Pawsture-Note" : safeTitle
        let filename = "\(baseName).doc"
        let dest = URL(fileURLWithPath: folderPath).appendingPathComponent(filename)
        let docHtml = """
        <html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w="urn:schemas-microsoft-com:office:word" xmlns="http://www.w3.org/TR/REC-html40">
        <head><meta charset="utf-8"><title>\(baseName)</title>
        <style>body{font-family:-apple-system,BlinkMacSystemFont,Arial,sans-serif;font-size:12pt;line-height:1.5;color:#231f20;}</style>
        </head><body><h2>\(baseName)</h2>\(htmlBody)</body></html>
        """
        do {
            try docHtml.write(to: dest, atomically: true, encoding: .utf8)
            let escaped = filename.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            webView.evaluateJavaScript("window.pawstureNoteSaved && window.pawstureNoteSaved({ ok: true, filename: \"\(escaped)\" })")
        } catch {
            webView.evaluateJavaScript("window.pawstureNoteSaved && window.pawstureNoteSaved({ ok: false })")
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let iconURL = Bundle.main.url(forResource: "cat-face", withExtension: "png"),
               let img = NSImage(contentsOf: iconURL) {
                img.size = NSSize(width: 18, height: 18)
                button.image = img
                button.imagePosition = .imageLeading
            } else {
                button.title = "Pawsture"
            }
            button.toolTip = "Pawsture — Desk Cat Posture Breaks"
        }

        let menu = NSMenu()
        toggleMenuItem = NSMenuItem(title: "Hide Corner Cat", action: #selector(togglePanel), keyEquivalent: "h")
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        let startPauseItem = NSMenuItem(title: "Start / End Session", action: #selector(jsToggleWork), keyEquivalent: "s")
        startPauseItem.target = self
        menu.addItem(startPauseItem)

        let breakItem = NSMenuItem(title: "Take a Break Now", action: #selector(jsTriggerBreak), keyEquivalent: "b")
        breakItem.target = self
        menu.addItem(breakItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(jsOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let resetPosItem = NSMenuItem(title: "Snap to Top-Right Corner", action: #selector(snapTopRight), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)

        menu.addItem(.separator())

        if updaterController != nil {
            let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
            updateItem.target = self
            menu.addItem(updateItem)
        }

        let quitItem = NSMenuItem(title: "Quit Pawsture", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupFloatingPanel() {
        let initialSize = NSSize(width: 148, height: 136)
        let origin = savedOrDefaultOrigin(for: initialSize)

        panel = FloatingPanel(
            contentRect: NSRect(origin: origin, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.delegate = self
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 90, height: 24)
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.onDragFinished = { [weak self] in
            self?.savePanelOrigin()
        }

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "pawsture")
        config.mediaTypesRequiringUserActionForPlayback = []

        webView = WKWebView(frame: NSRect(origin: .zero, size: initialSize), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.uiDelegate = self

        panel.contentView = webView
        panel.orderFrontRegardless()
    }

    private func savedOrDefaultOrigin(for size: NSSize) -> NSPoint {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil, defaults.object(forKey: posYKey) != nil {
            let x = defaults.double(forKey: posXKey)
            let y = defaults.double(forKey: posYKey)
            let pt = NSPoint(x: x, y: y)
            if NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(pt) }) {
                return pt
            }
        }
        return topRightOrigin(for: size)
    }

    private func savePanelOrigin() {
        UserDefaults.standard.set(Double(panel.frame.origin.x), forKey: posXKey)
        UserDefaults.standard.set(Double(panel.frame.origin.y), forKey: posYKey)
    }

    func windowDidMove(_ notification: Notification) {
        savePanelOrigin()
    }

    private func topRightOrigin(for size: NSSize) -> NSPoint {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(
            x: vf.maxX - size.width - 14,
            y: vf.maxY - size.height - 10
        )
    }

    private func loadUI() {
        guard let htmlURL = Bundle.main.url(forResource: "ui", withExtension: "html") else {
            return
        }
        webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "resize":
            guard let w = body["width"] as? CGFloat,
                  let h = body["height"] as? CGFloat else { return }
            let newSize = NSSize(width: w, height: h)
            let oldFrame = panel.frame
            let screenFrame = (panel.screen ?? NSScreen.main)?.visibleFrame
            let anchorLeft = screenFrame.map { oldFrame.midX < $0.midX } ?? false
            let newOrigin = NSPoint(
                x: anchorLeft ? oldFrame.minX : (oldFrame.maxX - newSize.width),
                y: oldFrame.maxY - newSize.height
            )
            var clamped = NSRect(origin: newOrigin, size: newSize)
            if let vf = screenFrame {
                if clamped.minX < vf.minX + 8 { clamped.origin.x = vf.minX + 8 }
                if clamped.maxX > vf.maxX - 8 { clamped.origin.x = vf.maxX - clamped.width - 8 }
                if clamped.minY < vf.minY + 8 { clamped.origin.y = vf.minY + 8 }
                if clamped.maxY > vf.maxY - 4 { clamped.origin.y = vf.maxY - clamped.height - 4 }
            }
            panel.setFrame(clamped, display: true, animate: false)
            panel.invalidateShadow()

        case "status":
            let text = body["text"] as? String ?? ""
            statusItem.button?.title = text.isEmpty ? "" : " \(text)"

        case "show":
            if !isPanelVisible {
                isPanelVisible = true
                toggleMenuItem.title = "Hide Corner Cat"
            }
            panel.orderFrontRegardless()

        case "hide":
            isPanelVisible = false
            toggleMenuItem.title = "Show Corner Cat"
            panel.orderOut(nil)

        case "openURL":
            if let urlStr = body["url"] as? String, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }

        case "startDriveAuth":
            startDriveAuthFlow()

        case "disconnectDrive":
            clearStoredDriveToken()

        case "dragStart":
            if let event = NSApp.currentEvent {
                panel.performDrag(with: event)
            }

        case "focus":
            panel.orderFrontRegardless()
            panel.makeKey()

        case "setLaunchAtLogin":
            if let enabled = body["enabled"] as? Bool {
                setLaunchAtLogin(enabled)
            }

        case "pickFolder":
            pickNotesFolder()

        case "saveNote":
            let title = body["title"] as? String ?? "Pawsture Note"
            let html = body["html"] as? String ?? ""
            persistNoteToDisk(title: title, html: html)
            saveNoteFile(title: title, htmlBody: html)

        case "persistNote":
            let title = body["title"] as? String ?? "Study Notes"
            let html = body["html"] as? String ?? ""
            persistNoteToDisk(title: title, html: html)

        case "setResizable":
            if let enabled = body["enabled"] as? Bool {
                panel.allowsEdgeResize = enabled
            }

        case "driveFetch":
            let reqId = body["id"] as? String ?? ""
            let urlStr = body["url"] as? String ?? ""
            let method = body["method"] as? String ?? "GET"
            let ct = body["contentType"] as? String
            let payload = body["body"] as? String
            let rks = body["resourceKeys"] as? String
            driveApiRequest(id: reqId, urlStr: urlStr, method: method, contentType: ct, bodyStr: payload, resourceKeys: rks)

        default:
            break
        }
    }

    @objc private func togglePanel() {
        isPanelVisible.toggle()
        if isPanelVisible {
            panel.orderFrontRegardless()
            toggleMenuItem.title = "Hide Corner Cat"
        } else {
            panel.orderOut(nil)
            toggleMenuItem.title = "Show Corner Cat"
        }
    }

    @objc private func snapTopRight() {
        let origin = topRightOrigin(for: panel.frame.size)
        panel.setFrameOrigin(origin)
        isPanelVisible = true
        toggleMenuItem.title = "Hide Corner Cat"
        panel.orderFrontRegardless()
    }

    @objc private func jsToggleWork() {
        webView.evaluateJavaScript("window.pawstureToggleWork && window.pawstureToggleWork()")
    }

    @objc private func jsTriggerBreak() {
        isPanelVisible = true
        toggleMenuItem.title = "Hide Corner Cat"
        panel.orderFrontRegardless()
        webView.evaluateJavaScript("window.pawstureTriggerBreak && window.pawstureTriggerBreak()")
    }

    @objc private func jsOpenSettings() {
        isPanelVisible = true
        toggleMenuItem.title = "Hide Corner Cat"
        panel.orderFrontRegardless()
        panel.makeKey()
        webView.evaluateJavaScript("window.pawstureOpenSettings && window.pawstureOpenSettings()")
    }

    @objc private func handlePaste() {
        let pb = NSPasteboard.general
        // If clipboard has an image (macOS screenshot, Copy Image, or image file copied in Finder), compress & inject directly into Notepad!
        if let img = imageFromPasteboard(pb), let dataUrl = jpegDataUrl(from: img, maxWidth: 720) {
            let escaped = dataUrl.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            webView.evaluateJavaScript("window.pawstureInsertImageDataUrl && window.pawstureInsertImageDataUrl(\"\(escaped)\")")
            return
        }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
    }

    private func imageFromPasteboard(_ pb: NSPasteboard) -> NSImage? {
        // 1. Direct image data (screenshots Cmd+Shift+Ctrl+4, Preview, Copy Image) — only when no plain text is on clipboard
        if pb.string(forType: .string) == nil,
           pb.canReadObject(forClasses: [NSImage.self], options: nil),
           let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let first = imgs.first {
            return first
        }
        // 2. Copied image file from Finder (Cmd+C on a .png/.jpg/.heic/.webp file)
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let fileURL = urls.first {
            let ext = fileURL.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"].contains(ext),
               let img = NSImage(contentsOf: fileURL) {
                return img
            }
        }
        return nil
    }

    private func jpegDataUrl(from image: NSImage, maxWidth: CGFloat) -> String? {
        let orig = image.size
        guard orig.width > 0 && orig.height > 0 else { return nil }
        let scale = orig.width > maxWidth ? (maxWidth / orig.width) : 1.0
        let targetSize = NSSize(width: round(orig.width * scale), height: round(orig.height * scale))
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(targetSize.width),
            pixelsHigh: Int(targetSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let bitmap = rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: targetSize).fill()
        image.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else { return nil }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
