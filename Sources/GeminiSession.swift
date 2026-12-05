import AppKit
import WebKit

/// 使用独立 WebKit 会话加载官方 https://gemini.google.com/usage 页面，
/// 仅以只读方式读取渲染后的页面文本，不构造任何私有接口请求。
final class GeminiSession: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private static let defaultUsageURL = URL(string: "https://gemini.google.com/usage")!
    private static let loginURL = URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fgemini.google.com%2Fusage")!
    private static let preferredUsageURLKey = "geminiPreferredUsageURL"
    private static let authCookieNames: Set<String> = [
        "SID", "__Secure-1PSID", "__Secure-3PSID", "SAPISID", "HSID", "SSID"
    ]
    /// 单栏结果连续稳定轮询次数阈值（0.6s * 8 ≈ 4.8s），避免另一栏稍慢加载时提前截断。
    private static let partialStableThreshold = 8
    private static let domSnapshotScript = """
    (() => ({
        url: window.location.href,
        text: document.body ? document.body.innerText : ""
    }))()
    """

    private let store = WKWebsiteDataStore.default()
    private var loginWindow: NSWindow?
    private var loginWebView: WKWebView?
    private var readerWindow: NSWindow?
    private var reader: WKWebView?
    private var completion: ((Result<Reading, Error>) -> Void)?
    private var timeout: Timer?
    private var pollTimer: Timer?
    private var isEvaluatingDOM = false
    private var didCommitMainFrame = false
    private var lastSampledURL: URL?
    private var lastSampledTextLength = 0
    private var authConfirmCount = 0
    private var partialReading: Reading?
    private var partialStablePolls = 0
    private var pendingCloseReading: Reading?

    /// 登录窗口关闭时回调；若关闭前恰好从已打开的用量页完整读出了双栏数据，会随回调一并带回。
    var didCloseLogin: ((Reading?) -> Void)?

    var isLoginWindowOpen: Bool { loginWindow != nil }

    /// 优先使用用户最后确认访问的合法用量页地址（支持多账号 /u/<n>/usage），确保手动查看与后台刷新指向同一账号。
    private var preferredUsageURL: URL {
        if let saved = UserDefaults.standard.string(forKey: Self.preferredUsageURLKey),
           let canonical = GeminiParser.canonicalUsageURL(URL(string: saved)) {
            return canonical
        }
        return Self.defaultUsageURL
    }

    private func rememberUsageURL(_ url: URL?) {
        guard let canonical = GeminiParser.canonicalUsageURL(url) else { return }
        UserDefaults.standard.set(canonical.absoluteString, forKey: Self.preferredUsageURLKey)
    }

    private func resetPreferredUsageURL() {
        UserDefaults.standard.removeObject(forKey: Self.preferredUsageURLKey)
    }

    private func makeWebView(frame: NSRect) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        let view = WKWebView(frame: frame, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }

    /// 零网络请求检查本地 WebKit 存储中是否存在 Google 登录会话。
    /// 先查 httpCookieStore，冷启动尚未加载内存 Cookie 时再以 fetchDataRecords 兜底，避免误判已登录用户。
    func hasStoredSession(_ completion: @escaping (Bool) -> Void) {
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            let now = Date()
            let hasAuthCookie = cookies.contains { cookie in
                let domain = cookie.domain.lowercased()
                let isGoogle = domain == "google.com" || domain.hasSuffix(".google.com")
                let notExpired = cookie.expiresDate.map { $0 > now } ?? true
                return isGoogle && notExpired && Self.authCookieNames.contains(cookie.name) && !cookie.value.isEmpty
            }
            if hasAuthCookie {
                DispatchQueue.main.async { completion(true) }
                return
            }
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.store.fetchDataRecords(ofTypes: [WKWebsiteDataTypeCookies]) { records in
                let hasGoogleRecord = records.contains { record in
                    let name = record.displayName.lowercased()
                    return name == "google.com" || name.hasSuffix(".google.com")
                }
                DispatchQueue.main.async { completion(hasGoogleRecord) }
            }
        }
    }

    func showLogin(preferUsagePage: Bool = false) {
        NSApp.activate(ignoringOtherApps: true)
        if let loginWindow {
            loginWindow.makeKeyAndOrderFront(nil)
            return
        }
        let frame = NSRect(x: 0, y: 0, width: 920, height: 700)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Gemini 独立会话"
        window.subtitle = preferUsagePage ? "gemini.google.com" : "accounts.google.com"
        let done = NSButton(title: "完成并刷新", target: self, action: #selector(closeLogin))
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = done
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
        window.isReleasedWhenClosed = false
        window.delegate = self

        let web = makeWebView(frame: frame)
        window.contentView = web
        loginWebView = web
        loginWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        web.load(URLRequest(url: preferUsagePage ? preferredUsageURL : Self.loginURL))
    }

    @objc private func closeLogin() {
        // 仅当登录窗口确切停留在官方 /usage 路径时，才尝试直接复用当前页面读数；
        // 若用户跳进了普通对话页等其他路径，则直接关窗并由后台重新打开 /usage。
        guard let web = loginWebView, GeminiParser.isUsagePageURL(web.url) else {
            loginWindow?.close()
            return
        }
        rememberUsageURL(web.url)
        web.evaluateJavaScript(Self.domSnapshotScript) { [weak self] value, _ in
            guard let self else { return }
            if let dict = value as? [String: Any],
               let text = dict["text"] as? String {
                let pageURL = (dict["url"] as? String).flatMap(URL.init(string:)) ?? web.url
                // 二次核对 JS 侧实际地址仍为 /usage 且双栏已就绪才复用，否则交由后台稳定流程读取。
                if GeminiParser.isUsagePageURL(pageURL) {
                    self.rememberUsageURL(pageURL)
                    if case .ready(let reading) = GeminiParser.inspect(text: text, url: pageURL),
                       reading.hasBothWindows {
                        self.pendingCloseReading = reading
                    }
                }
            }
            self.loginWindow?.close()
        }
    }

    func windowWillClose(_ notification: Notification) {
        loginWebView?.navigationDelegate = nil
        loginWebView?.uiDelegate = nil
        loginWebView?.stopLoading()
        loginWebView = nil
        loginWindow = nil
        let reading = pendingCloseReading
        pendingCloseReading = nil
        didCloseLogin?(reading)
    }

    /// 清除本应用独立 WebKit 容器中的 Google 会话数据。
    func signOut(_ completion: @escaping () -> Void) {
        if let loginWindow {
            pendingCloseReading = nil
            loginWindow.delegate = nil
            loginWindow.close()
            self.loginWindow = nil
            loginWebView?.navigationDelegate = nil
            loginWebView?.uiDelegate = nil
            loginWebView?.stopLoading()
            loginWebView = nil
        }
        cancelReader()
        resetPreferredUsageURL()

        let group = DispatchGroup()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()

        group.enter()
        store.fetchDataRecords(ofTypes: types) { [weak self] records in
            let googleRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return name.contains("google") || name.contains("gstatic")
            }
            guard let self, !googleRecords.isEmpty else {
                group.leave()
                return
            }
            self.store.removeData(ofTypes: types, for: googleRecords) { group.leave() }
        }

        group.enter()
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            let googleCookies = cookies.filter { cookie in
                let domain = cookie.domain.lowercased()
                return domain.contains("google") || domain.contains("gstatic")
            }
            guard let self, !googleCookies.isEmpty else {
                group.leave()
                return
            }
            let inner = DispatchGroup()
            for cookie in googleCookies {
                inner.enter()
                self.store.httpCookieStore.delete(cookie) { inner.leave() }
            }
            inner.notify(queue: .main) { group.leave() }
        }

        group.notify(queue: .main) { completion() }
    }

    func refresh(_ completion: @escaping (Result<Reading, Error>) -> Void) {
        guard loginWindow == nil else {
            completion(.failure(QuotaError("登录窗口打开中，请在完成后点击「完成并刷新」。")))
            return
        }
        hasStoredSession { [weak self] signedIn in
            guard let self else { return }
            guard signedIn else {
                completion(.failure(QuotaError("请在「用量查看」中登录 Gemini。", kind: .authRequired)))
                return
            }
            self.startBackgroundRead(completion)
        }
    }

    private func startBackgroundRead(_ completion: @escaping (Result<Reading, Error>) -> Void) {
        cancelReader()
        self.completion = completion
        authConfirmCount = 0
        isEvaluatingDOM = false
        didCommitMainFrame = false
        lastSampledURL = nil
        lastSampledTextLength = 0
        partialReading = nil
        partialStablePolls = 0

        // 挂载到离屏透明窗口中，避免 macOS WebKit 将无窗口 WKWebView 视为不可见并降频/挂起 SPA 渲染。
        let viewport = NSRect(x: 0, y: 0, width: 1024, height: 768)
        let web = makeWebView(frame: viewport)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: viewport.width, height: viewport.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.ignoresMouseEvents = true
        hostWindow.isExcludedFromWindowsMenu = true
        hostWindow.collectionBehavior = [.transient, .ignoresCycle]
        hostWindow.contentView = web
        hostWindow.orderBack(nil)
        readerWindow = hostWindow
        reader = web

        timeout = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self else { return }
            // 仅接受在超时前仍持续稳定的部分读数（中途退回 .loading 时已清零 partialReading）。
            if let partial = self.partialReading, self.partialStablePolls >= 2 {
                self.finish(.success(partial))
            } else {
                self.finish(.failure(QuotaError(self.timeoutDiagnosticMessage())))
            }
        }
        let request = URLRequest(url: preferredUsageURL, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 25)
        web.load(request)
    }

    private func timeoutDiagnosticMessage() -> String {
        if !didCommitMainFrame {
            return "Gemini 用量页 30 秒内未响应（可能网络或代理超时），可点「查看用量页」检查。"
        }
        if let url = lastSampledURL, !GeminiParser.isUsagePageURL(url) {
            let path = url.path.isEmpty ? "/" : url.path
            return "Gemini 页面停留在 \(path) 未进入用量页，可点「查看用量页」检查。"
        }
        return "Gemini 用量页加载超时或未识别到额度（已读文本 \(lastSampledTextLength) 字），可点「查看用量页」检查。"
    }

    private func cancelReader() {
        timeout?.invalidate()
        timeout = nil
        pollTimer?.invalidate()
        pollTimer = nil
        isEvaluatingDOM = false
        didCommitMainFrame = false
        lastSampledURL = nil
        lastSampledTextLength = 0
        authConfirmCount = 0
        partialReading = nil
        partialStablePolls = 0
        reader?.navigationDelegate = nil
        reader?.uiDelegate = nil
        reader?.stopLoading()
        reader = nil
        readerWindow?.contentView = nil
        readerWindow?.orderOut(nil)
        readerWindow?.close()
        readerWindow = nil
    }

    private func finish(_ result: Result<Reading, Error>) {
        let callback = completion
        completion = nil
        cancelReader()
        callback?(result)
    }

    private func startDOMPolling(for web: WKWebView) {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self, weak web] _ in
            guard let self, let web, self.reader === web else { return }
            self.sampleDOM(web)
        }
        sampleDOM(web)
    }

    private func sampleDOM(_ web: WKWebView) {
        guard reader === web, !isEvaluatingDOM else { return }
        isEvaluatingDOM = true
        web.evaluateJavaScript(Self.domSnapshotScript) { [weak self, weak web] value, _ in
            guard let self, let web, self.reader === web else { return }
            self.isEvaluatingDOM = false
            guard let dict = value as? [String: Any],
                  let text = dict["text"] as? String else { return }
            let currentURL = (dict["url"] as? String).flatMap(URL.init(string:)) ?? web.url
            self.lastSampledURL = currentURL
            self.lastSampledTextLength = text.trimmingCharacters(in: .whitespacesAndNewlines).count
            switch GeminiParser.inspect(text: text, url: currentURL) {
            case .ready(let reading):
                self.authConfirmCount = 0
                if reading.hasBothWindows {
                    self.finish(.success(reading))
                    return
                }
                // 仅读到单栏时暂存并继续观察，防止另一栏稍后渲染时提前截断；
                // 使用按页面分钟精度容差的 hasSameQuota 比较，并刷新暂存读数的时间戳。
                if let previous = self.partialReading, previous.hasSameQuota(as: reading) {
                    self.partialReading = reading
                    self.partialStablePolls += 1
                } else {
                    self.partialReading = reading
                    self.partialStablePolls = 1
                }
                if self.partialStablePolls >= Self.partialStableThreshold {
                    self.finish(.success(reading))
                }
            case .authRequired(let reason):
                self.partialReading = nil
                self.partialStablePolls = 0
                // 连续两次确认，避免 SPA 路由切换瞬间的误判
                self.authConfirmCount += 1
                if self.authConfirmCount >= 2 {
                    self.finish(.failure(QuotaError(reason, kind: .authRequired)))
                }
            case .loading:
                // 页面退回加载态或切换路由时清除早先单栏暂存，防止超时误交脏数据。
                self.authConfirmCount = 0
                self.partialReading = nil
                self.partialStablePolls = 0
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""

        if web === reader {
            let isMainFrame = action.targetFrame?.isMainFrame ?? true
            if isMainFrame {
                if scheme == "https" && host == "gemini.google.com" {
                    decisionHandler(.allow)
                    return
                }
                decisionHandler(.cancel)
                if host.contains("accounts.google.") || url.path.lowercased().contains("/sorry") {
                    finish(.failure(QuotaError("Gemini 会话已失效或需要重新验证，请重新登录。", kind: .authRequired)))
                } else {
                    finish(.failure(QuotaError("Gemini 页面跳转到非预期地址（\(host)），请检查登录状态。", kind: .authRequired)))
                }
                return
            }
            // 允许页面内合法的 Google 子框架（如账号栏），阻止其他无关跳转
            let allowedSubframe = url.absoluteString == "about:blank" ||
                (scheme == "https" && (host == "google.com" || host.hasSuffix(".google.com")
                    || host.hasSuffix(".gstatic.com") || host.hasSuffix(".googleusercontent.com")))
            decisionHandler(allowedSubframe ? .allow : .cancel)
            return
        }

        decisionHandler(scheme == "https" || url.absoluteString == "about:blank" ? .allow : .cancel)
    }

    func webView(_ web: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if web === reader, navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse {
            if http.statusCode == 429 {
                decisionHandler(.cancel)
                let retryAfter = parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                finish(.failure(QuotaError(
                    "Gemini 请求暂时受限（HTTP 429），已保留上次读数并将延后重试。",
                    kind: .rateLimited,
                    retryAfter: retryAfter
                )))
                return
            }
            if [401, 403].contains(http.statusCode) {
                decisionHandler(.cancel)
                finish(.failure(QuotaError(
                    "Gemini 登录状态失效或无权限（HTTP \(http.statusCode)），请重新登录。",
                    kind: .authRequired
                )))
                return
            }
            if http.statusCode >= 500 {
                decisionHandler(.cancel)
                finish(.failure(QuotaError("Gemini 服务暂时不可用（HTTP \(http.statusCode)）。", kind: .transient)))
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ web: WKWebView, didCommit navigation: WKNavigation!) {
        if web === loginWebView {
            loginWindow?.subtitle = web.url?.host ?? ""
            rememberUsageURL(web.url)
            return
        }
        guard web === reader, web.url?.host?.lowercased() == "gemini.google.com" else { return }
        didCommitMainFrame = true
        lastSampledURL = web.url
        // 主文档提交后即启动 DOM 轮询，避免因个别子资源慢加载导致 didFinish 迟迟不触发而超时。
        startDOMPolling(for: web)
    }

    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
        if web === loginWebView {
            rememberUsageURL(web.url)
            return
        }
        guard web === reader, web.url?.host?.lowercased() == "gemini.google.com" else { return }
        didCommitMainFrame = true
        if pollTimer == nil {
            startDOMPolling(for: web)
        } else {
            sampleDOM(web)
        }
    }

    func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(web, error)
    }

    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(web, error)
    }

    private func navigationFailed(_ web: WKWebView, _ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        // WebKit policy cancel (102) 已在 decidePolicyFor 中自行 finish
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        if web === reader {
            finish(.failure(QuotaError("无法加载 Gemini 用量页：\(error.localizedDescription)", kind: .transient)))
        } else if web === loginWebView {
            loginWindow?.subtitle = error.localizedDescription
        }
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // 登录流程若需要弹出新窗口，在当前登录窗口中承接，防止按钮点击无响应
        if webView === loginWebView, navigationAction.targetFrame == nil,
           let url = navigationAction.request.url, url.scheme?.lowercased() == "https" {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
