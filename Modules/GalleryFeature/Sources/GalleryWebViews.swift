#if os(iOS)
import MediaKit
import CommunityUI
import TransportCore
import CommunityCore
import DesignSystemKit
import SwiftUI
import Combine
import WebKit
import OSLog

/// 在原生页面背后完成网页排版，进入时沿用相同的交互视图。
public struct GalleryWebPreparationHost: UIViewRepresentable {
    let dependencies: GalleryDependencies
    public init(dependencies: GalleryDependencies) { self.dependencies = dependencies }
    public func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        dependencies.attachPreparedWebContent(to: view)
        return view
    }
    public func updateUIView(_ view: UIView, context: Context) {
        dependencies.attachPreparedWebContent(to: view)
    }
}

/// 网页话廊的两个内容分区共用登录、导航和恢复行为。
public struct GalleryWebContentView: View {
    private let dependencies: GalleryDependencies
    private let surface: GallerySurface
    @Environment(\.appPageIsVisible) private var isVisible
    @State private var lifetime = AppPageLifetime()
    @Binding private var requestedPaperID: Int?
    @State private var destinationID: Int?

    public init(
        dependencies: GalleryDependencies, surface: GallerySurface,
        requestedPaperID: Binding<Int?> = .constant(nil)
    ) {
        self.dependencies = dependencies
        self.surface = surface
        _requestedPaperID = requestedPaperID
    }

    public var body: some View {
        let base = AppEndpoints.bit101Web.appendingPathComponent(surface.rawValue)
        let identifier = requestedPaperID ?? destinationID
        Group {
            if lifetime.retainIfVisible(isVisible) {
                GalleryWebView(
                    url: identifier.map { base.appendingPathComponent(String($0)) } ?? base
                )
                .environment(dependencies)
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .accessibilityIdentifier("gallery.web.\(surface.rawValue)")
        .onChange(of: requestedPaperID, initial: true) { _, id in
            guard let id else { return }
            destinationID = id
            requestedPaperID = nil
        }
    }
}

private struct GalleryWebView: UIViewRepresentable {
    @Environment(GalleryDependencies.self) private var dependencies
    @Environment(\.openURL) private var openURL
    let url: URL

    func makeCoordinator() -> GalleryWebCoordinator {
        dependencies.webCoordinator(
            for: url.path.hasPrefix("/paper") ? .paper : .gallery,
            openExternal: { url in openURL(url) })
    }

    func makeUIView(context: Context) -> GalleryWebContainer {
        let surface: GallerySurface = url.path.hasPrefix("/paper") ? .paper : .gallery
        let webView = dependencies.makeWebView(for: surface)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        return GalleryWebContainer(
            webView: webView, coordinator: context.coordinator, url: url,
            timing: dependencies.takeWebPresentation(for: surface))
    }

    func updateUIView(_ view: GalleryWebContainer, context: Context) {
        view.update(to: url)
    }
}

final class GalleryWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
    WKScriptMessageHandler
{
    private static let logger = Logger(subsystem: "BIT101", category: "GalleryWeb")
    let credentials: GalleryWebCredentials
    var openExternal: (URL) -> Void
    private var measurement = AppPageLoadMeasurement()
    private var entryStartedAt = Date().timeIntervalSince1970
    private var entry = 0
    private var preparing = false
    private var bootstrapEntry = -1
    private var hasCommittedDocument = false
    private var needsPerformanceScript = false
    private var performanceScript: String {
        GalleryWebRequestFactory.firstContentScript(
            entry: entry, startedAt: entryStartedAt, preparing: preparing)
    }
    private var performancePage = "gallery.web"
    private(set) var firstContentDuration: Double?
    private(set) var firstContentLocalDuration: Double?
    init(credentials: GalleryWebCredentials, openExternal: @escaping (URL) -> Void) {
        self.credentials = credentials
        self.openExternal = openExternal
    }
    private var credentialsSubscription: AnyCancellable?
    private var isShowingFailure = false
    private var credentialGeneration = 0
    private var bootstrapCookie: String?
    private var documentCookie: String?
    private var credentialsUpdateInFlight = false
    private var failedCredentialCookie: String?
    private var hasLoadedDocument = false
    private(set) var requestedURL: URL?
    private var synchronizedCookie: String?
    private var retryURL = AppEndpoints.bit101Web.appendingPathComponent("gallery")
    private weak var recoveryAlert: UIAlertController?

    func start(in webView: WKWebView, url: URL, preparing: Bool = false) {
        self.preparing = preparing
        performancePage =
            "\(url.path.hasPrefix("/paper") ? "paper" : "gallery").web"
            + (preparing ? ".preload" : "")
        measurement.record(performancePage, stage: "webview-ready")
        webView.configuration.userContentController.add(self, name: "firstContent")
        requestedURL = url
        retryURL = url
        do { try configureBootstrap(in: webView, cookie: credentials.cookie()) } catch {
            showLoadFailure(in: webView, error: error)
            return
        }
        credentialsSubscription = credentials.changes.sink { [weak self, weak webView] _ in
            guard let webView else { return }
            self?.synchronizeCredentials(in: webView)
        }
        webView.load(GalleryWebRequestFactory.request(for: url))
    }

    func present(in webView: WKWebView, url: URL, timing: GalleryWebEntryTiming? = nil) {
        if let timing {
            measurement = timing.measurement
            entryStartedAt = timing.startedAt
        }
        guard requestedURL != nil else {
            start(in: webView, url: url)
            return
        }
        preparing = false
        if timing == nil {
            measurement = AppPageLoadMeasurement()
            entryStartedAt = Date().timeIntervalSince1970
        }
        entry += 1
        firstContentDuration = nil
        firstContentLocalDuration = nil
        performancePage = "\(url.path.hasPrefix("/paper") ? "paper" : "gallery").web"
        measurement.record(performancePage, stage: "webview-ready")
        do { try configureBootstrap(in: webView, cookie: credentials.cookie()) } catch {
            showLoadFailure(in: webView, error: error)
            return
        }
        if requestedURL != url {
            update(in: webView, to: url)
        } else if isShowingFailure {
            retryLastFailure(in: webView)
        } else if hasCommittedDocument {
            webView.evaluateJavaScript(performanceScript)
        } else {
            needsPerformanceScript = true
        }
    }

    func update(in webView: WKWebView, to url: URL) {
        if requestedURL != url {
            requestedURL = url
            retryURL = url
            isShowingFailure = false
            webView.load(GalleryWebRequestFactory.request(for: url))
        }
        if synchronizedCookie != credentials.cookie() {
            synchronizeCredentials(in: webView)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction)
        async -> WKNavigationActionPolicy
    {
        if isShowingFailure, navigationAction.request.url?.absoluteString == "about:blank" {
            return .allow
        }
        if navigationAction.navigationType == .linkActivated,
            let url = navigationAction.request.url,
            ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "")
        {
            openExternal(url)
            return .cancel
        }
        if navigationAction.targetFrame?.isMainFrame != false,
            let url = navigationAction.request.url, GalleryWebRequestFactory.isTrustedPage(url)
        {
            retryURL = url
        }
        if navigationAction.navigationType == .linkActivated,
            GalleryWebRequestFactory.isTrustedPage(navigationAction.request.url)
        {
            isShowingFailure = false
        }
        guard navigationAction.targetFrame?.isMainFrame != false,
            !GalleryWebRequestFactory.isTrustedPage(navigationAction.request.url)
        else {
            return .allow
        }
        if navigationAction.navigationType == .linkActivated,
            let url = navigationAction.request.url,
            ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        {
            openExternal(url)
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil,
            GalleryWebRequestFactory.isTrustedPage(navigationAction.request.url)
        {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse)
        async -> WKNavigationResponsePolicy
    {
        if isShowingFailure, navigationResponse.response.url?.absoluteString == "about:blank" {
            return .allow
        }
        return navigationResponse.isForMainFrame
            && !GalleryWebRequestFactory.isTrustedPage(navigationResponse.response.url)
            ? .cancel : .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        if !isShowingFailure, GalleryWebRequestFactory.isTrustedPage(webView.url) {
            hasLoadedDocument = true
        }
        synchronizedCookie = nil
        synchronizeCredentials(in: webView)
    }

    private func configureBootstrap(in webView: WKWebView, cookie: String) throws {
        guard bootstrapCookie != cookie || bootstrapEntry != entry else { return }
        let script = try Self.credentialScript(cookie)
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(
            WKUserScript(
                source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(
            WKUserScript(
                source: performanceScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        bootstrapCookie = cookie
        bootstrapEntry = entry
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard firstContentDuration == nil, message.frameInfo.isMainFrame,
            GalleryWebRequestFactory.isTrustedPage(message.frameInfo.request.url),
            let body = message.body as? [String: Any], body["entry"] as? Int == entry,
            body["stage"] as? String == "content-ready",
            let documentDuration = body["documentDuration"] as? Double,
            let intervals = body["network"] as? [[Double]],
            let network = GalleryWebRequestFactory.networkDuration(
                intervals, documentDuration: documentDuration)
        else { return }
        guard network <= measurement.elapsedDuration else { return }
        firstContentDuration = measurement.record(
            performancePage, stage: preparing ? "content-prepared" : "content-ready")
        guard let total = firstContentDuration else { return }
        firstContentLocalDuration = total - network
        measurement.record(performancePage, stage: "network-wait", duration: network)
        measurement.record(
            performancePage, stage: "local-content-ready", duration: firstContentLocalDuration)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        hasCommittedDocument = true
        measurement.record(performancePage, stage: "document-commit")
        if needsPerformanceScript {
            needsPerformanceScript = false
            webView.evaluateJavaScript(performanceScript)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        documentCookie = bootstrapCookie
        hasCommittedDocument = false
    }

    private static func credentialScript(_ cookie: String) throws -> String {
        let encoded = String(decoding: try JSONEncoder().encode(cookie), as: UTF8.self)
        return """
            (() => {
                if (location.origin !== '\(AppEndpoints.bit101Web.absoluteString)') return false;
                let store = {};
                try {
                    const parsed = JSON.parse(localStorage.getItem('store') || '{}');
                    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) store =\
             parsed;
                } catch (_) {}
                if (store.fake_cookie === \(encoded)) return false;
                store.fake_cookie = \(encoded);
                localStorage.setItem('store', JSON.stringify(store));
                return true;
            })();
            """
    }

    func synchronizeCredentials(in webView: WKWebView) {
        guard !isShowingFailure else { return }
        let fakeCookie = credentials.cookie()
        guard failedCredentialCookie != fakeCookie else { return }
        let script: String
        do {
            try configureBootstrap(in: webView, cookie: fakeCookie)
            script = try Self.credentialScript(fakeCookie)
        } catch {
            showLoadFailure(in: webView, error: error)
            return
        }
        guard !credentialsUpdateInFlight, !webView.isLoading,
            GalleryWebRequestFactory.isTrustedPage(webView.url)
        else { return }
        credentialsUpdateInFlight = true
        credentialGeneration &+= 1
        let generation = credentialGeneration
        webView.evaluateJavaScript(script) { [weak self, weak webView] result, error in
            guard let self, let webView else { return }
            self.credentialsUpdateInFlight = false
            guard self.credentialGeneration == generation, !self.isShowingFailure,
                GalleryWebRequestFactory.isTrustedPage(webView.url)
            else { return }
            if self.credentials.cookie() != fakeCookie {
                self.synchronizeCredentials(in: webView)
                return
            }
            if let error {
                self.failedCredentialCookie = fakeCookie
                self.showLoadFailure(in: webView, error: error)
            } else {
                self.synchronizedCookie = fakeCookie
                let documentChanged =
                    self.documentCookie != nil && self.documentCookie != fakeCookie
                if result as? Bool == true || documentChanged {
                    self.documentCookie = fakeCookie
                    webView.reload()
                }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation?,
        withError error: Error
    ) {
        showLoadFailure(in: webView, error: error)
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?,
        withError error: Error
    ) {
        showLoadFailure(in: webView, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasLoadedDocument = false
        hasCommittedDocument = false
        showLoadFailure(in: webView, error: URLError(.networkConnectionLost))
    }

    func retryLastFailure(in webView: WKWebView) {
        isShowingFailure = false
        failedCredentialCookie = nil
        webView.load(GalleryWebRequestFactory.request(for: retryURL))
    }

    private func showLoadFailure(in webView: WKWebView, error: Error) {
        let failure = error as NSError
        guard !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled)
        else { return }
        Self.logger.error(
            "Web view failed: domain=\(failure.domain, privacy: .public) code=\(failure.code)")
        if let url = failure.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
            GalleryWebRequestFactory.isTrustedPage(url)
        {
            retryURL = url
        }
        if preparing {
            isShowingFailure = !hasLoadedDocument
            return
        }
        if hasLoadedDocument {
            guard recoveryAlert == nil else { return }
            var responder: UIResponder? = webView
            while let current = responder, !(current is UIViewController) {
                responder = current.next
            }
            guard let presenter = responder as? UIViewController,
                presenter.presentedViewController == nil
            else { return }
            let alert = UIAlertController(
                title: "话廊网页加载失败", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "继续阅读", style: .cancel))
            alert.addAction(
                UIAlertAction(title: "重新加载", style: .default) { [weak self, weak webView] _ in
                    guard let webView else { return }
                    self?.retryLastFailure(in: webView)
                })
            recoveryAlert = alert
            presenter.present(alert, animated: true)
            return
        }
        isShowingFailure = true
        let padding = Int(AppDesignSystem.Spacing.section)
        let target = retryURL.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(
                of: "<", with: "&lt;")
        webView.loadHTMLString(
            """
            <body style=\"font: \(AppDesignSystem.Typography.webBodyCSS); padding: \
            \(padding)px;\">话廊网页加载失败。<p><a href=\"\(target)\">重新加载</a></p></body>
            """,
            baseURL: nil
        )
    }
}

#endif
