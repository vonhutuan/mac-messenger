import AppKit
import Network
import WebKit

@MainActor
final class MessengerWebViewController: NSViewController,
    WKUIDelegate,
    WKNavigationDelegate,
    WKScriptMessageHandler,
    WKDownloadDelegate
{
    static let messengerURL = URL(string: "https://www.facebook.com/messages/t/")!

    private(set) var webView: WKWebView!
    private var popupControllers: [PopupWindowController] = []
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    // Resilience: sleep/wake, network monitoring, and rate-limited self-healing reloads
    private let pathMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(label: "com.local.macmessenger.network")
    private var isNetworkSatisfied = true
    private var hasSeenInitialNetworkState = false
    private var needsReloadOnNetworkRecovery = false
    private var sleepStartedAt: Date?
    private var lastAutoReloadDate: Date = .distantPast
    private var consecutiveAutoReloads = 0
    private var pendingWakeCheckTask: Task<Void, Never>?

    private static let minAutoReloadInterval: TimeInterval = 30
    private static let maxConsecutiveAutoReloads = 3
    private static let longSleepReloadThreshold: TimeInterval = 30 * 60 // 30 minutes

    var onUnreadCountChanged: ((Int) -> Void)?

    private static let cleanModeDefaultsKey = "HideFacebookTopNav"

    var isCleanModeEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.cleanModeDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.cleanModeDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.cleanModeDefaultsKey)
            applyCleanModeToWebView(newValue)
        }
    }

    override func loadView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: "messengerNotification")
        contentController.add(self, name: "messengerUnread")
        contentController.add(self, name: "messengerHealth")

        contentController.addUserScript(
            WKUserScript(
                source: InjectedScripts.notificationShimJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        contentController.addUserScript(
            WKUserScript(
                source: InjectedScripts.unreadObserverJS,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
        contentController.addUserScript(
            WKUserScript(
                source: InjectedScripts.cleanModeScript(enabled: isCleanModeEnabled),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1120, height: 760), configuration: config)
        webView.customUserAgent = InjectedScripts.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.uiDelegate = self
        webView.navigationDelegate = self
        #if compiler(>=5.8)
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        #endif

        self.view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupLifecycleObservers()
        loadMessenger()
    }

    deinit {
        pathMonitor.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Lifecycle & Connection Resilience

    private func setupLifecycleObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                self?.handleNetworkStatusChange(isSatisfied: satisfied)
            }
        }
        pathMonitor.start(queue: networkQueue)
    }

    @objc private func handleWillSleep(_ notification: Notification) {
        sleepStartedAt = Date()
        pendingWakeCheckTask?.cancel()
    }

    @objc private func handleDidWake(_ notification: Notification) {
        let sleptDuration = sleepStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        sleepStartedAt = nil
        consecutiveAutoReloads = 0

        schedulePostTransitionHealthCheck(
            delaySeconds: 3.5,
            proactiveReloadIfIdle: sleptDuration >= Self.longSleepReloadThreshold,
            reason: "systemWake"
        )
    }

    private func handleNetworkStatusChange(isSatisfied: Bool) {
        let previouslySatisfied = isNetworkSatisfied
        isNetworkSatisfied = isSatisfied

        if !hasSeenInitialNetworkState {
            hasSeenInitialNetworkState = true
            return
        }

        if !isSatisfied {
            needsReloadOnNetworkRecovery = true
            return
        }

        // Transitioned from offline -> online (or recovered after a failed load)
        if !previouslySatisfied || needsReloadOnNetworkRecovery {
            let forceReload = needsReloadOnNetworkRecovery
            needsReloadOnNetworkRecovery = false
            consecutiveAutoReloads = 0
            schedulePostTransitionHealthCheck(
                delaySeconds: 2.5,
                proactiveReloadIfIdle: forceReload,
                reason: "networkRecovered"
            )
        }
    }

    private func schedulePostTransitionHealthCheck(
        delaySeconds: Double,
        proactiveReloadIfIdle: Bool,
        reason: String
    ) {
        pendingWakeCheckTask?.cancel()
        pendingWakeCheckTask = Task { @MainActor [weak self] in
            let nanos = UInt64(delaySeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.isNetworkSatisfied else { return }
            guard self.popupControllers.isEmpty else {
                NSLog("MacMessenger: Skipping %@ check because a call popup is active.", reason)
                return
            }

            if self.webView.url == nil {
                self.loadMessenger()
                return
            }

            do {
                let result = try await self.webView.evaluateJavaScript(
                    "window.__macMessengerCheckHealthNow && window.__macMessengerCheckHealthNow()"
                )
                let dict = result as? [String: Any]
                let isHealthy = dict?["healthy"] as? Bool ?? true
                let isTyping = dict?["typing"] as? Bool ?? false

                if !isHealthy {
                    self.attemptAutoReload(reason: "\(reason)-unhealthy", bypassCooldown: true)
                } else if proactiveReloadIfIdle && !isTyping {
                    self.attemptAutoReload(reason: "\(reason)-proactiveRefresh", bypassCooldown: true)
                }
            } catch {
                // Web content context unresponsive after sleep/network change
                self.attemptAutoReload(reason: "\(reason)-jsUnresponsive", bypassCooldown: true)
            }
        }
    }

    private func attemptAutoReload(reason: String, bypassCooldown: Bool = false) {
        guard isNetworkSatisfied else {
            needsReloadOnNetworkRecovery = true
            return
        }
        guard popupControllers.isEmpty else {
            NSLog("MacMessenger: Skipping auto-reload (%@) during active call popup.", reason)
            return
        }
        guard !webView.isLoading else { return }

        let now = Date()
        if !bypassCooldown {
            if now.timeIntervalSince(lastAutoReloadDate) < Self.minAutoReloadInterval {
                return
            }
            if consecutiveAutoReloads >= Self.maxConsecutiveAutoReloads {
                NSLog("MacMessenger: Auto-reload cap reached (%d) for reason: %@", consecutiveAutoReloads, reason)
                return
            }
        }

        lastAutoReloadDate = now
        consecutiveAutoReloads += 1
        NSLog("MacMessenger: Auto-reloading (%@, attempt %d)...", reason, consecutiveAutoReloads)

        if webView.url == nil {
            loadMessenger()
        } else {
            webView.reload()
        }
    }

    // MARK: - Public Actions

    func loadMessenger() {
        consecutiveAutoReloads = 0
        webView.load(URLRequest(url: Self.messengerURL))
    }

    func reload() {
        consecutiveAutoReloads = 0
        if webView.url == nil {
            loadMessenger()
        } else {
            webView.reload()
        }
    }

    /// Clears WebKit caches, IndexedDB, and service workers while preserving login cookies.
    func clearCacheAndReload() {
        let cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
            WKWebsiteDataTypeIndexedDBDatabases,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeServiceWorkerRegistrations
        ]
        let store = webView.configuration.websiteDataStore
        store.removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor [weak self] in
                NSLog("MacMessenger: Cleared cache & IndexedDB; reloading.")
                self?.loadMessenger()
            }
        }
    }

    /// Clears all stored website data including cookies (signs out completely).
    func resetAllSessionData() {
        let store = webView.configuration.websiteDataStore
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor [weak self] in
                NSLog("MacMessenger: Reset all session data; reloading.")
                self?.loadMessenger()
            }
        }
    }

    func adjustZoom(by delta: CGFloat) {
        let next = min(max(webView.pageZoom + delta, 0.7), 2.0)
        webView.pageZoom = next
    }

    func resetZoom() {
        webView.pageZoom = 1.0
    }

    func triggerNotificationClick(jsId: String, threadHref: String = "") {
        let escapedId = jsId.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let escapedHref = threadHref.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript(
            "window.__macMessengerNotificationClicked && window.__macMessengerNotificationClicked('\(escapedId)', '\(escapedHref)');"
        )
    }

    func copyDebugInfoToPasteboard() {
        webView.evaluateJavaScript("JSON.stringify(window.__macMessengerDebugState || {}, null, 2)") { result, _ in
            let text = (result as? String) ?? "{}"
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
    }

    private func applyCleanModeToWebView(_ enabled: Bool) {
        let flag = enabled ? "true" : "false"
        webView?.evaluateJavaScript("window.__macMessengerSetCleanMode && window.__macMessengerSetCleanMode(\(flag));")
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let payload = message.body as? [String: Any] else { return }

        switch message.name {
        case "messengerNotification":
            let id = payload["id"] as? String ?? UUID().uuidString
            let title = payload["title"] as? String ?? "Messenger"
            let body = payload["body"] as? String ?? ""
            let silent = payload["silent"] as? Bool ?? false
            let threadHref = payload["threadHref"] as? String ?? ""
            NotificationBridge.shared.postNotification(
                id: id,
                title: title,
                body: body,
                silent: silent,
                threadHref: threadHref
            )

        case "messengerUnread":
            let count = payload["count"] as? Int ?? 0
            onUnreadCountChanged?(count)

        case "messengerHealth":
            let status = payload["status"] as? String ?? ""
            if status == "healthy" {
                consecutiveAutoReloads = 0
                needsReloadOnNetworkRecovery = false
            } else if status == "error" {
                let reason = payload["reason"] as? String ?? "unknown"
                let isTyping = payload["typing"] as? Bool ?? false
                if !isTyping {
                    attemptAutoReload(reason: "domError-\(reason)")
                }
            }

        default:
            break
        }
    }

    // MARK: - WKUIDelegate (Popups for Voice/Video Calls, Media Capture, File Uploads)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, shouldOpenInExternalBrowser(url: url) {
            NSWorkspace.shared.open(url)
            return nil
        }

        let popup = PopupWindowController(configuration: configuration, windowFeatures: windowFeatures) { [weak self] closed in
            self?.popupControllers.removeAll { $0 === closed }
        }
        popupControllers.append(popup)
        popup.showWindow(nil)
        popup.window?.makeKeyAndOrderFront(nil)
        return popup.webView
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        MediaPermissionHelper.handleCaptureRequest(origin: origin, type: type, decisionHandler: decisionHandler)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection

        guard let window = view.window else {
            completionHandler(nil)
            return
        }

        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    // MARK: - WKNavigationDelegate

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        NSLog("MacMessenger: WebKit content process terminated; recovering...")
        attemptAutoReload(reason: "webContentProcessTerminated", bypassCooldown: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        NSLog("MacMessenger: Provisional navigation failed: %@", error.localizedDescription)
        needsReloadOnNetworkRecovery = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        NSLog("MacMessenger: Navigation failed: %@", error.localizedDescription)
        needsReloadOnNetworkRecovery = true
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }

        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url,
           shouldOpenInExternalBrowser(url: url)
        {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    private func shouldOpenInExternalBrowser(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "about" || scheme == "blob" || scheme == "data" {
            return false
        }
        guard scheme == "http" || scheme == "https" else {
            return true
        }
        guard let host = url.host?.lowercased() else { return false }

        if host == "l.facebook.com" || host == "lm.facebook.com" || host == "l.messenger.com" {
            return true
        }

        let internalSuffixes = ["facebook.com", "messenger.com", "fbcdn.net", "fb.com", "meta.com", "accountscenter.facebook.com"]
        let isInternal = internalSuffixes.contains { host == $0 || host.hasSuffix(".\($0)") }
        return !isInternal
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let safeName = suggestedFilename.isEmpty ? "messenger-download" : suggestedFilename
        let target = uniqueDestinationURL(in: downloadsDir, filename: safeName)
        downloadDestinations[ObjectIdentifier(download)] = target
        completionHandler(target)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        if let destination = downloadDestinations.removeValue(forKey: key) {
            NotificationBridge.shared.postNotification(
                id: "download-\(UUID().uuidString)",
                title: "Download Complete",
                body: destination.lastPathComponent,
                silent: true
            )
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        NSLog("MacMessenger: Download failed: %@", error.localizedDescription)
    }

    private func uniqueDestinationURL(in directory: URL, filename: String) -> URL {
        let baseURL = directory.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        let stem = baseURL.deletingPathExtension().lastPathComponent
        let ext = baseURL.pathExtension
        var index = 1
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }
}
