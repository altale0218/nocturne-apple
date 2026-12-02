import UIKit
import WebKit

enum WebPolicy123 {
    static var searchEngine193 = "google"
    static func allowed(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme?.lowercased() == "https", c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              let host = c.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), host.contains("."), !host.contains(":"), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".lan"), !host.hasSuffix(".internal"),
              host.range(of: "^[0-9.]+$", options: .regularExpression) == nil else { return false }
        return !url.absoluteString.contains("\\") && url.absoluteString.rangeOfCharacter(from: .controlCharacters) == nil
    }
    static func address(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4096, !text.contains("\\"), text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if let url = URL(string: text), url.scheme != nil { return allowed(url) ? url : nil }
        if text.contains(".") && text.rangeOfCharacter(from: .whitespaces) == nil { return URL(string: "https://" + text).flatMap { allowed($0) ? $0 : nil } }
        guard !text.contains(":"), !text.hasPrefix("/"), !text.hasPrefix("~") else { return nil }
        let base = searchEngine193 == "bing" ? "https://www.bing.com/search" : searchEngine193 == "duckduckgo" ? "https://duckduckgo.com/" : "https://www.google.com/search"
        var query = URLComponents(string: base)!; query.queryItems = [URLQueryItem(name: "q", value: text)]; return query.url
    }
}

@available(iOS 18.4, *)
final class BrowserController: UIViewController, UITextFieldDelegate, WKNavigationDelegate, WKUIDelegate {
    private let bar = UIStackView(), field = UITextField(), host = UIView(), progress = UIProgressView()
    private let home = UIStackView(), homeScroll = UIScrollView(), note = UILabel()
    private let statusFrost = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private lazy var backButton = button("chevron.left", text("返回", "Back", "戻る", "返回"), #selector(back))
    private lazy var windowsButton = button("square.on.square", text("标签页", "Tabs", "タブ", "分頁"), #selector(showWindows))
    private lazy var menuButton = button("line.3.horizontal", text("网页菜单", "Page menu", "ページメニュー", "網頁選單"), nil)
    private let store = WKWebsiteDataStore.nonPersistent()
    private var pages: [WKWebView] = [], current: WKWebView?
    private var observation: NSKeyValueObservation?
    private var previousProgress: Float = 0
    private var pendingAddress: URL?
    private let records193: BrowserRecords193
    init(storage: SecureStorage) { records193 = BrowserRecords193(storage); super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private var language = Strings.language
    private func text(_ zh: String, _ en: String, _ ja: String, _ tw: String) -> String { language == "en" ? en : language == "ja" ? ja : language == "zh-Hant" ? tw : zh }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            refreshStatusFrost()
        }
    }

    private func refreshStatusFrost() {
        let dark = traitCollection.userInterfaceStyle == .dark
        statusFrost.effect = UIBlurEffect(style: dark ? .systemMaterialDark : .systemMaterialLight)
        statusFrost.contentView.backgroundColor = (dark ? UIColor.black : UIColor.white).withAlphaComponent(0.22)
        navigationController?.setNeedsStatusBarAppearanceUpdate()
        setNeedsStatusBarAppearanceUpdate()
    }

    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        let savedEngine = UserDefaults.standard.string(forKey: "browser.search193") ?? "google"
        WebPolicy123.searchEngine193 = ["google", "bing", "duckduckgo"].contains(savedEngine) ? savedEngine : "google"
        bar.axis = .horizontal
        bar.spacing = 8
        bar.alignment = .fill
        let backSurface = glass(backButton)
        backSurface.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let windowsSurface = glass(windowsButton)
        windowsSurface.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let address = UIStackView(arrangedSubviews: [menuButton, field])
        address.alignment = .fill
        address.spacing = 2
        address.isLayoutMarginsRelativeArrangement = true
        address.directionalLayoutMargins = .init(top: 0, leading: 5, bottom: 0, trailing: 13)
        menuButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        var menuAppearance = UIButton.Configuration.plain()
        menuAppearance.image = UIImage(systemName: "line.3.horizontal", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        menuAppearance.baseForegroundColor = .label
        menuAppearance.cornerStyle = .capsule
        menuAppearance.contentInsets = .zero
        menuButton.configuration = menuAppearance
        menuButton.layer.cornerRadius = 22
        menuButton.layer.cornerCurve = .continuous
        menuButton.clipsToBounds = true
        menuButton.showsMenuAsPrimaryAction = true
        field.placeholder = text("搜索或输入网址", "Search or enter address", "検索またはアドレス入力", "搜尋或輸入網址")
        field.accessibilityIdentifier = "browser-address"
        field.keyboardType = .webSearch
        field.returnKeyType = .go
        field.textContentType = .URL
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.clearButtonMode = .whileEditing
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.delegate = self
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for component in [backSurface, glass(address), windowsSurface] { bar.addArrangedSubview(component) }
        home.axis = .vertical
        home.spacing = 16
        let brand = UIImageView(image: UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 50, weight: .light)))
        brand.contentMode = .center
        brand.tintColor = view.tintColor
        brand.heightAnchor.constraint(equalToConstant: 64).isActive = true
        home.addArrangedSubview(brand)
        let title = UILabel()
        title.text = "Nocturne Browser"
        title.font = .preferredFont(forTextStyle: .largeTitle)
        title.adjustsFontForContentSizeCategory = true
        title.textAlignment = .center
        title.numberOfLines = 0
        home.addArrangedSubview(title)
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabel; note.numberOfLines = 0; note.textAlignment = .center
        note.text = text("网址或搜索后才联网。图库不传递照片、视频或密码。网页会收到网址、搜索词与连接信息。网页会话不持久化；你访问的页面标题、网址与收藏另外保存在应用加密资料库中，可清除历史记录。", "Network navigation starts after address or search submission. No gallery photos, videos or passwords are forwarded. Sites receive the URL, search terms and connection information. Nonpersistent web sessions use system WebKit storage, not the Private gallery cipher.", "アドレスや検索の送信後に接続します。写真・動画・パスワードは渡しません。URL・検索語・接続情報はサイトへ送信されます。非永続セッションはシステム WebKit が管理し、Private 写真の暗号化とは別です。", "輸入網址或搜尋後才連線，不傳送照片、影片或密碼。網站會收到網址、搜尋詞與連線資訊。非持久網頁工作階段由系統 WebKit 管理，並非 Private 圖庫快取加密。")
        home.addArrangedSubview(note)
        let favorites = UIButton(type: .system); favorites.setTitle(Strings.text("收藏夹 · 快速访问", "Bookmarks · Quick Access", "ブックマーク · クイックアクセス", "收藏夾 · 快速存取"), for: .normal); favorites.addTarget(self, action: #selector(favorites193), for: .touchUpInside)
        favorites.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true; home.addArrangedSubview(favorites)
        homeScroll.addSubview(home)
        host.addSubview(homeScroll)
        statusFrost.isUserInteractionEnabled = false
        statusFrost.accessibilityElementsHidden = true
        statusFrost.isHidden = true
        refreshStatusFrost()
        for item in [host, statusFrost, progress, bar] { view.addSubview(item) }
        for item in [host, progress, bar, homeScroll, home] { item.translatesAutoresizingMaskIntoConstraints = false }
        let safe = view.safeAreaLayoutGuide
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        let dock = bar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8)
        dock.priority = .init(999)
        let centeredHome = home.centerYAnchor.constraint(equalTo: homeScroll.frameLayoutGuide.centerYAnchor)
        centeredHome.priority = .defaultHigh
        let barWidth = bar.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -28)
        barWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            bar.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            bar.widthAnchor.constraint(lessThanOrEqualToConstant: 650),
            barWidth,
            bar.heightAnchor.constraint(equalToConstant: 50),
            bar.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            dock,
            progress.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            progress.topAnchor.constraint(equalTo: safe.topAnchor),
            progress.heightAnchor.constraint(equalToConstant: 2),
            homeScroll.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            homeScroll.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            homeScroll.topAnchor.constraint(equalTo: safe.topAnchor),
            homeScroll.bottomAnchor.constraint(equalTo: bar.topAnchor),
            home.centerXAnchor.constraint(equalTo: homeScroll.frameLayoutGuide.centerXAnchor),
            home.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            home.widthAnchor.constraint(lessThanOrEqualTo: homeScroll.frameLayoutGuide.widthAnchor, constant: -48),
            home.topAnchor.constraint(greaterThanOrEqualTo: homeScroll.contentLayoutGuide.topAnchor, constant: 16),
            home.bottomAnchor.constraint(equalTo: homeScroll.contentLayoutGuide.bottomAnchor, constant: -16),
            centeredHome
        ])
        let homeWidth = home.widthAnchor.constraint(equalTo: homeScroll.frameLayoutGuide.widthAnchor, constant: -48)
        homeWidth.priority = .defaultHigh
        homeWidth.isActive = true
        progress.isHidden = true
        refreshTabs()
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        statusFrost.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: safe.top + 18)
        applyBlurMask(to: statusFrost, holdUntil: max(0, safe.top - 10))
        guard let current else { return }
        current.frame = host.bounds
        let scroll = current.scrollView
        let inset = max(0, host.frame.maxY - bar.frame.minY + 8)
        let automatic = scroll.adjustedContentInset.bottom - scroll.contentInset.bottom
        let extra = max(0, inset - automatic)
        if abs(scroll.contentInset.bottom - extra) > 0.5 {
            scroll.contentInset.bottom = extra
            scroll.verticalScrollIndicatorInsets.bottom = extra
        }
    }

    private func glass(_ content: UIView) -> UIVisualEffectView {
        let surface = NativeGlass193()
        content.translatesAutoresizingMaskIntoConstraints = false
        surface.contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor)
        ])
        return surface
    }

    private func button(_ symbol: String, _ label: String, _ action: Selector?) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = label
        if let action { button.addTarget(self, action: action, for: .touchUpInside) }
        return button
    }

    private func newPage() -> WKWebView? {
        guard pages.count < 4 else { return nil }
        let config = WKWebViewConfiguration(); config.websiteDataStore = store; config.preferences.javaScriptCanOpenWindowsAutomatically = false; config.allowsAirPlayForMediaPlayback = false; config.allowsPictureInPictureMediaPlayback = false; config.mediaTypesRequiringUserActionForPlayback = .all
        let page = WKWebView(frame: host.bounds, configuration: config); page.navigationDelegate = self; page.uiDelegate = self; page.isInspectable = false; page.allowsBackForwardNavigationGestures = true
        page.isFindInteractionEnabled = true
        page.scrollView.keyboardDismissMode = .interactive
        page.scrollView.contentInsetAdjustmentBehavior = .always
        pages.append(page); select(page); return page
    }
    private func select(_ page: WKWebView) {
        guard current !== page else { return }
        current?.findInteraction?.dismissFindNavigator()
        current?.pauseAllMediaPlayback()
        current?.removeFromSuperview()
        observation = nil
        current = page
        pendingAddress = nil
        homeScroll.isHidden = true
        statusFrost.isHidden = false
        view.setNeedsLayout()
        page.frame = host.bounds
        host.addSubview(page)
        previousProgress = 0
        progress.setProgress(0, animated: false)
        updateProgress(for: page)
        observation = page.observe(\.estimatedProgress, options: [.new]) { [weak self] page, _ in
            DispatchQueue.main.async { [weak self, weak page] in
                guard let self, let page else { return }
                self.updateProgress(for: page)
            }
        }
        showCurrentAddress()
        view.setNeedsLayout()
        refreshTabs()
    }

    private func updateProgress(for page: WKWebView) {
        guard current === page else { return }
        let fraction = Float(page.estimatedProgress)
        if fraction >= 1 || (!page.isLoading && pendingAddress == nil) {
            progress.isHidden = true
            return
        }
        if progress.isHidden || fraction < previousProgress {
            previousProgress = 0
            progress.setProgress(0, animated: false)
        }
        progress.isHidden = false
        guard fraction - previousProgress >= 0.04 else { return }
        previousProgress = fraction
        progress.setProgress(fraction, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func showCurrentAddress() {
        guard !field.isFirstResponder else { return }
        field.text = (pendingAddress ?? current?.url)?.absoluteString
    }

    private func refreshTabs() {
        backButton.isEnabled = current?.canGoBack == true
        windowsButton.accessibilityValue = String(pages.count)
        menuButton.menu = browserMenu()
    }

    @objc private func showWindows() {
        guard presentedViewController == nil else { return }
        field.resignFirstResponder()
        let controller = BrowserWindowsController(pages: pages, selected: current)
        controller.selectPage = { [weak self] page in self?.select(page) }
        controller.closePage = { [weak self] page in self?.removePage(page) }
        controller.addPage = { [weak self] in self?.addTab() }
        let navigation = UINavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        navigation.navigationBar.accessibilityIdentifier = "browser-tab-sheet"
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        navigation.sheetPresentationController?.prefersGrabberVisible = true
        present(navigation, animated: true)
    }

    @objc private func addTab() {
        guard pages.count < 4 else { return }
        goHome()
        field.becomeFirstResponder()
    }

    @objc private func closeTab() {
        if let page = current { removePage(page) }
    }

    private func removePage(_ page: WKWebView) {
        page.stopLoading()
        page.pauseAllMediaPlayback()
        page.navigationDelegate = nil
        page.uiDelegate = nil
        page.removeFromSuperview()
        pages.removeAll { $0 === page }
        if current === page {
            current = nil
            if let next = pages.last { select(next) } else { goHome() }
        } else {
            refreshTabs()
        }
    }

    @objc private func goHome() {
        current?.findInteraction?.dismissFindNavigator()
        pendingAddress = nil
        current?.pauseAllMediaPlayback()
        current?.removeFromSuperview()
        current = nil
        observation = nil
        progress.isHidden = true
        homeScroll.isHidden = false
        statusFrost.isHidden = true
        field.text = ""
        refreshTabs()
    }
    @objc private func back() { current?.goBack() }
    @objc private func forward() { current?.goForward() }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard let url = WebPolicy123.address(field.text ?? ""), let page = current ?? newPage() else { return false }
        pendingAddress = url
        field.resignFirstResponder()
        showCurrentAddress()
        page.load(URLRequest(url: url))
        return true
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url.map(WebPolicy123.allowed) == true && action.targetFrame != nil ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") == true
        decisionHandler(response.canShowMIMEType && !attachment ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === current {
            pendingAddress = nil
            showCurrentAddress()
            updateProgress(for: webView)
            refreshTabs()
        }
        if let url = webView.url, WebPolicy123.allowed(url) {
            let entry = BrowserEntry193(url: url.absoluteString, title: String((webView.title ?? url.host ?? Strings.text("网页", "Web page", "ウェブページ", "網頁")).prefix(200)), visited: Date())
            records193.remember(entry)
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView, error: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView, error: error)
    }

    private func handleNavigationFailure(_ page: WKWebView, error: Error) {
        let failure = error as NSError
        guard current === page, !page.isLoading,
              !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) else { return }
        progress.isHidden = true
        pendingAddress = nil
        showCurrentAddress()
        refreshTabs()
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) { completionHandler(nil) }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    @objc private func backgrounded() { pages.forEach { $0.pauseAllMediaPlayback() } }
    private func searchEngineMenu() -> UIMenu {
        UIMenu(title: text("搜索引擎", "Search engine", "検索エンジン", "搜尋引擎"), image: UIImage(systemName: "magnifyingglass"),
               children: [("Google", "google"), ("Bing", "bing"), ("DuckDuckGo", "duckduckgo")].map { name, code in
            UIAction(title: name, state: WebPolicy123.searchEngine193 == code ? .on : .off) { [weak self] _ in
                WebPolicy123.searchEngine193 = code
                UserDefaults.standard.set(code, forKey: "browser.search193")
                self?.refreshTabs()
            }
        })
    }

    @objc private func favorites193() { openLibrary193(favorites: true) }
    private func openLibrary193(favorites: Bool) {
        let list = BrowserLibrary193(records: records193, favorites: favorites) { [weak self] entry in
            guard let self = self, let url = URL(string: entry.url), WebPolicy123.allowed(url), let page = self.current ?? self.newPage() else { return }
            page.load(URLRequest(url: url))
        }
        let nav = UINavigationController(rootViewController: list); nav.modalPresentationStyle = .pageSheet; present(nav, animated: true)
    }
    private func browserMenu() -> UIMenu {
        let pageOnly: UIMenuElement.Attributes = current?.url == nil ? .disabled : []
        func action(_ title: String, _ icon: String, _ attributes: UIMenuElement.Attributes = [],
                    _ perform: @escaping (BrowserController) -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon), attributes: attributes) { [weak self] _ in
                if let self { perform(self) }
            }
        }
        let webpage = UIMenu(options: .displayInline, children: [
            action(text("分享网页", "Share Page", "ページを共有", "分享網頁"), "square.and.arrow.up", pageOnly) { $0.sharePage() },
            action(text("添加书签", "Add Bookmark", "ブックマーク追加", "加入書籤"), "bookmark", pageOnly) { $0.bookmark() },
            action(text("在页面上查找", "Find on Page", "ページ内検索", "在頁面上尋找"), "doc.text.magnifyingglass", pageOnly) { $0.findOnPage() },
            action(text("重新载入", "Reload", "再読み込み", "重新載入"), "arrow.clockwise", pageOnly) { $0.current?.reload() },
            action(text("前进", "Forward", "進む", "前進"), "chevron.right", current?.canGoForward == true ? [] : .disabled) { $0.forward() }
        ])
        let shortcuts = UIMenu(options: .displayInline, children: [
            action(text("书签", "Bookmarks", "ブックマーク", "書籤"), "book") { $0.openLibrary193(favorites: true) },
            action(text("历史记录", "History", "履歴", "瀏覽記錄"), "clock") { $0.openLibrary193(favorites: false) },
            action(text("浏览器主页", "Browser Home", "ホーム", "瀏覽器首頁"), "house") { $0.goHome() }
        ])
        return UIMenu(children: [webpage, shortcuts, searchEngineMenu(),
            action(text("关闭全部标签并清除会话", "Close All Tabs and Clear Session", "全タブとセッションを消去", "關閉所有分頁並清除工作階段"), "trash", .destructive) { $0.clearSession() },
            action(text("退出浏览器", "Exit Browser", "ブラウザを閉じる", "離開瀏覽器"), "xmark") { $0.closeBrowser() }
        ])
    }

    private func sharePage() {
        guard let url = current?.url, WebPolicy123.allowed(url) else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = menuButton
        sheet.popoverPresentationController?.sourceRect = menuButton.bounds
        present(sheet, animated: true)
    }

    private func bookmark() {
        guard let page = current, let url = page.url, WebPolicy123.allowed(url) else { return }
        records193.favorite(BrowserEntry193(url: url.absoluteString, title: String((page.title ?? url.host ?? Strings.text("网页", "Web page", "ウェブページ", "網頁")).prefix(200)), visited: Date()))
    }

    private func findOnPage() {
        guard let page = current else { return }
        field.resignFirstResponder()
        page.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    private func clearSession() {
        let alert = UIAlertController(title: text("关闭所有标签页？", "Close All Tabs?", "全タブを閉じますか？", "關閉所有分頁？"), message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: text("关闭并清除会话", "Close and Clear Session", "閉じてセッションを消去", "關閉並清除工作階段"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            self.pages.forEach { $0.stopLoading(); $0.pauseAllMediaPlayback(); $0.navigationDelegate = nil; $0.uiDelegate = nil; $0.removeFromSuperview() }
            self.pages.removeAll()
            self.goHome()
            self.store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        })
        present(alert, animated: true)
    }
    @objc private func closeBrowser() {
        observation = nil
        pages.forEach { $0.stopLoading(); $0.pauseAllMediaPlayback(); $0.navigationDelegate = nil; $0.uiDelegate = nil; $0.removeFromSuperview() }
        pages.removeAll(); current = nil
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        dismiss(animated: true)
    }
    deinit { NotificationCenter.default.removeObserver(self); pages.forEach { $0.stopLoading(); $0.navigationDelegate = nil; $0.uiDelegate = nil } }
}

@available(iOS 18.4, *)
private final class BrowserWindowsController: UITableViewController {
    private var pages: [WKWebView]
    private weak var selected: WKWebView?
    var selectPage: ((WKWebView) -> Void)?
    var closePage: ((WKWebView) -> Void)?
    var addPage: (() -> Void)?

    init(pages: [WKWebView], selected: WKWebView?) {
        self.pages = pages
        self.selected = selected
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Strings.text("标签页", "Tabs", "タブ", "分頁")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.dismiss(animated: true) { self.addPage?() }
        })
        navigationItem.rightBarButtonItem?.accessibilityIdentifier = "browser-add-tab"
        refreshAddButton()
    }

    private func refreshAddButton() {
        navigationItem.rightBarButtonItem?.isEnabled = pages.count < 4
        guard pages.isEmpty else {
            tableView.backgroundView = nil
            return
        }
        var empty = UIContentUnavailableConfiguration.empty()
        empty.image = UIImage(systemName: "square.on.square")
        let title = Strings.text("没有打开的标签页", "No Open Tabs", "開いているタブがありません", "沒有開啟的分頁")
        empty.text = title
        let emptyView = UIContentUnavailableView(configuration: empty)
        emptyView.isAccessibilityElement = true
        emptyView.accessibilityLabel = title
        emptyView.accessibilityIdentifier = "browser-no-open-tabs"
        tableView.backgroundView = emptyView
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { pages.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let page = pages[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "browser-window") ?? UITableViewCell(style: .default, reuseIdentifier: "browser-window")
        var content = cell.defaultContentConfiguration()
        content.image = UIImage(systemName: "globe")
        content.text = page.title ?? page.url?.host ?? Strings.text("新标签页", "New Tab", "新規タブ", "新增分頁")
        content.secondaryText = page.url?.host
        cell.contentConfiguration = content
        cell.accessoryType = selected === page ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let page = pages[indexPath.row]
        dismiss(animated: true) { self.selectPage?(page) }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let page = pages[indexPath.row]
        let close = UIContextualAction(style: .destructive, title: Strings.text("关闭", "Close", "閉じる", "關閉")) { [weak self] _, _, complete in
            guard let self, let row = self.pages.firstIndex(where: { $0 === page }) else { complete(false); return }
            self.pages.remove(at: row)
            self.closePage?(page)
            tableView.deleteRows(at: [IndexPath(row: row, section: 0)], with: .automatic)
            self.refreshAddButton()
            complete(true)
        }
        return UISwipeActionsConfiguration(actions: [close])
    }
}

/// No JavaScript bridge, vault credential, arbitrary file URL or gallery media is exposed to WebKit.
final class BrowserRecords193 {
    private let storage: SecureStorage, lease: Int?
    private let queue = DispatchQueue(label: "com.nocturne.browser-records193", qos: .utility)
    init(_ storage: SecureStorage) { self.storage = storage; lease = try? storage.resourceLease193() }
    func entries(favorites: Bool) -> [BrowserEntry193] {
        guard let lease = lease else { return [] }; return (try? storage.browserEntries193(favorites: favorites, lease: lease)) ?? []
    }
    func remember(_ entry: BrowserEntry193) { write(entry, favorite: false) }
    func favorite(_ entry: BrowserEntry193, completion: ((Result<Void, Error>) -> Void)? = nil) { write(entry, favorite: true, completion: completion) }
    private func write(_ entry: BrowserEntry193, favorite: Bool, completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard let lease = lease else { completion?(.failure(StorageError.locked)); return }
        queue.async {
            let result: Result<Void, Error> = Result { try self.storage.saveBrowserEntry193(entry, favorite: favorite, lease: lease) }
            if let completion = completion { DispatchQueue.main.async { completion(result) } }
        }
    }
    func clear(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let lease = lease else { completion(.failure(StorageError.locked)); return }
        queue.async { let result: Result<Void, Error> = Result { try self.storage.clearBrowserHistory193(lease: lease) }; DispatchQueue.main.async { completion(result) } }
    }
}
@available(iOS 18.4, *)
private final class BrowserLibrary193: UITableViewController, UISearchResultsUpdating {
    private let records: BrowserRecords193, favorites: Bool, open: (BrowserEntry193) -> Void
    private var entries: [BrowserEntry193] = []
    private var filtered: [BrowserEntry193] = []
    private let search = UISearchController(searchResultsController: nil)
    init(records: BrowserRecords193, favorites: Bool, open: @escaping (BrowserEntry193) -> Void) {
        self.records = records; self.favorites = favorites; self.open = open; super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = favorites ? Strings.text("书签", "Bookmarks", "ブックマーク", "書籤")
                          : Strings.text("历史记录", "History", "履歴", "瀏覽記錄")
        entries = records.entries(favorites: favorites)
        navigationController?.navigationBar.prefersLargeTitles = true
        search.obscuresBackgroundDuringPresentation = false
        search.searchResultsUpdater = self
        search.searchBar.placeholder = favorites ? Strings.text("搜索书签", "Search bookmarks", "ブックマークを検索", "搜尋書籤")
                                                 : Strings.text("搜索历史记录", "Search history", "履歴を検索", "搜尋瀏覽記錄")
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        if !favorites { navigationItem.rightBarButtonItem = UIBarButtonItem(title: Strings.text("清除", "Clear", "消去", "清除"), style: .plain, target: self, action: #selector(clear)) }
        updateSearchResults(for: search)
    }

    func updateSearchResults(for searchController: UISearchController) {
        let query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        filtered = query.isEmpty ? entries : entries.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.url.localizedCaseInsensitiveContains(query)
        }
        if filtered.isEmpty {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = UIImage(systemName: query.isEmpty ? (favorites ? "book" : "clock") : "magnifyingglass")
            empty.text = query.isEmpty ? Strings.text("暂无内容", "No Items", "項目がありません", "暫無內容")
                                       : Strings.text("无搜索结果", "No Results", "検索結果がありません", "沒有搜尋結果")
            contentUnavailableConfiguration = empty
        } else {
            contentUnavailableConfiguration = nil
        }
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { filtered.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil), entry = filtered[indexPath.row]
        cell.textLabel?.text = entry.title; cell.detailTextLabel?.text = URL(string: entry.url)?.host; cell.imageView?.image = UIImage(systemName: favorites ? "star" : "clock"); return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let entry = filtered[indexPath.row]; dismiss(animated: true) { self.open(entry) }
    }
    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard !favorites else { return nil }; let entry = filtered[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in UIMenu(children: [UIAction(title: Strings.text("添加收藏夹", "Add to Bookmarks", "ブックマークに追加", "加入收藏夾"), image: UIImage(systemName: "star")) { _ in self.records.favorite(entry) { result in self.result193(result, success: Strings.text("已加入收藏夹", "Added to Bookmarks", "ブックマークに追加しました", "已加入收藏夾")) } }]) }
    }
    private func result193(_ result: Result<Void, Error>, success: String) {
        let title: String
        switch result { case .success: title = success; case .failure: title = Strings.text("记录保存失败，请确认应用仍处于解锁状态。", "Could not save. Keep the app unlocked and try again.", "保存できませんでした。アプリのロックを解除して再試行してください。", "無法儲存，請確認應用程式仍處於解鎖狀態。") }
        guard !title.isEmpty, view.window != nil else { return }
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert); alert.addAction(UIAlertAction(title: Strings.text("好", "OK", "OK", "好"), style: .default)); present(alert, animated: true)
    }
    @objc private func close() { dismiss(animated: true) }
    @objc private func clear() {
        let alert = UIAlertController(title: Strings.text("清除浏览历史？", "Clear browsing history?", "閲覧履歴を消去しますか？", "清除瀏覽記錄？"), message: Strings.text("收藏夹与网页当前会话保留。", "Bookmarks and the current web session are kept.", "ブックマークと現在のウェブセッションは保持されます。", "保留收藏夾和目前的網頁工作階段。"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: Strings.text("取消", "Cancel", "キャンセル", "取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: Strings.text("清除", "Clear", "消去", "清除"), style: .destructive) { _ in self.records.clear { result in
            if case .success = result { self.entries = []; self.updateSearchResults(for: self.search) }
            else { self.result193(result, success: "") }
        } })
        present(alert, animated: true)
    }
}
