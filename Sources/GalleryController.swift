import UIKit
import Photos
#if !NOCTURNE_LEGACY
import PhotosUI
#endif
import AVFoundation

final class GalleryController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate, UITabBarControllerDelegate {
    let repository: PhotoRepository, storage: SecureStorage, clock: SessionClock
    let layout = GalleryLayout(), panel = PreparationPanel()
    private(set) var collection: UICollectionView!
    private let titleLabel = UILabel()
    private let statusFrost = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let gridViewport = UIView()
    private let headerChrome = GalleryHeaderChrome()
    private let returnViewport = UIView()

    private lazy var navButton = Theme.button("line.3.horizontal", target: self, action: #selector(navigate))
    private lazy var moreButton: UIButton = {
        let button = NativeMoreButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.addTarget(self, action: #selector(chooseMode), for: .touchUpInside)
        button.onOpeningChanged = { [weak self] opening in
            guard let self else { return }
            self.openingMore = opening
            if opening {
                self.previews.values.forEach { $0.pause() }
            } else if self.galleryVisible {
                for (id, player) in self.previews where !self.previewSeeking.contains(id) { player.play() }
                self.updatePreviews()
            }
        }
        return button
    }()
    private var openingMore = false
    private lazy var selectionMore = Theme.button("checkmark.circle", target: self, action: #selector(chooseMode))
    private let foreground = UIView()
    private weak var drawerDismissControl: UIControl?
    private var shown: [MediaAsset193] = []
    private var filter = "all"
    private var collectionFilter341 = "favorite"
    private let dock341 = UITabBarController()
    private let dockTouch341 = GalleryDockTouchSurface341()
    private var movingRank = false
    private weak var rankConfirm: UIAlertAction?
    @objc private func validateRank(_ field: UITextField) {
        let rank = Int(field.text ?? "") ?? 0
        rankConfirm?.isEnabled = rank > 0 && rank <= shown.count
    }
    private let collectionTabs341 = UISegmentedControl(items: [])
    private let morePage341 = UIScrollView()
    private var sortingTitles: [String] { [Strings.text("拍摄时间 · 新到旧", "Capture date · newest first", "撮影日 · 新しい順", "拍攝日期 · 由新到舊"), Strings.text("拍摄时间 · 旧到新", "Capture date · oldest first", "撮影日 · 古い順", "拍攝日期 · 由舊到新"), Strings.text("最多观看", "Most viewed", "閲覧回数順", "最多觀看"), Strings.text("名称 A–Z", "Name A–Z", "名前 A–Z", "名稱 A–Z"), Strings.text("最新导入", "Recently imported", "最近読み込んだ順", "最近匯入")] }
    private var sidebar193: UIView?
    private var draggingDrawer = false
    private var closingDrawerInteractively = false
    private var sidebarRows193: [(String, String, () -> Void)] = []
    private var pinchPreset193 = 1
    private var pinchFinishedAt: TimeInterval = 0
    private var gridPinch: UIPinchGestureRecognizer?
    private var pinchAnchor193: IndexPath?
    private var pinchOffset193: CGFloat = 0
    private var selecting193 = false, deleting193 = false
    private var selected193 = Set<String>()
    private var previews: [String: AVPlayer] = [:], requesting = Set<String>()
    private var display: CADisplayLink?

    private var lastFrame: CFTimeInterval = 0
    private var previewScheduled = false
    private var wantedPreviewIDs = Set<String>()
    private var layerObservers: [String: NSKeyValueObservation] = [:]
    private var galleryVisible = false
    private let scrollRail = GalleryScrollRail()
    private let scrollThumb = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let scrollGrip = UIImageView(image: UIImage(systemName: "chevron.up.chevron.down"))
    private let scrollDate = UILabel()
    private let scrollDateMaterial = NativeGlass193()
    private let scrollDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
    private var placedInsets193 = false
    #if !NOCTURNE_LEGACY
    private var analysisScheduled = false
    #endif
    private var videoWatermarkTick: CFTimeInterval = 0
    private var cycleStarted: [String: CFTimeInterval] = [:]
    private var previewSeeking = Set<String>()
    var locked: (() -> Void)?
    var openPrivate193: (() -> Void)?
    var importPrivate199: ((UIViewController, [MediaAsset193]) -> Void)?
    init(repository: PhotoRepository, storage: SecureStorage, clock: SessionClock) { self.repository = repository; self.storage = storage; self.clock = clock; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(foreground)
        foreground.isOpaque = true
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear; collection.alwaysBounceVertical = true
        collection.contentInsetAdjustmentBehavior = .never; collection.showsHorizontalScrollIndicator = false; collection.showsVerticalScrollIndicator = false
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(resizeGrid193(_:)))
        gridPinch = pinch
        collection.addGestureRecognizer(pinch)
        let reorder = UILongPressGestureRecognizer(target: self, action: #selector(reorder(_:)))
        reorder.minimumPressDuration = 0.32
        reorder.delegate = self
        collection.addGestureRecognizer(reorder)
        collection.dataSource = self; collection.delegate = self; collection.prefetchDataSource = self; collection.allowsMultipleSelection = true
        collection.register(MediaCell.self, forCellWithReuseIdentifier: MediaCell.reuse)
        collection.register(CaptureDayHeader199.self, forSupplementaryViewOfKind: GalleryLayout.dayHeader, withReuseIdentifier: GalleryLayout.dayHeader)
        gridViewport.clipsToBounds = true
        foreground.addSubview(gridViewport)
        gridViewport.addSubview(collection)
        returnViewport.clipsToBounds = true
        returnViewport.isUserInteractionEnabled = false
        foreground.addSubview(returnViewport)
        if #available(iOS 26, *) {
            collection.topEdgeEffect.isHidden = true
            collection.bottomEdgeEffect.isHidden = true
        }
        scrollThumb.layer.cornerRadius = 14
        scrollThumb.clipsToBounds = true
        scrollThumb.transform = CGAffineTransform(scaleX: 0.82, y: 0.82)
        scrollThumb.layer.borderWidth = 1 / UIScreen.main.scale
        scrollThumb.layer.borderColor = UIColor.separator.cgColor
        scrollGrip.tintColor = .label
        scrollGrip.contentMode = .center
        scrollThumb.contentView.addSubview(scrollGrip)
        scrollThumb.isUserInteractionEnabled = false
        scrollRail.addSubview(scrollThumb)
        scrollRail.handle = scrollThumb
        let scrub = UILongPressGestureRecognizer(target: self, action: #selector(scrubGallery193(_:)))
        scrub.minimumPressDuration = 0
        scrub.numberOfTouchesRequired = 1
        scrollRail.addGestureRecognizer(scrub)
        scrollDate.backgroundColor = .clear
        scrollDateMaterial.isUserInteractionEnabled = false
        scrollDate.textColor = .label
        scrollDate.font = .preferredFont(forTextStyle: .footnote)
        scrollDate.adjustsFontSizeToFitWidth = true
        scrollDate.textAlignment = .center
        scrollDate.layer.cornerRadius = 8
        scrollDate.clipsToBounds = true
        scrollDateMaterial.isHidden = true
        foreground.addSubview(scrollRail)
        scrollDateMaterial.contentView.addSubview(scrollDate)
        foreground.addSubview(scrollDateMaterial)
        statusFrost.isUserInteractionEnabled = false
        foreground.addSubview(statusFrost)
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.65
        titleLabel.accessibilityTraits.insert(.header)
        foreground.addSubview(headerChrome)
        headerChrome.addSubview(titleLabel)
        for button in [navButton, moreButton, selectionMore] {
            button.layer.cornerRadius = 24
            if #available(iOS 15, *) {
                var configuration = UIButton.Configuration.plain()
                if #available(iOS 26, *) { configuration = .glass() }
                configuration.image = button.image(for: .normal)
                configuration.cornerStyle = .capsule
                button.configuration = configuration
            }
            headerChrome.addSubview(button)
        }
        installGalleryDock341()
        foreground.addSubview(panel)
        repository.changed = { [weak self] in
            self?.reload()
            #if !NOCTURNE_LEGACY
            self?.scheduleDuplicateAnalysis()
            #endif
        }
        repository.progress = { [weak self] value, message in self?.panel.update(value, message: message) }
        applyTheme(); reload()
        NotificationCenter.default.addObserver(self, selector: #selector(enteredForeground), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        foreground.bounds = view.bounds
        foreground.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let safe = view.safeAreaInsets
        let collectionPage = filter == "favorite" || filter == "star"
        let headerBottom = safe.top + (collectionPage ? 126 : 72)
        headerChrome.frame = CGRect(x: 0, y: 0, width: view.bounds.width,
                                    height: safe.top + (collectionPage ? 116 : 51))
        let switchWidth = min(260, max(0, view.bounds.width - safe.left - safe.right - 44))
        collectionTabs341.frame = CGRect(x: (view.bounds.width - switchWidth) / 2,
                                          y: safe.top + 62, width: switchWidth, height: 47)
        dockTouch341.frame = foreground.bounds
        dock341.view.frame = dockTouch341.bounds
        morePage341.frame = CGRect(x: safe.left, y: 0,
                                   width: max(0, view.bounds.width - safe.left - safe.right), height: view.bounds.height)
        morePage341.contentInset = UIEdgeInsets(top: headerBottom, left: 0, bottom: safe.bottom + 76, right: 0)
        let right = view.bounds.width - safe.right - 16
        let titleLeft = safe.left + (selecting193 ? 128 : 16)
        let actionTop = safe.top + 3
        moreButton.frame = CGRect(x: right - 48, y: actionTop, width: 48, height: 48)
        selectionMore.frame = CGRect(x: safe.left + 70, y: actionTop, width: 48, height: 48)
        navButton.frame = CGRect(x: safe.left + 14, y: actionTop, width: 48, height: 48)
        let titleRight = moreButton.frame.minX
        titleLabel.frame = CGRect(x: titleLeft, y: actionTop, width: max(1, titleRight - titleLeft - 10), height: 48)
        let isPad = traitCollection.userInterfaceIdiom == .pad
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        statusFrost.frame = CGRect(x: 0, y: 0, width: view.bounds.width,
                                   height: safe.top + (isPad ? 24 : 68))
        applyBlurMask(to: statusFrost, holdUntil: max(0, safe.top - (isPad ? 6 : 18)))
        CATransaction.commit()

        let previousTop = collection.contentInset.top, atTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        gridViewport.frame = CGRect(x: safe.left, y: 0,
                                    width: max(0, view.bounds.width - safe.left - safe.right),
                                    height: view.bounds.height)
        returnViewport.frame = CGRect(x: safe.left, y: safe.top, width: gridViewport.bounds.width,
                                      height: max(0, view.bounds.height - safe.top))
        collection.frame = gridViewport.bounds
        collection.contentInset.top = (isPad || collectionPage) ? headerBottom : safe.top + 42
        collection.contentInset.bottom = safe.bottom + (selecting193 ? 12 : 76)
        collection.scrollIndicatorInsets = UIEdgeInsets(top: collection.contentInset.top, left: 0, bottom: safe.bottom, right: 0)
        if !placedInsets193 || atTop { collection.contentOffset.y = -collection.contentInset.top }
        else if previousTop != collection.contentInset.top { collection.contentOffset.y += previousTop - collection.contentInset.top }
        placedInsets193 = true
        let railTop = headerBottom + 12
        scrollRail.frame = CGRect(x: view.bounds.width - safe.right - 34, y: railTop, width: 34,
                                  height: max(0, view.bounds.height - safe.bottom - railTop - 12))
        updateScrollRail193()
        panel.restore(in: foreground)
        if let overlay = sidebar193 {
            overlay.frame = view.bounds
            overlay.subviews.first?.frame = CGRect(x: 0, y: 0, width: drawerWidth193, height: view.bounds.height)
            if (overlay.isUserInteractionEnabled || presentedViewController is GallerySubpageNavigation) && !draggingDrawer { foreground.transform = CGAffineTransform(translationX: drawerWidth193, y: 0) }
        }
    }
    private var drawerWidth193: CGFloat {
        let maximum: CGFloat = traitCollection.userInterfaceIdiom == .pad ? 320 : 360
        return min(maximum, view.bounds.width * 0.74)
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer === collection.panGestureRecognizer
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UILongPressGestureRecognizer {
            return filter == "star" && !selecting193 && !pinchInProgress
        }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: view)
        return !selecting193 && abs(velocity.x) > abs(velocity.y) && (sidebar193 == nil ? velocity.x > 0 : velocity.x < 0)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        galleryVisible = true
        applyTheme()
        startMotion()
        updatePreviews()
        for case let cell as MediaCell in collection.visibleCells { applySyncBadge(to: cell, id: cell.represented) }
    }
    #if !NOCTURNE_LEGACY
    private var offeredAlbumRecovery = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleDuplicateAnalysis()
        guard !offeredAlbumRecovery, !storage.envelope.privateMode,
              let peer = InterruptedAlbumSync.peer(in: storage), presentedViewController == nil else { return }
        offeredAlbumRecovery = true
        let prompt = UIAlertController(
            title: Strings.text("继续上次的相册同步？", "Resume the last photo sync?", "前回の写真同期を再開しますか？", "繼續上次的相簿同步？"),
            message: Strings.text("会重新验证已配对设备，核对仍需传输的原件。", "The paired device and remaining originals will be checked again.", "登録済みのデバイスと残りの原本を再確認します。", "會重新驗證已配對裝置並核對仍待傳送的原件。"),
            preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: Strings.text("稍后", "Later", "後で", "稍後"), style: .cancel))
        prompt.addAction(UIAlertAction(title: Strings.text("继续", "Resume", "再開", "繼續"), style: .default) { [weak self] _ in
            guard let self else { return }
            let page = AppleAlbumSyncController(storage: self.storage, resumePeer: peer)
            self.presentSubpage(GallerySubpageNavigation(rootViewController: page))
        })
        present(prompt, animated: true)
    }

    private func scheduleDuplicateAnalysis() {
        guard !storage.envelope.privateMode, !analysisScheduled else { return }
        analysisScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.analysisScheduled = false
            guard self.view.window != nil, UIApplication.shared.applicationState == .active,
                  let lease = try? self.storage.resourceLease193() else { return }
            AppleDuplicateReviewTask.startAutomatic(storage: self.storage, lease: lease)
        }
    }
    #endif
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); galleryVisible = false; stopRailMotion(restore: false); stopMotion(); previews.values.forEach { $0.pause() } }
    deinit { display?.invalidate(); NotificationCenter.default.removeObserver(self) }
    private var dark: Bool {
        switch storage.state.settings.appearance { case .dark: return true; case .light: return false; case .system: if #available(iOS 13, *) { return (viewIfLoaded?.window?.traitCollection ?? traitCollection).userInterfaceStyle == .dark }; return false }
    }
    func applyTheme() {
        let appearance = storage.state.settings.appearance
        overrideUserInterfaceStyle = appearance == .system ? .unspecified : appearance == .dark ? .dark : .light

        let accent = Theme.accent(storage.state.settings.accentHex)
        view.tintColor = accent
        dock341.tabBar.tintColor = accent
        panel.progress.progressTintColor = accent
        refreshThemeColors()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if isViewLoaded, traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            refreshThemeColors()
        }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        dark ? .lightContent : .darkContent
    }

    private func refreshHeaderContrast() {
        let text = Theme.text(dark)
        titleLabel.textColor = text
        for button in [navButton, moreButton, selectionMore] {
            button.tintColor = text
        }
        setNeedsStatusBarAppearanceUpdate()
    }

    private func refreshThemeColors() {
        view.backgroundColor = Theme.background(dark)
        refreshHeaderContrast()
        let base = Theme.background(dark)
        for button in [navButton, moreButton, selectionMore] {
            if #available(iOS 26, *) { button.backgroundColor = .clear }
            else { button.backgroundColor = base.withAlphaComponent(0.68) }
        }
        foreground.backgroundColor = base
        sidebar193?.subviews.first?.backgroundColor = base
        drawerDismissControl?.backgroundColor = UIColor.black.withAlphaComponent(dark ? 0.16 : 0.06)
        if storage.state.settings.mode != .tiles {
            storage.update { $0.settings.mode = .tiles }
            try? storage.save()
        }
        let p = storage.state.settings
        layout.square = p.squareTiles
        layout.sizePreset = p.sizePreset
        layout.names = false
        collection.visibleCells.forEach { $0.transform = .identity; $0.layer.transform = CATransform3DIdentity }

    }
    func reload() {
        stopRailMotion(restore: false)
        if movingRank { collection.cancelInteractiveMovement(); movingRank = false }
        if filter == "star" || filter == "favorite" { collectionFilter341 = filter }
        let tab = filter == "videos" ? 1 : (filter == "star" || filter == "favorite") ? 2
            : (filter == "more341" || filter.hasPrefix("folder:")) ? 3 : 0
        if dock341.selectedIndex != tab { dock341.selectedIndex = tab }
        let records = storage.state.records
        for (index, title) in [Strings.all, Strings.videos, galleryCollectionTitle341, galleryMoreTitle341].enumerated() {
            dock341.viewControllers?.first(where: { $0.tabBarItem.tag == index })?.tabBarItem.title = title
        }
        collectionTabs341.setTitle(favoriteTitle341, forSegmentAt: 0)
        collectionTabs341.setTitle(rankingTitle341, forSegmentAt: 1)
        gridViewport.isHidden = filter == "more341"
        morePage341.isHidden = filter != "more341"
        moreButton.isHidden = filter == "more341"
        collectionTabs341.isHidden = (filter != "favorite" && filter != "star") || selecting193
        collectionTabs341.selectedSegmentIndex = filter == "star" ? 1 : 0
        dockTouch341.isHidden = selecting193
        if filter == "more341" {
            titleLabel.text = galleryMoreTitle341
            shown.removeAll()
            collection.reloadData()
            rebuildMore341()
            selectionHeader193()
            updatePreviews()
            return
        }
        let folder = filter.hasPrefix("folder:") ? String(filter.dropFirst(7)) : nil
        shown = repository.assets.filter { asset in
            if let folder = folder { return records[asset.localIdentifier]?.folder == folder }
            switch filter { case "photos": return asset.mediaType == .image; case "videos": return asset.mediaType == .video; case "favorite": return records[asset.localIdentifier]?.favorite == true; case "star": return records[asset.localIdentifier]?.favorite == true; default: return true }
        }
        if filter == "star" {
            let order = GalleryRules122.ranking(shown.map(\.localIdentifier), records: records)
            let byID = Dictionary(uniqueKeysWithValues: shown.map { ($0.localIdentifier, $0) })
            shown = order.compactMap { byID[$0] }
        }
        let settings = storage.state.settings
        let sort = settings.sortGallery199 ?? 0
        if filter != "star" {
            switch sort {
            case 1: shown.sort { ($0.creationDate ?? .distantFuture) < ($1.creationDate ?? .distantFuture) }
            case 2: shown.sort { (records[$0.localIdentifier]?.views ?? 0) > (records[$1.localIdentifier]?.views ?? 0) }
            case 3:
                shown = shown.map { asset -> (MediaAsset193, String) in
                    let filename = asset.native.flatMap { PHAssetResource.assetResources(for: $0).first?.originalFilename }
                    return (asset, filename ?? asset.encrypted?.parts.first?.filename ?? asset.localIdentifier)
                }.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map { $0.0 }
            case 4:
                shown = shown.map { asset -> (MediaAsset193, Date) in
                    #if compiler(>=6.2)
                    if #available(iOS 26, *), let date = asset.native?.addedDate { return (asset, date) }
                    #endif
                    return (asset, asset.encrypted?.imported ?? asset.creationDate ?? .distantPast)
                }.sorted { $0.1 > $1.1 }.map { $0.0 }
            default: shown.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            }
        }
        var days: [Int: String] = [:]
        if (settings.groupDates199 ?? true) && filter != "star" && sort < 2 {
            let calendar = Calendar.current
            var previous: Date?
            let formatter = DateFormatter()
            formatter.locale = Strings.locale
            formatter.setLocalizedDateFormatFromTemplate("yMdEEEE")
            for (index, item) in shown.enumerated() {
                let day = item.creationDate.map { calendar.startOfDay(for: $0) }
                if index == 0 || day != previous {
                    if let day = day { days[index] = calendar.isDateInToday(day) ? Strings.text("今天", "Today", "今日", "今天") : calendar.isDateInYesterday(day) ? Strings.text("昨天", "Yesterday", "昨日", "昨天") : formatter.string(from: day) }
                    else { days[index] = Strings.text("拍摄日期未知", "Capture date unknown", "撮影日不明", "拍攝日期未知") }
                }
                previous = day
            }
        }
        layout.dayStarts = days
        layout.ratios = shown.map { CGFloat(max(1, $0.pixelWidth)) / CGFloat(max(1, $0.pixelHeight)) }
        titleLabel.text = ["all": Strings.text("图库", "Library", "ライブラリ", "圖庫"), "photos": Strings.photos, "videos": Strings.videos, "favorite": Strings.text("喜爱", "Favorites", "お気に入り", "喜愛"), "star": Strings.text("排行榜", "Ranking", "ランキング", Strings.text("排行榜", "Ranking", "ランキング", "排行榜"))][filter]
        if filter == "favorite" || filter == "star" { titleLabel.text = galleryCollectionTitle341 }
        if let folder = folder { titleLabel.text = folder }
        selected193.formIntersection(Set(shown.map(\.localIdentifier)))
        collection.reloadData(); selectionHeader193(); updatePreviews()
    }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { shown.count }
    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: GalleryLayout.dayHeader, for: indexPath) as! CaptureDayHeader199
        header.title.text = layout.dayStarts[indexPath.item]
        header.title.textColor = Theme.text(dark)
        return header
    }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MediaCell.reuse, for: indexPath) as! MediaCell
        let asset = shown[indexPath.item], id = asset.localIdentifier, record = storage.state.records[id], p = storage.state.settings
        cell.selection193(active: selecting193, selected: selected193.contains(id))
        if selecting193 && selected193.contains(id) { collectionView.selectItem(at: indexPath, animated: false, scrollPosition: []) }
        else { collectionView.deselectItem(at: indexPath, animated: false) }
        cell.represented = id; cell.showName = false; cell.contentView.layer.cornerRadius = layout.square ? (p.roundedSquare ? 6 : 0) : 9; cell.image.contentMode = layout.square ? .scaleAspectFill : .scaleAspectFit; cell.name.textColor = Theme.text(dark)
        cell.name.text = nil
        cell.rankTarget.isHidden = selecting193 || filter != "star"
        cell.rankTarget.accessibilityLabel = Strings.text("移至指定名次", "Move to rank", "順位を指定", "移至指定名次")
        cell.rankTarget.accessibilityValue = "\(indexPath.item + 1)"
        cell.rankTarget.removeTarget(self, action: #selector(chooseRank(_:)), for: .touchUpInside)
        cell.rankTarget.addTarget(self, action: #selector(chooseRank(_:)), for: .touchUpInside)
        var facts: [String] = []
        if filter == "star" { facts.append("#\(indexPath.item + 1)") }
        if p.showDuration && asset.mediaType == .video { facts.append(time(previews[id]?.currentTime().seconds ?? 0) + " / " + time(asset.duration)) }
        if p.showViews { facts.append("\(record?.views ?? 0)×") }
        cell.facts.text = facts.joined(separator: " · "); cell.facts.isHidden = facts.isEmpty
        cell.protectedBadge193.isHidden = !storage.envelope.privateMode || asset.encrypted == nil
        applySyncBadge(to: cell, id: id)
        cell.videoIcon.isHidden = asset.mediaType != .video
        bind(cell, player: previews[id], id: id)
        cell.accessibilityLabel = cell.name.text; cell.accessibilityTraits = .button
        return cell
    }

    private func applySyncBadge(to cell: MediaCell, id: String) {
        let synced = !storage.envelope.privateMode && storage.state.sharedAlbumFingerprints?[id]?.isEmpty == false
        cell.syncBadge.isHidden = !synced
        if synced { cell.configureSyncBadge(received: storage.state.receivedAlbumIdentifiers?.contains(id) == true) }
        cell.accessibilityValue = synced ? "已同步" : nil
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard !pinchInProgress, !deleting193, shown.indices.contains(indexPath.item) else {
            collectionView.deselectItem(at: indexPath, animated: false)
            return
        }
        let asset = shown[indexPath.item]
        if selecting193 { selected193.insert(asset.localIdentifier); (collectionView.cellForItem(at: indexPath) as? MediaCell)?.selection193(active: true, selected: true); selectionHeader193(); return }
        collectionView.deselectItem(at: indexPath, animated: false)
        storage.update { state in var record = state.records[asset.localIdentifier] ?? MediaRecord(); record.viewed(); state.records[asset.localIdentifier] = record }
        GalleryWorkBudget.prioritizeInteraction(for: 1.5)
        let viewer = ViewerController(assets: shown, selected: indexPath.item, repository: repository, storage: storage, clock: clock, initialPreviewReady: (collection.cellForItem(at: indexPath) as? MediaCell)?.videoLayer.isReadyForDisplay == true)
        viewer.addPrivate199 = importPrivate199
        viewer.modalPresentationStyle = .overFullScreen
        if let cell = collection.cellForItem(at: indexPath) as? MediaCell, let window = cell.window {
            viewer.openingFrame199 = cell.image.convert(cell.image.bounds, to: window)
            viewer.openingImage199 = cell.image.image
        }
        viewer.returnFrame199 = { [weak self] id, destination in
            guard let self = self, let index = self.shown.firstIndex(where: { $0.localIdentifier == id }),
                  let window = self.collection.window else { return nil }
            let path = IndexPath(item: index, section: 0)
            if let cell = self.collection.cellForItem(at: path) as? MediaCell {
                let frame = cell.image.convert(cell.image.bounds, to: window)
                let safe = self.collection.convert(self.collection.bounds, to: window)
                if frame.intersects(safe) { return destination.convert(frame, from: window) }
            }
            guard let geometry = self.layout.layoutAttributesForItem(at: path) else { return nil }
            var frame = self.collection.convert(geometry.frame, to: window)
            let visible = self.collection.convert(self.collection.bounds, to: window)
            frame.origin.y = frame.midY < visible.midY ? visible.minY - frame.height : visible.maxY
            return destination.convert(frame, from: window)
        }
        viewer.returnImageHost = { [weak self] ghost in
            guard let self, self.foreground.window != nil else { return nil }
            self.returnViewport.addSubview(ghost)
            return self.returnViewport
        }
        viewer.openingViewport = view.bounds.size
        viewer.loadViewIfNeeded()
        present(viewer, animated: false)
    }
    func collectionView(_ collectionView: UICollectionView, willDisplay collectionCell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = collectionCell as? MediaCell, shown.indices.contains(indexPath.item) else { return }
        loadVisiblePoster(cell, asset: shown[indexPath.item])
    }

    private func loadVisiblePoster(_ cell: MediaCell, asset: MediaAsset193) {
        let id = asset.localIdentifier
        if let request = visiblePosters.removeValue(forKey: ObjectIdentifier(cell)) { repository.manager.cancelImageRequest(request) }
        let token = UUID()
        let key = ObjectIdentifier(cell)
        visiblePosterTokens[key] = token
        if cell.image.image == nil {
            let request = repository.visiblePreview(asset) { [weak self, weak cell] image in
                guard let self, let cell, self.visiblePosterTokens[key] == token,
                      cell.represented == id, cell.image.image == nil else { return }
                cell.image.image = image
            }
            if request != PHInvalidImageRequestID { visiblePosters[key] = request }
        }
        guard !draggingRail193 else { return }
        repository.thumbnail(asset) { [weak self, weak cell] image in
            guard let self, let cell, let image, self.visiblePosterTokens[key] == token, cell.represented == id else { return }
            cell.image.image = image
            if let request = self.visiblePosters.removeValue(forKey: key) { self.repository.manager.cancelImageRequest(request) }
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying collectionCell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        let key = ObjectIdentifier(collectionCell)
        visiblePosterTokens.removeValue(forKey: key)
        if let request = visiblePosters.removeValue(forKey: key) { repository.manager.cancelImageRequest(request) }
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !draggingRail193 else { return }
        for path in indexPaths.prefix(4) where shown.indices.contains(path.item) { _ = repository.visiblePreview(shown[path.item]) { _ in } }
    }
    private var visiblePosters: [ObjectIdentifier: PHImageRequestID] = [:]
    private var visiblePosterTokens: [ObjectIdentifier: UUID] = [:]

    private var draggingRail193 = false
    private var railFrames: CADisplayLink?
    private var railGrabY: CGFloat = 0
    private var railFraction: CGFloat = 0
    private var railFrom: CGFloat = 0
    private var railStart: CFTimeInterval = 0
    private var railSettling = false
    private func setRailDragging193(_ dragging: Bool) {
        guard draggingRail193 != dragging else { return }
        draggingRail193 = dragging
        let scale: CGFloat = dragging ? 1.08 : 0.82
        UIView.animate(withDuration: storage.state.settings.reducedMotion || UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                       delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.scrollThumb.transform = CGAffineTransform(scaleX: scale, y: scale)
        }
    }

    private var scrollSpan193: CGFloat {
        max(0, collection.contentSize.height + collection.contentInset.top + collection.contentInset.bottom - collection.bounds.height)
    }
    private func updateScrollRail193() {
        let span = scrollSpan193, height = scrollRail.bounds.height
        scrollRail.isHidden = span <= 1 || height < 48
        guard !scrollRail.isHidden else { scrollDateMaterial.isHidden = true; return }
        let thumbHeight: CGFloat = min(height, 48)
        let top = collection.contentOffset.y + collection.contentInset.top
        let fraction = draggingRail193 ? railFraction : min(1, max(0, top / span))
        let y = fraction * (height - thumbHeight)
        scrollThumb.bounds = CGRect(x: 0, y: 0, width: 28, height: thumbHeight)
        scrollThumb.center = CGPoint(x: 17, y: y + thumbHeight / 2)
        scrollGrip.frame = scrollThumb.bounds
        if !scrollDateMaterial.isHidden {
            if scrollDateFormatter.locale != Strings.locale { scrollDateFormatter.locale = Strings.locale }
            let item = collection.indexPathsForVisibleItems
                .filter { shown.indices.contains($0.item) }
                .sorted()
                .first { (layout.layoutAttributesForItem(at: $0)?.frame.maxY ?? 0) > top }
            let date = item.flatMap { shown[$0.item].creationDate }
            scrollDate.text = date.map { scrollDateFormatter.string(from: $0) } ?? Strings.text("拍摄时间未知", "Capture time unknown", "撮影日時不明", "拍攝時間未知")
            let centerY = min(height - 16, max(16, y + thumbHeight / 2))
            let width = max(1, min(200, scrollRail.frame.minX - 16))
            scrollDateMaterial.frame = CGRect(x: scrollRail.frame.minX - width - 4,
                                      y: scrollRail.frame.minY + centerY - 16, width: width, height: 32)
            scrollDate.frame = scrollDateMaterial.bounds.insetBy(dx: 8, dy: 0)
        }
    }
    private func stopRailMotion(restore: Bool) {
        railFrames?.invalidate()
        railFrames = nil
        railSettling = false
        guard draggingRail193 else { return }
        setRailDragging193(false)
        scrollDateMaterial.isHidden = true
        guard restore && galleryVisible else { return }
        updateScrollRail193()
        GalleryWorkBudget.prioritizeInteraction(for: 1.5)
        collection.layoutIfNeeded()
        let paths = collection.indexPathsForVisibleItems.sorted()
        for path in paths where shown.indices.contains(path.item) {
            guard let cell = collection.cellForItem(at: path) as? MediaCell else { continue }
            loadVisiblePoster(cell, asset: shown[path.item])
        }
        if let first = paths.first?.item, let last = paths.last?.item {
            for index in [first - 2, first - 1, last + 1, last + 2] where shown.indices.contains(index) {
                _ = repository.visiblePreview(shown[index]) { _ in }
            }
        }

        updatePreviews()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === collection && railSettling { stopRailMotion(restore: true) }
    }

    @objc private func advanceRail(_ link: CADisplayLink) {
        guard link === railFrames else { return }
        guard galleryVisible, !scrollRail.isHidden, sidebar193 == nil,
              !pinchInProgress, scrollSpan193 > 0 else {
            stopRailMotion(restore: galleryVisible)
            return
        }
        let target = railFraction * scrollSpan193 - collection.contentInset.top
        let offset = GalleryScrollRail.position(from: railFrom, to: target,
            elapsed: max(link.targetTimestamp - link.timestamp, link.targetTimestamp - railStart),
            viewport: collection.bounds.height)
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: offset), animated: false)
        if offset == target {
            link.invalidate()
            railFrames = nil
            if railSettling { stopRailMotion(restore: true) }
        }
    }

    @objc private func scrubGallery193(_ gesture: UILongPressGestureRecognizer) {
        guard !scrollRail.isHidden, sidebar193 == nil, !pinchInProgress,
              scrollSpan193 > 0, galleryVisible else {
            stopRailMotion(restore: galleryVisible)
            return
        }
        let y = gesture.location(in: scrollRail).y
        let height = scrollThumb.bounds.height
        let travel = max(1, scrollRail.bounds.height - height)
        switch gesture.state {
        case .began:
            railFrames?.invalidate()
            railFrames = nil
            railSettling = false
            collection.setContentOffset(collection.contentOffset, animated: false)
            railFraction = min(1, max(0, (collection.contentOffset.y + collection.contentInset.top) / scrollSpan193))
            railGrabY = y - railFraction * travel
            wantedPreviewIDs.removeAll()
            previews.values.forEach { $0.pause() }
            setRailDragging193(true)
            scrollDateMaterial.isHidden = false
            updateScrollRail193()
            return
        case .changed, .ended:
            guard draggingRail193 else { return }
        default:
            stopRailMotion(restore: true)
            return
        }
        GalleryWorkBudget.prioritizeInteraction()
        let next = min(1, max(0, (y - railGrabY) / travel))
        if next != railFraction {
            railFraction = next
            railFrom = collection.contentOffset.y
            railStart = CACurrentMediaTime()
            if storage.state.settings.reducedMotion || UIAccessibility.isReduceMotionEnabled {
                railFrames?.invalidate()
                railFrames = nil
                let target = next * scrollSpan193 - collection.contentInset.top
                collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: target), animated: false)
            } else if railFrames == nil {
                let link = CADisplayLink(target: self, selector: #selector(advanceRail(_:)))
                link.preferredFramesPerSecond = view.window?.screen.maximumFramesPerSecond ?? 0
                railFrames = link
                link.add(to: .main, forMode: .common)
            }
            updateScrollRail193()
        }
        if gesture.state == .ended {
            railSettling = true
            if railFrames == nil { stopRailMotion(restore: true) }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollRail193()
        guard !previewScheduled else { return }; previewScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.previewScheduled = false; self?.updatePreviews() }
    }
    private func updatePreviews() {
        guard isViewLoaded, galleryVisible, !draggingRail193, !openingMore else { return }
        let prefs = storage.state.settings
        var maximum = min(ProcessInfo.processInfo.activeProcessorCount <= 2 ? 2 : 16, max(1, prefs.maximumPreviews))
        if ProcessInfo.processInfo.isLowPowerModeEnabled { maximum = min(maximum, 2) }
        if ProcessInfo.processInfo.thermalState == .serious { maximum = min(maximum, 2) }
        if ProcessInfo.processInfo.thermalState == .critical { maximum = 1 }
        let candidates = collection.indexPathsForVisibleItems.sorted().filter {
            guard $0.item < shown.count, shown[$0.item].mediaType == .video, let cell = collection.cellForItem(at: $0) else { return false }
            let area = cell.frame.intersection(collection.bounds)
            let fraction = area.isNull ? 0 : area.width * area.height / max(1, cell.bounds.width * cell.bounds.height)
            return fraction >= (previews[shown[$0.item].localIdentifier] == nil ? 0.18 : 0.08)
        }
        let wanted = Set((prefs.previewVideos ? Array(candidates.prefix(maximum)) : []).map { shown[$0.item].localIdentifier })
        wantedPreviewIDs = wanted
        for id in Array(previews.keys) where !wanted.contains(id) { if let old = previews.removeValue(forKey: id) { old.pause(); layerObservers.removeValue(forKey: id); cycleStarted.removeValue(forKey: id); previewSeeking.remove(id); if let item = old.currentItem { NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: item) } } }
        for case let cell as MediaCell in collection.visibleCells {
            bind(cell, player: previews[cell.represented], id: cell.represented)
        }
        for path in candidates {
            let asset = shown[path.item], id = asset.localIdentifier
            guard wanted.contains(id), previews[id] == nil, requesting.insert(id).inserted else { continue }
            repository.video(asset) { [weak self] item in
                guard let self = self else { return }; self.requesting.remove(id)
                guard let item = item, !self.openingMore, self.collection.indexPathsForVisibleItems.contains(path), self.wantedPreviewIDs.contains(id), self.galleryVisible, self.shown.indices.contains(path.item), self.shown[path.item].localIdentifier == id else { return }
                let player = AVPlayer(playerItem: item); item.preferredForwardBufferDuration = 0.6; player.isMuted = true; player.actionAtItemEnd = .none; self.previews[id] = player; self.cycleStarted[id] = CACurrentMediaTime()
                if let cell = self.collection.cellForItem(at: path) as? MediaCell, cell.represented == id {
                    self.bind(cell, player: player, id: id)
                }
                NotificationCenter.default.addObserver(self, selector: #selector(loop(_:)), name: .AVPlayerItemDidPlayToEndTime, object: item)
                if self.storage.state.settings.markerPreview122 == true, let mark = self.storage.state.records[id]?.mark {
                    let start = max(0, mark - self.storage.state.settings.markerLead)
                    player.seek(to: CMTime(seconds: start, preferredTimescale: 60000)) { [weak self] _ in
                        DispatchQueue.main.async { if self?.galleryVisible == true && self?.openingMore == false { player.play() } }
                    }
                } else { player.play() }
            }
        }
        for player in previews.values where player.rate == 0 && galleryVisible { player.play() }
    }
    private func bind(_ cell: MediaCell, player: AVPlayer?, id: String) {
        if cell.videoLayer.player === player && (player == nil || layerObservers[id] != nil) { return }
        layerObservers.removeValue(forKey: id); cell.videoLayer.player = player; cell.videoLayer.opacity = 0
        guard player != nil else { return }
        layerObservers[id] = cell.videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak cell] layer, _ in
            DispatchQueue.main.async { guard let cell = cell, cell.represented == id else { return }; cell.videoLayer.opacity = layer.isReadyForDisplay ? 1 : 0 }
        }
    }
    @objc private func loop(_ note: Notification) {
        for (id, player) in previews where player.currentItem === note.object as? AVPlayerItem {
            let p = storage.state.settings
            let start = p.markerPreview122 == true ? (storage.state.records[id]?.mark ?? 0) : 0
            player.seek(to: CMTime(seconds: start, preferredTimescale: 60000)) { [weak self] _ in
                DispatchQueue.main.async { if self?.galleryVisible == true { player.play() } }
            }
        }
    }
    private func startMotion() {
        guard display == nil else { return }
        let pulse = CADisplayLink(target: self, selector: #selector(animate(_:)))
        pulse.preferredFramesPerSecond = 4
        pulse.add(to: .main, forMode: .common); display = pulse
    }

    private func stopMotion() { display?.invalidate(); display = nil }
    @objc private func animate(_ pulse: CADisplayLink) {
        guard !openingMore else { return }
        let p = storage.state.settings
        let now = pulse.timestamp
        if now - videoWatermarkTick >= 0.25 {
            videoWatermarkTick = now
            if p.markerPreview122 == true {
                for (id, player) in previews where storage.state.records[id]?.mark != nil && now - (cycleStarted[id] ?? now) >= p.markerWindow {
                    guard previewSeeking.insert(id).inserted else { continue }
                    cycleStarted[id] = now
                    let mark = storage.state.records[id]!.mark!, target = max(0, mark - p.markerLead)
                    player.seek(to: CMTime(seconds: target, preferredTimescale: 60000)) { [weak self] _ in
                        DispatchQueue.main.async { guard let self = self else { return }; self.previewSeeking.remove(id); if self.galleryVisible && !self.openingMore { player.play() } }
                    }
                }
            }
            for case let cell as MediaCell in collection.visibleCells {
                guard let path = collection.indexPath(for: cell), shown.indices.contains(path.item) else { continue }
                let asset = shown[path.item], id = asset.localIdentifier
                guard asset.mediaType == .video else { continue }
                var values: [String] = []
                if filter == "star" { values.append("#\(path.item + 1)") }
                if p.showDuration { values.append(time(previews[id]?.currentTime().seconds ?? 0) + " / " + time(asset.duration)) }
                if p.showViews { values.append("\(storage.state.records[id]?.views ?? 0)×") }
                let facts = values.joined(separator: " · ")
                if cell.facts.text != facts { cell.facts.text = facts; cell.setNeedsLayout() }
            }
        }

    }
    @available(iOS 15, *)
    private func displayMenu199() -> [UIMenuElement] {
        let p = storage.state.settings
        func action(_ title: String, _ icon: String, _ selected: Bool, _ change: @escaping (inout Preferences) -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon), state: selected ? .on : .off) { [weak self] _ in
                guard let self = self else { return }
                self.storage.update { change(&$0.settings) }
                let changedSize = p.sizePreset != self.storage.state.settings.sizePreset
                if changedSize && !UIAccessibility.isReduceMotionEnabled && !p.reducedMotion {
                    UIView.transition(with: self.collection, duration: 0.22,
                                      options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
                        self.applyTheme(); self.reload()
                    }
                } else { self.applyTheme(); self.reload() }
                try? self.storage.save()
            }
        }

        let sizes = UIMenu(title: Strings.text("片源大小", "Thumbnail size", "サムネイルサイズ", "縮圖大小"), image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"), children:
            zip(GalleryRules122.gallerySizes, GalleryRules122.gallerySizeTitles).map { size, title in
                action(title, "square.grid.2x2", p.sizePreset == size) { $0.gallerySize122 = size }
            })
        let sorting = UIMenu(title: Strings.text("排序", "Sort", "並べ替え", "排序"), image: UIImage(systemName: "arrow.up.arrow.down"), children:
            sortingTitles.enumerated().map { i, title in
                action(title, i == 2 ? "eye" : "calendar", (p.sortGallery199 ?? 0) == i) { $0.sortGallery199 = i }
            })
        let toggles = UIMenu(title: Strings.text("显示", "Display", "表示", "顯示"), image: UIImage(systemName: "slider.horizontal.3"), children: [
            action(Strings.text("按拍摄日期分组", "Group by capture date", "撮影日でグループ化", "依拍攝日期分組"), "calendar", (p.groupDates199 ?? true) && (p.sortGallery199 ?? 0) < 2) {
                let nonDateOrder = ($0.sortGallery199 ?? 0) >= 2
                $0.groupDates199 = !($0.groupDates199 ?? true) || nonDateOrder
                if nonDateOrder { $0.sortGallery199 = 0 }
            },
            action(Strings.text("1:1 方形缩略图", "Square thumbnails", "正方形のサムネイル", "正方形縮圖"), "square", p.squareTiles) { $0.squareTiles193 = !$0.squareTiles },
            action(Strings.text("方形卡片保留圆角", "Round square thumbnail corners", "正方形の角を丸める", "正方形縮圖保留圓角"), "app", p.roundedSquare) { $0.roundedSquare193 = !$0.roundedSquare },
            action(Strings.text("显示视频时长", "Show video duration", "動画の長さを表示", "顯示影片時長"), "timer", p.showDuration) { $0.showDuration.toggle() },
            action(Strings.text("显示观看次数", "Show view counts", "閲覧回数を表示", "顯示觀看次數"), "eye", p.showViews) { $0.showViews.toggle() },
            action(Strings.text("实时视频预览", "Live video previews", "動画のライブプレビュー", "即時影片預覽"), "play.rectangle", p.previewVideos) { $0.previewVideos.toggle() }
        ])
        let selection = UIAction(title: Strings.text("多选项目", "Select items", "項目を選択", "多選項目"), image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in self?.beginSelection193() }
        return [sizes, sorting, toggles, selection]
    }

    @objc private func chooseMode() {
        if selecting193 { selected193 = selected193.count == shown.count ? [] : Set(shown.map(\.localIdentifier)); collection.reloadData(); selectionHeader193(); return }
        let alert = UIAlertController(title: Strings.text("排布与显示", "Layout and display", "配置と表示", "排列與顯示"), message: nil, preferredStyle: .actionSheet)
        let p = storage.state.settings
        func add(_ title: String, _ selected: Bool, _ change: @escaping (inout Preferences) -> Void) {
            alert.addAction(UIAlertAction(title: (selected ? "✓  " : "") + title, style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.storage.update { change(&$0.settings) }
                let changedSize = p.sizePreset != self.storage.state.settings.sizePreset
                if changedSize && !UIAccessibility.isReduceMotionEnabled && !p.reducedMotion {
                    UIView.transition(with: self.collection, duration: 0.22,
                                      options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
                        self.applyTheme(); self.reload()
                    }
                } else { self.applyTheme(); self.reload() }
                try? self.storage.save()
            })
        }

        add(Strings.text("按拍摄日期分组", "Group by capture date", "撮影日でグループ化", "依拍攝日期分組"), (p.groupDates199 ?? true) && (p.sortGallery199 ?? 0) < 2) {
            let nonDateOrder = ($0.sortGallery199 ?? 0) >= 2
            $0.groupDates199 = !($0.groupDates199 ?? true) || nonDateOrder
            if nonDateOrder { $0.sortGallery199 = 0 }
        }
        add(Strings.text("1:1 方形缩略图", "Square thumbnails", "正方形のサムネイル", "正方形縮圖"), p.squareTiles) { $0.squareTiles193 = !$0.squareTiles }
        add(Strings.text("方形卡片保留圆角", "Round square thumbnail corners", "正方形の角を丸める", "正方形縮圖保留圓角"), p.roundedSquare) { $0.roundedSquare193 = !$0.roundedSquare }
        add(Strings.text("显示视频时长", "Show video duration", "動画の長さを表示", "顯示影片時長"), p.showDuration) { $0.showDuration.toggle() }
        add(Strings.text("显示观看次数", "Show view counts", "閲覧回数を表示", "顯示觀看次數"), p.showViews) { $0.showViews.toggle() }
        add(Strings.text("实时视频预览", "Live video previews", "動画のライブプレビュー", "即時影片預覽"), p.previewVideos) { $0.previewVideos.toggle() }
        for (index, title) in sortingTitles.enumerated() {
            add(title, (p.sortGallery199 ?? 0) == index) { $0.sortGallery199 = index }
        }
        for (size, title) in zip(GalleryRules122.gallerySizes, GalleryRules122.gallerySizeTitles) {
            add(title, p.sizePreset == size) { $0.gallerySize122 = size }
        }
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel)); anchor(alert); present(alert, animated: true)
    }
    private var pinchInProgress: Bool {
        gridPinch?.state == .began || gridPinch?.state == .changed ||
            ProcessInfo.processInfo.systemUptime - pinchFinishedAt < 0.22
    }

    @objc private func resizeGrid193(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .ended || gesture.state == .cancelled {
            pinchFinishedAt = ProcessInfo.processInfo.systemUptime
        }
        guard !selecting193, sidebar193 == nil else { return }
        if gesture.state == .began {
            pinchPreset193 = GalleryRules122.gallerySizes.firstIndex(of: layout.sizePreset) ?? 3
            let point = gesture.location(in: collection)
            pinchAnchor193 = collection.indexPathForItem(at: point)
            if let anchor = pinchAnchor193, let attributes = layout.layoutAttributesForItem(at: anchor) {
                pinchOffset193 = attributes.frame.midY - collection.contentOffset.y
            }
        }
        if gesture.state == .changed {
            let scale = Double(gesture.scale)
            guard scale.isFinite, scale > 0 else { return }
            let sizes = GalleryRules122.gallerySizes
            let limit = Double(sizes.count - 1)
            let steps = Int(max(-limit, min(limit, (log(scale) / log(1.25)).rounded())))
            let preset = sizes[max(0, min(sizes.count - 1, pinchPreset193 + steps))]
            guard preset != layout.sizePreset else { return }
            let reflow: () -> Void = {
                self.layout.sizePreset = preset
                self.collection.layoutIfNeeded()
                if let anchor = self.pinchAnchor193, let attributes = self.layout.layoutAttributesForItem(at: anchor) {
                    let inset = self.collection.adjustedContentInset
                    let minimum = -inset.top
                    let maximum = max(minimum, self.collection.contentSize.height - self.collection.bounds.height + inset.bottom)
                    self.collection.contentOffset.y = min(maximum, max(minimum, attributes.frame.midY - self.pinchOffset193))
                }
            }
            if UIAccessibility.isReduceMotionEnabled || storage.state.settings.reducedMotion { reflow() }
            else {
                UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.89, initialSpringVelocity: 0,
                               options: [.beginFromCurrentState, .allowUserInteraction], animations: reflow)
            }
        }
        if gesture.state == .ended || gesture.state == .cancelled {
            let preset = layout.sizePreset
            if storage.state.settings.sizePreset != preset {
                storage.update { $0.settings.gallerySize122 = preset }
                try? storage.save()
            }
            pinchAnchor193 = nil
        }
    }

    @objc private func trackDrawer199(_ gesture: UIPanGestureRecognizer) {
        let x = gesture.translation(in: view).x
        if gesture.state == .began {
            let v = gesture.velocity(in: view)
            guard !selecting193, abs(v.x) > abs(v.y), (sidebar193 == nil ? v.x > 0 : v.x < 0) else { return }
            closingDrawerInteractively = sidebar193 != nil
            draggingDrawer = true
            if !closingDrawerInteractively { navigate() }
        } else if gesture.state == .changed, draggingDrawer {
            let offset = min(drawerWidth193, max(0, (closingDrawerInteractively ? drawerWidth193 : 0) + x))
            foreground.transform = CGAffineTransform(translationX: offset, y: 0)
            drawerDismissControl?.alpha = offset / max(1, drawerWidth193)
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            guard draggingDrawer else { return }
            draggingDrawer = false
            let projected = x + gesture.velocity(in: view).x * 0.14
            let open = gesture.state != .ended ? closingDrawerInteractively :
                (closingDrawerInteractively ? projected > -drawerWidth193 * 0.35 : projected > drawerWidth193 * 0.35)
            if open { animateDrawerOpen() } else { dismissSidebar193() }
        }
    }

    @objc private func revealSidebar193(_ edge: UIScreenEdgePanGestureRecognizer) {
        guard !selecting193 else { return }
        switch edge.state {
        case .began:
            guard sidebar193 == nil else { return }
            closingDrawerInteractively = false
            draggingDrawer = true
            navigate()
        case .changed:
            guard draggingDrawer else { return }
            let offset = min(drawerWidth193, max(0, edge.translation(in: view).x))
            foreground.transform = CGAffineTransform(translationX: offset, y: 0)
            drawerDismissControl?.alpha = offset / max(1, drawerWidth193)
        case .ended, .cancelled, .failed:
            guard draggingDrawer else { return }
            draggingDrawer = false
            let offset = edge.translation(in: view).x
            if edge.state == .ended && (offset > drawerWidth193 * 0.38 || (offset > 30 && edge.velocity(in: view).x > 400)) {
                animateDrawerOpen()
            } else { dismissSidebar193() }
        default: break
        }
    }

    private func showPrivateDuplicates204() {
        guard storage.envelope.privateMode, let lease = try? storage.resourceLease193() else { return }
        let media = Array((storage.state.internalMedia193 ?? [:]).values)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let groups = Dictionary(grouping: media, by: \.rawIdentity193).values
                .filter { $0.count > 1 }
                .map { $0.sorted { ($0.imported, $0.id) < ($1.imported, $1.id) } }
                .sorted { ($0[0].imported, $0[0].id) > ($1[0].imported, $1[0].id) }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.view.window != nil, self.presentedViewController == nil,
                      (try? self.storage.validateResourceLease193(lease)) != nil else { return }
                let controller = PrivateDuplicateList204(groups: groups, gallery: self, lease: lease)
                let navigation = GallerySubpageNavigation(rootViewController: controller)
                if #available(iOS 13, *) { navigation.overrideUserInterfaceStyle = self.dark ? .dark : .light }
                self.presentSubpage(navigation)
            }
        }
    }

    fileprivate func openPrivateDuplicate204(_ group: [EncryptedMedia193], selected: Int, lease: Int, from controller: UIViewController) {
        guard (try? storage.validateResourceLease193(lease)) != nil,
              group.indices.contains(selected) else { return }
        let viewer = ViewerController(assets: group.map(MediaAsset193.init), selected: selected,
                                      repository: repository, storage: storage, clock: clock, initialPreviewReady: false)
        viewer.modalPresentationStyle = .overFullScreen
        controller.present(viewer, animated: false)
    }

    private var galleryCollectionTitle341: String { Strings.text("收藏", "Collections", "コレクション", "收藏") }
    private var galleryMoreTitle341: String { Strings.text("更多", "More", "その他", "更多") }
    private var favoriteTitle341: String { Strings.text("喜爱", "Favorites", "お気に入り", "喜愛") }
    private var rankingTitle341: String { Strings.text("排行榜", "Ranking", "ランキング", "排行榜") }

    private func installGalleryDock341() {
        addChild(dock341)
        let tabs = [(Strings.all, "square.grid.2x2"), (Strings.videos, "video"),
                    (galleryCollectionTitle341, "heart"), (galleryMoreTitle341, "ellipsis")]
        dock341.setViewControllers(tabs.enumerated().map { index, item in
            let page = UIViewController()
            page.view.backgroundColor = .clear
            let glyph: UIImage?
            if #available(iOS 13, *) { glyph = UIImage(systemName: item.1) } else { glyph = nil }
            page.tabBarItem = UITabBarItem(title: item.0, image: glyph, tag: index)
            return page
        }, animated: false)
        if #available(iOS 17, *) { dock341.traitOverrides.horizontalSizeClass = .compact }
        dock341.delegate = self
        dock341.view.backgroundColor = .clear
        dock341.tabBar.isTranslucent = true
        if #available(iOS 13, *) { dock341.tabBar.tintColor = Theme.accent(storage.state.settings.accentHex) }

        dockTouch341.tabBar = dock341.tabBar
        foreground.addSubview(dockTouch341)
        dockTouch341.addSubview(dock341.view)
        dock341.didMove(toParent: self)
        collectionTabs341.insertSegment(withTitle: favoriteTitle341, at: 0, animated: false)
        collectionTabs341.insertSegment(withTitle: rankingTitle341, at: 1, animated: false)
        collectionTabs341.accessibilityIdentifier = "gallery.collection.sections"
        collectionTabs341.addTarget(self, action: #selector(selectCollection341), for: .valueChanged)
        // The system segmented control owns the whole material, including its selection.
        headerChrome.addSubview(collectionTabs341)

        morePage341.isHidden = true
        morePage341.alwaysBounceVertical = true
        morePage341.contentInsetAdjustmentBehavior = .never
        morePage341.accessibilityIdentifier = "gallery.navigation.more"
        foreground.insertSubview(morePage341, belowSubview: headerChrome)
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        let tabs = ["all", "videos", collectionFilter341, "more341"]
        guard tabs.indices.contains(viewController.tabBarItem.tag) else { return }
        showGalleryPage341(tabs[viewController.tabBarItem.tag])
    }

    @objc private func selectCollection341() {
        collectionFilter341 = collectionTabs341.selectedSegmentIndex == 1 ? "star" : "favorite"
        showGalleryPage341(collectionFilter341)
    }

    private func showGalleryPage341(_ page: String) {
        guard filter != page, !selecting193 else { return }
        GalleryWorkBudget.prioritizeInteraction()
        filter = page
        let content: UIView = page == "more341" ? morePage341 : gridViewport
        let update = {
            self.reload()
            if page == "more341" { self.morePage341.setContentOffset(CGPoint(x: 0, y: -self.morePage341.contentInset.top), animated: false) }
            else {
                self.view.layoutIfNeeded()
                self.collection.setContentOffset(CGPoint(x: 0, y: -self.collection.contentInset.top), animated: false)
            }
        }
        update()
        content.layer.removeAnimation(forKey: "galleryPage341")
        if !UIAccessibility.isReduceMotionEnabled {
            let transition = CABasicAnimation(keyPath: "opacity")
            transition.fromValue = 0.78
            transition.toValue = 1
            transition.duration = 0.21
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            content.layer.add(transition, forKey: "galleryPage341")
        }
    }

    private func secondaryRows341() -> [(String, String, () -> Void)] {
        let privateMode = storage.envelope.privateMode
        var rows: [(String, String, () -> Void)] = []
        if privateMode {
            rows.append(("查找 Private 重复项目", "square.on.square", { [weak self] in
                self?.showPrivateDuplicates204()
            }))
            #if !NOCTURNE_LEGACY
            rows.append(("导入到 Private", "lock.shield", { [weak self] in
                if #available(iOS 14, *) { self?.choosePrivateOriginal193() }
            }))
            #endif
            rows.append((clock.current == nil ? "开始观看计时" : "结束观看计时", "timer", { [weak self] in
                guard let self = self else { return }
                if let session = self.clock.finish() { self.storage.update { $0.sessions.append(session) } }
                else { self.clock.start(sequence: (self.storage.state.sessions.map(\.sequence).max() ?? 0) + 1) }
                try? self.storage.save()
            }))
            rows.append(("锁定 Private", "lock", { [weak self] in self?.locked?() }))
        } else {
            #if !NOCTURNE_LEGACY
            rows.append((Strings.text("打开 Private", "Open Private", "Privateを開く", "開啟 Private"), "lock.shield", { [weak self] in self?.openPrivate193?() }))
            rows.append((Strings.text("重复与相似项目", "Duplicates and similar items", "重複項目と類似項目", "重複與相似項目"), "square.on.square", { [weak self] in
                guard let self = self, let lease = try? self.storage.resourceLease193() else { return }
                self.repository.requestAccess { [weak self] allowed in
                    guard let self = self, self.view.window != nil, self.presentedViewController == nil,
                          (try? self.storage.validateResourceLease193(lease)) != nil else { return }
                    guard allowed else { self.permissionNotice(); return }
                    let controller = AppleDuplicateReviewMenu(storage: self.storage, lease: lease)
                    let navigation = GallerySubpageNavigation(rootViewController: controller)
                    self.presentSubpage(navigation)
                }
            }))
            rows.append((Strings.text("手机相册同步", "Photo library sync", "フォトライブラリの同期", "手機相簿同步"), "iphone.and.arrow.forward", { [weak self] in
                guard let self = self else { return }
                let navigation = GallerySubpageNavigation(rootViewController: AppleAlbumSyncController(storage: self.storage))
                self.presentSubpage(navigation)
            }))
            #endif
            rows.append((Strings.text("软件更新", "Software Update", "ソフトウェアアップデート", "軟體更新"), "arrow.down.circle", { [weak self] in
                let navigation = GallerySubpageNavigation(rootViewController: AppleUpdateController())
                self?.presentSubpage(navigation)
            }))
        }
        rows.append((Strings.text("浏览器", "Browser", "ブラウザ", "瀏覽器"), "globe", { [weak self] in self?.openBrowser() }))
        rows.append((Strings.settings, "gearshape", { [weak self] in self?.openSettings193() }))
        return rows
    }

    private func rebuildMore341() {
        morePage341.subviews.forEach { $0.removeFromSuperview() }
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        morePage341.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: morePage341.contentLayoutGuide.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: morePage341.contentLayoutGuide.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: morePage341.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: morePage341.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: morePage341.frameLayoutGuide.widthAnchor, constant: -36)
        ])

        let actions = secondaryRows341()
        section341(Strings.text("图库与工具", "Library and tools", "ライブラリとツール", "圖庫與工具"), in: stack)
        for (label, icon, action) in actions { stack.addArrangedSubview(moreRow341(label, symbol: icon, action: action)) }
        section341(Strings.text("我的文件夹", "My Folders", "マイフォルダー", "我的資料夾"), in: stack)
        let names = Set(storage.state.folders + storage.state.records.values.map(\.folder)).subtracting([""])
        for name in names.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            stack.addArrangedSubview(moreRow341(name, symbol: "folder") { [weak self] in self?.showGalleryPage341("folder:" + name) })
        }
        stack.addArrangedSubview(moreRow341(Strings.text("新建文件夹", "New Folder", "新規フォルダー", "新增資料夾"), symbol: "folder.badge.plus") { [weak self] in
            self?.createFolder341()
        })
    }

    private func section341(_ text: String, in stack: UIStackView) {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .subheadline)
        if #available(iOS 13, *) { label.textColor = .secondaryLabel }
        label.accessibilityTraits.insert(.header)
        stack.addArrangedSubview(label)
        label.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
    }

    private func moreRow341(_ title: String, symbol: String, action: @escaping () -> Void) -> UIButton {
        let button = GalleryMoreAction341(action: action)
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.font = .preferredFont(forTextStyle: .body)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        if #available(iOS 15, *) {
            var config = UIButton.Configuration.plain()
            config.title = title
            config.image = UIImage(systemName: symbol)
            config.imagePadding = 12
            config.baseForegroundColor = .label
            button.configuration = config
        } else {
            button.setTitle(title, for: .normal)
            if #available(iOS 13, *) { button.setImage(UIImage(systemName: symbol), for: .normal) }
        }
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return button
    }

    private func createFolder341() {
        let title = Strings.text("新建文件夹", "New Folder", "新規フォルダー", "新增資料夾")
        let dialog = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        dialog.addTextField()
        dialog.addAction(UIAlertAction(title: Strings.text("取消", "Cancel", "キャンセル", "取消"), style: .cancel))
        dialog.addAction(UIAlertAction(title: Strings.text("创建", "Create", "作成", "建立"), style: .default) { [weak self, weak dialog] _ in
            guard let self = self, let name = dialog?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !self.storage.state.folders.contains(name) else { return }
            do {
                self.storage.update { state in state.folders.append(name) }
                try self.storage.save()
                self.rebuildMore341()
            } catch { self.selectionFailure193(error) }
        })
        present(dialog, animated: true)
    }

    @objc private func navigate() {
        if selecting193 { selecting193 = false; selected193.removeAll(); reload(); return }
        if sidebar193 != nil { dismissSidebar193(); return }
        let pages = [("all", Strings.all, "square.grid.2x2"), ("photos", Strings.photos, "photo"),
                     ("videos", Strings.videos, "video"), ("favorite", Strings.text("喜爱", "Favorites", "お気に入り", "喜愛"), "heart"), ("star", Strings.text("排行榜", "Ranking", "ランキング", "排行榜"), "chart.bar")]
        sidebarRows193 = pages.map { id, label, icon in
            (label, icon, { [weak self] in self?.showGalleryPage341(id) })
        }
        let privateMode = storage.envelope.privateMode
        sidebarRows193 += secondaryRows341()
        let overlay = UIView(frame: view.bounds)
        let scrim = UIControl(frame: foreground.bounds)
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrim.backgroundColor = UIColor.black.withAlphaComponent(dark ? 0.16 : 0.06)
        scrim.accessibilityLabel = Strings.text("关闭导航", "Close navigation", "ナビゲーションを閉じる", "關閉導覽")
        scrim.addTarget(self, action: #selector(dismissSidebar193), for: .touchUpInside)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: drawerWidth193, height: view.bounds.height))
        surface.backgroundColor = Theme.background(dark)
        surface.clipsToBounds = true
        overlay.addSubview(surface)
        view.insertSubview(overlay, belowSubview: foreground)
        let scroll = UIScrollView()
        scroll.contentInsetAdjustmentBehavior = .never
        let stack = UIStackView()
        let settings = UIButton(type: .system)
        settings.translatesAutoresizingMaskIntoConstraints = false
        settings.tag = sidebarRows193.count - 1
        settings.tintColor = .label
        settings.accessibilityLabel = Strings.settings
        settings.backgroundColor = UIColor { UIColor.label.resolvedColor(with: $0).withAlphaComponent(0.09) }
        settings.layer.cornerRadius = 24
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            var style = UIButton.Configuration.glass()
            style.image = UIImage(systemName: "gearshape")
            style.cornerStyle = .capsule
            style.baseForegroundColor = .label
            settings.configuration = style
            settings.backgroundColor = .clear
        }
        #endif
        if #available(iOS 13, *) { settings.setImage(UIImage(systemName: "gearshape"), for: .normal) }
        settings.addTarget(self, action: #selector(selectSidebar193(_:)), for: .touchUpInside)
        stack.axis = .vertical
        stack.spacing = 6
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scroll)
        surface.addSubview(settings)
        let version = UILabel()
        version.text = "v" + Release.version
        version.font = .preferredFont(forTextStyle: .caption1)
        version.textColor = .secondaryLabel
        version.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(version)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 7),
            scroll.bottomAnchor.constraint(equalTo: settings.topAnchor, constant: -8),
            version.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 26),
            version.trailingAnchor.constraint(lessThanOrEqualTo: settings.leadingAnchor, constant: -8),
            version.centerYAnchor.constraint(equalTo: settings.centerYAnchor),
            settings.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -18),
            settings.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            settings.heightAnchor.constraint(equalToConstant: 48),
            settings.widthAnchor.constraint(equalToConstant: 48),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -28)
        ])
        let header = UILabel()
        header.text = privateMode ? "Nocturne Private" : "Nocturne"
        header.font = .preferredFont(forTextStyle: .title2)
        header.adjustsFontForContentSizeCategory = true
        let brand = UIStackView(arrangedSubviews: [header])
        brand.isLayoutMarginsRelativeArrangement = true
        brand.layoutMargins.left = 12
        stack.addArrangedSubview(brand)
        stack.setCustomSpacing(16, after: brand)
        for (index, row) in sidebarRows193.dropLast().enumerated() {
            let button = UIButton(type: .system)
            button.tag = index
            let icon = UIImageView()
            if #available(iOS 13, *) { icon.image = UIImage(systemName: row.1) }
            icon.contentMode = .center
            icon.tintColor = row.1 == "arrow.down.circle" ? Theme.accent(storage.state.settings.accentHex) : .label
            icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
            let label = UILabel()
            label.text = row.0
            label.textColor = .label
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.75
            let contents = UIStackView(arrangedSubviews: [icon, label])
            contents.spacing = 10
            contents.alignment = .center
            contents.isUserInteractionEnabled = false
            contents.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(contents)
            NSLayoutConstraint.activate([
                contents.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 12),
                contents.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -8),
                contents.centerYAnchor.constraint(equalTo: button.centerYAnchor)
            ])
            button.accessibilityLabel = row.0
            button.layer.cornerRadius = 12
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            if index < pages.count && pages[index].0 == filter {
                button.backgroundColor = UIColor { UIColor.label.resolvedColor(with: $0).withAlphaComponent(0.07) }
                button.accessibilityTraits.insert(.selected)
            }
            button.addTarget(self, action: #selector(selectSidebar193(_:)), for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        overlay.accessibilityViewIsModal = true
        sidebar193 = overlay
        setNeedsStatusBarAppearanceUpdate()
        foreground.addSubview(scrim)
        drawerDismissControl = scrim
        for child in foreground.subviews where child !== scrim { child.accessibilityElementsHidden = true }
        foreground.clipsToBounds = true
        if #available(iOS 13, *) { foreground.layer.cornerCurve = .continuous }
        foreground.layer.cornerRadius = 34
        for host in [surface, scrim] {
            let close = UIPanGestureRecognizer(target: self, action: #selector(trackDrawer199(_:)))
            close.maximumNumberOfTouches = 1; close.delegate = self; host.addGestureRecognizer(close)
        }
        scrim.alpha = 0
        if !draggingDrawer { animateDrawerOpen() }
        UIAccessibility.post(notification: .screenChanged, argument: header)
    }

    private func animateDrawerOpen() {
        UIView.animate(withDuration: sidebarDuration193, delay: 0, usingSpringWithDamping: 0.88,
                       initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.drawerDismissControl?.alpha = 1
            self.foreground.transform = CGAffineTransform(translationX: self.drawerWidth193, y: 0)
        }
    }

    private var sidebarDuration193: TimeInterval {
        UIAccessibility.isReduceMotionEnabled || storage.state.settings.reducedMotion ? 0 : 0.28
    }
    @objc private func dismissSidebar193() { closeSidebar193() }
    @objc private func selectSidebar193(_ sender: UIButton) {
        guard sidebarRows193.indices.contains(sender.tag) else { return }
        let row = sidebarRows193[sender.tag]
        switch row.1 {
        case "square.grid.2x2", "photo", "video", "heart", "chart.bar":
            closeSidebar193()
            row.2()
        case "gearshape", "iphone.and.arrow.forward", "square.on.square", "lock.shield", "arrow.down.circle", "globe": row.2()
        default: closeSidebar193(row.2)
        }
    }
    private func closeSidebar193(_ completion: (() -> Void)? = nil) {
        guard let overlay = sidebar193, overlay.isUserInteractionEnabled else { return }
        overlay.isUserInteractionEnabled = false
        let scrim = drawerDismissControl
        UIView.animate(withDuration: sidebarDuration193, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.foreground.transform = .identity
            scrim?.alpha = 0
        } completion: { [weak self] _ in
            overlay.removeFromSuperview()
            scrim?.removeFromSuperview()
            if let foreground = self?.foreground {
                foreground.clipsToBounds = false
                foreground.layer.cornerRadius = 0
                for child in foreground.subviews { child.accessibilityElementsHidden = false }
            }
            self?.sidebar193 = nil
            self?.setNeedsStatusBarAppearanceUpdate()
            self?.sidebarRows193.removeAll()
            completion?()
        }
    }

    private func presentSubpage(_ navigation: GallerySubpageNavigation) {
        guard presentedViewController == nil else { return }
        navigation.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        navigation.slide.reduceMotion = storage.state.settings.reducedMotion
        navigation.view.tintColor = Theme.accent(storage.state.settings.accentHex)
        if let overlay = sidebar193 {
            overlay.isUserInteractionEnabled = false
            overlay.accessibilityElementsHidden = true
            navigation.slide.finished = { [weak overlay] entering, cancelled in
                let drawerAvailable = entering == cancelled
                overlay?.isUserInteractionEnabled = drawerAvailable
                overlay?.accessibilityElementsHidden = !drawerAvailable
            }
        }
        present(navigation, animated: true)
    }

    private func openSettings193() {
        let settings = SettingsController(storage: storage)
        settings.changed = { [weak self] in self?.applyTheme(); self?.reload() }
        settings.modeChanged = storage.envelope.privateMode ? locked : openPrivate193
        let navigation = GallerySubpageNavigation(rootViewController: settings)
        presentSubpage(navigation)
        navigation.presentationController?.delegate = settings
    }
    private func openBrowser() {
        // WebKit receives only explicitly navigated web URLs; history persistence stays native and lease-bound.
        if #available(iOS 18.4, *) {
            let browser = BrowserController(storage: storage)
            let navigation = GallerySubpageNavigation(rootViewController: browser)
            navigation.setNavigationBarHidden(true, animated: false)
            presentSubpage(navigation)
        } else {
            let alert = UIAlertController(title: Strings.text("浏览器", "Browser", "ブラウザー", "瀏覽器"), message: Strings.text("内置浏览器需要 iOS / iPadOS 18.4 或以上，以可靠阻止网页文件上传。相册仍可正常使用。", "The in-app browser requires iOS / iPadOS 18.4 or later to reliably block web file uploads. The gallery remains available.", "Web ファイル送信を確実に遮断するため、内蔵ブラウザは iOS / iPadOS 18.4 以降が必要です。写真機能は使用できます。", "內建瀏覽器需 iOS / iPadOS 18.4 或以上，才能可靠阻止網頁檔案上傳；相簿仍可使用。"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true)
        }
    }
    func collectionView(_ collectionView: UICollectionView, canMoveItemAt indexPath: IndexPath) -> Bool { !selecting193 && filter == "star" }
    func collectionView(_ collectionView: UICollectionView, moveItemAt source: IndexPath, to destination: IndexPath) {
        guard filter == "star", shown.indices.contains(source.item), shown.indices.contains(destination.item) else { return }
        guard source != destination, storage.isUnlocked193 else { return }
        let previous = shown
        shown = GalleryRules122.move(previous, from: source.item, to: destination.item)
        let records = storage.state.records
        storage.update { state in
            for (rank, asset) in shown.enumerated() {
                let id = asset.localIdentifier
                state.records[id]?.favoriteRank122 = rank
            }
        }
        do { try storage.save() }
        catch {
            shown = previous
            storage.update { state in
                for asset in previous {
                    let id = asset.localIdentifier
                    state.records[id]?.favoriteRank122 = records[id]?.favoriteRank122
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.reload()
                self?.selectionFailure193(error)
            }
            return
        }
        layout.ratios = shown.map { CGFloat(max(1, $0.pixelWidth)) / CGFloat(max(1, $0.pixelHeight)) }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.filter == "star", !self.movingRank else { return }
            self.collection.reloadData()
            self.updatePreviews()
        }
    }

    @objc private func chooseRank(_ button: UIButton) {
        guard filter == "star", !selecting193, !movingRank, presentedViewController == nil,
              let cell = collection.visibleCells.compactMap({ $0 as? MediaCell }).first(where: { $0.rankTarget === button }),
              let path = collection.indexPath(for: cell) else { return }
        let id = cell.represented
        let dialog = UIAlertController(title: Strings.text("移至指定名次", "Move to rank", "順位を指定", "移至指定名次"),
                                       message: "1 – \(shown.count)", preferredStyle: .alert)
        dialog.addTextField { field in
            field.keyboardType = .numberPad
            field.placeholder = "\(path.item + 1)"
        }
        let move: (Int) -> Void = { [weak self] rank in
            guard let self, self.storage.isUnlocked193, self.filter == "star", !self.selecting193, rank > 0, rank <= self.shown.count,
                  let old = self.shown.firstIndex(where: { $0.localIdentifier == id }) else { return }
            let target = IndexPath(item: rank - 1, section: 0)
            self.collectionView(self.collection, moveItemAt: IndexPath(item: old, section: 0), to: target)
            guard self.shown[target.item].localIdentifier == id else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.filter == "star", self.shown.indices.contains(target.item),
                      self.shown[target.item].localIdentifier == id else { return }
                self.collection.scrollToItem(at: target, at: .centeredVertically, animated: !UIAccessibility.isReduceMotionEnabled)
            }
        }
        dialog.addAction(UIAlertAction(title: Strings.text("置顶", "Move to top", "先頭に移動", "置頂"), style: .default) { _ in move(1) })
        let confirm = UIAlertAction(title: Strings.text("移动", "Move", "移動", "移動"), style: .default) { [weak dialog] _ in
            if let rank = Int(dialog?.textFields?.first?.text ?? "") { move(rank) }
        }
        confirm.isEnabled = false
        rankConfirm = confirm
        dialog.textFields?.first?.addTarget(self, action: #selector(validateRank(_:)), for: .editingChanged)
        dialog.addAction(confirm)
        dialog.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        present(dialog, animated: true)
    }

    @objc private func reorder(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: collection)
        switch gesture.state {
        case .began:
            guard filter == "star", !selecting193, !pinchInProgress,
                  let path = collection.indexPathForItem(at: point) else { return }
            stopRailMotion(restore: true)
            movingRank = collection.beginInteractiveMovementForItem(at: path)
            if movingRank { UISelectionFeedbackGenerator().selectionChanged() }
        case .changed where movingRank:
            collection.updateInteractiveMovementTargetPosition(point)
        case .ended where movingRank:
            movingRank = false
            collection.endInteractiveMovement()
        default:
            if movingRank { collection.cancelInteractiveMovement(); movingRank = false }
        }
    }
    private func beginSelection193() {
        guard !deleting193 else { return }; selecting193 = true; selectionHeader193()
        // Keep the collection alive while UIKit starts its two-finger selection interaction.
        for case let cell as MediaCell in collection.visibleCells { cell.selection193(active: true, selected: selected193.contains(cell.represented)) }
    }
    private func selectionHeader193() {
        if selecting193 { titleLabel.text = "已选 \(selected193.count)" }
        selectionMore.isHidden = !selecting193
        navButton.isHidden = !selecting193
        dockTouch341.isHidden = selecting193
        collectionTabs341.isHidden = selecting193 || (filter != "favorite" && filter != "star")
        navButton.accessibilityLabel = selecting193 ? "退出多选" : "导航菜单"
        moreButton.accessibilityLabel = selecting193 ? "管理所选项目" : "更多选项"
        selectionMore.accessibilityLabel = "切换全选"
        for (button, symbol) in [(navButton, selecting193 ? "xmark" : "line.3.horizontal"),
                                 (moreButton, "ellipsis"), (selectionMore, "checkmark.circle")] {
            button.isEnabled = !deleting193
            guard #available(iOS 13, *) else {
                button.setTitle(button === navButton ? (selecting193 ? "×" : "☰") : "•••", for: .normal)
                continue
            }
            let image = UIImage(systemName: symbol)
            button.setImage(image, for: .normal)
            if #available(iOS 15, *), var config = button.configuration {
                config.image = image
                button.configuration = config
            }
        }
        view.setNeedsLayout()
        if #available(iOS 15, *) {
            moreButton.removeTarget(self, action: #selector(chooseMode), for: .touchUpInside)
            moreButton.menu = UIMenu(children: selecting193 ? selectedActions() : displayMenu199())
            moreButton.showsMenuAsPrimaryAction = true
        }
    }
    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard selecting193, shown.indices.contains(indexPath.item) else { return }; selected193.remove(shown[indexPath.item].localIdentifier)
        (collectionView.cellForItem(at: indexPath) as? MediaCell)?.selection193(active: true, selected: false); selectionHeader193()
    }
    @available(iOS 13, *)
    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool { false }
    @available(iOS 13, *)
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard !pinchInProgress, !selecting193, !deleting193, sidebar193 == nil,
              !(filter == "star"), indexPaths.count == 1,
              let indexPath = indexPaths.first, shown.indices.contains(indexPath.item) else { return nil }
        let assetID = shown[indexPath.item].localIdentifier
        let thumbnail = (collectionView.cellForItem(at: indexPath) as? MediaCell)?.image.image
        let size = min(collectionView.bounds.width - 32, 440)
        let preview: UIContextMenuContentPreviewProvider? = thumbnail.map { image in
            return {
                guard size > 0, image.size.width > 0, image.size.height > 0 else { return nil }
                let ratio = image.size.width / image.size.height
                let controller = UIViewController()
                let photo = UIImageView(image: image)
                photo.contentMode = .scaleAspectFit
                photo.backgroundColor = .secondarySystemBackground
                controller.view = photo
                controller.preferredContentSize = CGSize(width: min(size, size * ratio), height: min(size, size / ratio))
                return controller
            }
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: preview) { [weak self] _ in
            let select = UIAction(title: "多选", image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in
                guard let self, !self.pinchInProgress, !self.deleting193,
                      let index = self.shown.firstIndex(where: { $0.localIdentifier == assetID }) else { return }
                self.beginSelection193()
                let path = IndexPath(item: index, section: 0)
                self.collection.selectItem(at: path, animated: false, scrollPosition: [])
                self.collectionView(self.collection, didSelectItemAt: path)
            }
            let open = UIAction(title: "打开", image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { [weak self] _ in
                guard let self, let path = self.menuPath193(assetID) else { return }
                self.collectionView(self.collection, didSelectItemAt: path)
            }
            let favorite = self?.storage.state.records[assetID]?.favorite == true
            let like = UIAction(title: favorite ? "取消喜爱" : "加入喜爱", image: UIImage(systemName: favorite ? "heart.slash" : "heart")) { [weak self] _ in
                guard let self, self.menuPath193(assetID) != nil else { return }
                self.storage.update { state in
                    var record = state.records[assetID] ?? MediaRecord()
                    record.favorite.toggle()
                    state.records[assetID] = record
                }
                do { try self.storage.save(); self.reload() } catch { self.selectionFailure193(error) }
            }
            let delete = UIAction(title: "删除", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self, let path = self.menuPath193(assetID) else { return }
                self.confirmDelete193([self.shown[path.item]])
            }
            var actions: [UIMenuElement] = [open, like, select]
            if let self, !self.storage.envelope.privateMode,
               let path = self.menuPath193(assetID), self.shown[path.item].native != nil {
                actions.append(UIAction(title: "加入 Private", image: UIImage(systemName: "lock.shield")) { [weak self] _ in
                    guard let self, let path = self.menuPath193(assetID) else { return }
                    self.importPrivate199?(self, [self.shown[path.item]])
                })
            }
            return UIMenu(children: actions + [delete])
        }
    }
    private func menuPath193(_ assetID: String) -> IndexPath? {
        guard viewIfLoaded?.window != nil, storage.isUnlocked193, !pinchInProgress, !deleting193,
              let index = shown.firstIndex(where: { $0.localIdentifier == assetID }) else { return nil }
        return IndexPath(item: index, section: 0)
    }
    @available(iOS 15, *)
    private func selectedActions() -> [UIMenuElement] {
        let unavailable: UIMenuElement.Attributes = selected193.isEmpty || deleting193 ? .disabled : []
        var actions: [UIMenuElement] = [UIAction(title: "加入喜爱", image: UIImage(systemName: "heart"),
                                                 attributes: unavailable) { [weak self] _ in
            guard let self else { return }
            self.storage.update { state in
                for id in self.selected193 {
                    var value = state.records[id] ?? MediaRecord()
                    value.favorite = true
                    state.records[id] = value
                }
            }
            do { try self.storage.save(); self.reload() } catch { self.selectionFailure193(error) }
        }]
        let originals = shown.filter { selected193.contains($0.localIdentifier) && $0.native != nil }
        if !storage.envelope.privateMode, !originals.isEmpty {
            actions.append(UIAction(title: "加入 Private", image: UIImage(systemName: "lock.shield"),
                                    attributes: unavailable) { [weak self] _ in
                guard let self else { return }
                self.importPrivate199?(self, originals)
            })
        }
        actions.append(UIAction(title: "删除所选项目", image: UIImage(systemName: "trash"),
                                attributes: unavailable.union(.destructive)) { [weak self] _ in
            self?.confirmBatchDelete193()
        })
        return actions
    }
    private func confirmBatchDelete193() {
        confirmDelete193(shown.filter { selected193.contains($0.localIdentifier) })
    }
    private func confirmDelete193(_ values: [MediaAsset193]) {
        guard !values.isEmpty, !deleting193 else { return }
        if !storage.envelope.privateMode && values.allSatisfy({ $0.native != nil }) {
            deleteProjects193(values)
            return
        }
        let nativeCount = values.filter { $0.native != nil }.count
        let alert = UIAlertController(title: "删除 \(values.count) 个项目？", message: nativeCount > 0 ? "系统图库项目还需通过苹果相册的删除确认。应用内加密副本仅删除应用保存的内容。" : "仅删除应用内加密副本，不删除系统相册或其他导入原件。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            self?.deleteProjects193(values)
        }); present(alert, animated: true)
    }
    private func deleteProjects193(_ values: [MediaAsset193]) {
        guard !deleting193 else { return }
        deleting193 = true; selectionHeader193()
        repository.deleteBatch193(values) { [weak self] removed, error in
            guard let self else { return }
            self.deleting193 = false; self.selected193.subtract(removed); self.reload()
            if let error { self.selectionFailure193(error) }
        }
    }
    private func selectionFailure193(_ error: Error) {
        guard view.window != nil, storage.isUnlocked193 else { return }
        let alert = UIAlertController(title: "操作未全部完成", message: mediaFailure193(error), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default)); present(alert, animated: true)
    }
    private func anchor(_ alert: UIAlertController) { alert.popoverPresentationController?.sourceView = moreButton; alert.popoverPresentationController?.sourceRect = moreButton.bounds }
    @objc private func synchronize() { if storage.envelope.privateMode && !selecting193 { repository.synchronize(); return }; if selecting193 { return }; repository.requestAccess { [weak self] allowed in if allowed { self?.repository.synchronize() } else { self?.permissionNotice() } } }
    private func permissionNotice() { let alert = UIAlertController(title: Strings.photos, message: Strings.text("请在系统设置中允许读取照片。仅保存在 iCloud 的原片不会联网下载。", "Allow Photos access in Settings. iCloud-only originals are never downloaded by Nocturne.", "設定で写真へのアクセスを許可してください。iCloud のみの元ファイルはダウンロードしません。", "請在系統設定允許讀取照片。不會下載僅存在 iCloud 的原片。"), preferredStyle: .alert); alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true) }
    @objc private func enteredForeground() {
        if presentedViewController == nil && view.window != nil {
            galleryVisible = true
            startMotion()
            updatePreviews()
        }
        #if !NOCTURNE_LEGACY
        scheduleDuplicateAnalysis()
        #endif
    }
    @objc private func enteredBackground() { galleryVisible = false; stopRailMotion(restore: false); stopMotion(); previews.values.forEach { $0.pause() }; if let record = clock.finish() { storage.update { $0.sessions.append(record) } }; try? storage.save() }
    func showRelease() {
        guard storage.state.settings.seenRelease != Release.version else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.presentedViewController == nil else { return }
            let alert = UIAlertController(title: "Nocturne · " + Release.version, message: Release.notes, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in self.storage.update { $0.settings.seenRelease = Release.version }; try? self.storage.save() }); self.present(alert, animated: true)
        }
    }
    private func time(_ value: Double) -> String { String(format: "%02d:%02d", Int(value.isFinite ? max(0, value) : 0) / 60, Int(value.isFinite ? max(0, value) : 0) % 60) }
}

#if !NOCTURNE_LEGACY
@available(iOS 14, *)
extension GalleryController: PHPickerViewControllerDelegate {
    private func choosePrivateOriginal193() {
        repository.requestAccess { [weak self] allowed in
            guard let self = self, self.view.window != nil, self.storage.envelope.privateMode else { return }
            guard allowed else { self.permissionNotice(); return }
            var configuration = PHPickerConfiguration(photoLibrary: .shared())
            configuration.selectionLimit = 1
            configuration.filter = .any(of: [.images, .videos])
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            self.present(picker, animated: true)
        }
    }
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self, self.view.window != nil, self.storage.envelope.privateMode,
                  self.storage.isUnlocked193, let result = results.first else { return }
            guard let identifier = result.assetIdentifier,
                  let original = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
                self.permissionNotice()
                return
            }
            self.repository.moveToPrivate193(MediaAsset193(original), removeOriginal: false) { [weak self] result in
                if case .failure = result, let self = self, self.view.window != nil {
                    let notice = UIAlertController(title: "导入未完成", message: "系统原片仍保留。", preferredStyle: .alert)
                    notice.addAction(UIAlertAction(title: "好", style: .default))
                    self.present(notice, animated: true)
                }
            }
        }
    }
}
#endif

private final class PrivateDuplicateList204: UITableViewController {
    private let groups: [[EncryptedMedia193]]
    private weak var gallery: GalleryController?
    private let lease: Int

    init(groups: [[EncryptedMedia193]], gallery: GalleryController, lease: Int) {
        self.groups = groups
        self.gallery = gallery
        self.lease = lease
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Private 重复项目"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
        if groups.isEmpty {
            let label = UILabel()
            label.text = "没有找到完全重复的项目"
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
            label.numberOfLines = 0
            tableView.backgroundView = label
        }
    }

    @objc private func close() { dismiss(animated: true) }

    override func numberOfSections(in tableView: UITableView) -> Int { groups.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { groups[section].count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        "完全重复 · \(groups[section].count) 项"
    }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "privateDuplicate") ??
            UITableViewCell(style: .subtitle, reuseIdentifier: "privateDuplicate")
        let media = groups[path.section][path.row]
        cell.textLabel?.text = (media.cover ?? media.video)?.filename ?? "Private 项目"
        cell.detailTextLabel?.text = DateFormatter.localizedString(from: media.imported, dateStyle: .medium, timeStyle: .short)
        cell.accessoryType = .disclosureIndicator
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        gallery?.openPrivateDuplicate204(groups[path.section], selected: path.row, lease: lease, from: self)
    }
}


private final class GalleryHeaderChrome: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Owns the full-screen background while the page slides over the gallery.
private final class GallerySubpageNavigation: UINavigationController {
    let slide = GalleryPageSlide()
    override var childForStatusBarStyle: UIViewController? { topViewController }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.isOpaque = true
        view.accessibilityViewIsModal = true
        slide.installEdge(on: self) { [weak self] in
            self?.viewControllers.count == 1
        }
    }

    override init(rootViewController: UIViewController) {
        super.init(rootViewController: rootViewController)
        slide.configure(self)
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class GalleryPageSlide: NSObject, UIViewControllerTransitioningDelegate, UIGestureRecognizerDelegate {
    private weak var page: UIViewController?
    private var canReturn: (() -> Bool)?
    private var driver: UIPercentDrivenInteractiveTransition?
    var finished: ((Bool, Bool) -> Void)?
    var reduceMotion = false

    func configure(_ page: UIViewController) {
        page.modalPresentationStyle = .overFullScreen
        page.transitioningDelegate = self
    }

    func installEdge(on page: UIViewController, canReturn: @escaping () -> Bool) {
        self.page = page
        self.canReturn = canReturn
        let edge = UIPanGestureRecognizer(target: self, action: #selector(returnFromEdge(_:)))
        edge.maximumNumberOfTouches = 1
        edge.delegate = self
        page.view.addGestureRecognizer(edge)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let page = page, page.presentedViewController == nil, canReturn?() == true else { return false }
        if #available(iOS 13, *), page.isModalInPresentation { return false }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let translation = pan.translation(in: page.view)
        let origin = pan.location(in: page.view).x - translation.x
        let velocity = pan.velocity(in: page.view)
        return origin <= 34 && velocity.x > abs(velocity.y) &&
            driver == nil && !page.isBeingPresented && !page.isBeingDismissed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let scroll = otherGestureRecognizer.view as? UIScrollView else { return false }
        return otherGestureRecognizer === scroll.panGestureRecognizer &&
            scroll.contentSize.width <= scroll.bounds.width + 1
    }

    @objc private func returnFromEdge(_ gesture: UIPanGestureRecognizer) {
        guard let page = page else { return }
        let width = max(1, page.view.bounds.width)
        let offset = gesture.translation(in: page.view.superview).x
        let progress = min(1, max(0, offset / width))
        switch gesture.state {
        case .began:
            let transition = UIPercentDrivenInteractiveTransition()
            transition.completionCurve = .easeOut
            driver = transition
            page.dismiss(animated: true)
        case .changed: driver?.update(progress)
        case .ended:
            let velocity = gesture.velocity(in: page.view.superview).x
            let projected = progress + max(0, velocity) * 0.16 / width
            if progress > 0.30 || (progress > 0.045 && projected > 0.27) {
                driver?.completionSpeed = min(2.2, max(1.35, velocity / 650))
                driver?.finish()
            } else {
                driver?.completionSpeed = 1.35
                driver?.cancel()
            }
            driver = nil
        case .cancelled, .failed:
            driver?.cancel()
            driver = nil
        default: break
        }
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? { driver }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        SlideAnimator(entering: true, slide: self)
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        SlideAnimator(entering: false, slide: self)
    }

    private final class SlideAnimator: NSObject, UIViewControllerAnimatedTransitioning {
        let entering: Bool
        private let slide: GalleryPageSlide
        init(entering: Bool, slide: GalleryPageSlide) {
            self.entering = entering
            self.slide = slide
        }
        func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval {
            (UIAccessibility.isReduceMotionEnabled || slide.reduceMotion) && context?.isInteractive != true ? 0 : 0.26
        }
        func animateTransition(using context: UIViewControllerContextTransitioning) {
            let key: UITransitionContextViewKey = entering ? .to : .from
            guard let moving = context.view(forKey: key) else { context.completeTransition(false); return }
            let container = context.containerView
            let outside = CGAffineTransform(translationX: container.bounds.width, y: 0)
            if entering {
                moving.frame = container.bounds
                container.addSubview(moving)
            }
            if entering { moving.transform = outside }
            let duration = transitionDuration(using: context)
            let animations = {
                moving.transform = self.entering ? .identity : outside
            }
            let completion = {
                let cancelled = context.transitionWasCancelled
                if (!self.entering && !cancelled) || (self.entering && cancelled) { moving.removeFromSuperview() }
                moving.transform = .identity
                self.slide.finished?(self.entering, cancelled)
                context.completeTransition(!cancelled)
            }
            if context.isInteractive {
                UIView.animate(withDuration: duration, delay: 0, options: .curveLinear,
                               animations: animations, completion: { _ in completion() })
            } else if duration == 0 {
                animations()
                completion()
            } else {
                let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.23, y: 0.80),
                                                    controlPoint2: CGPoint(x: 0.26, y: 1.0))
                let animator = UIViewPropertyAnimator(duration: duration, timingParameters: curve)
                animator.addAnimations(animations)
                animator.addCompletion { _ in completion() }
                animator.startAnimation()
            }
        }
    }
}

private final class GalleryDockTouchSurface341: UIView {
    weak var tabBar: UITabBar?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let tabBar = tabBar, !tabBar.isHidden else { return false }
        return convert(tabBar.bounds, from: tabBar).contains(point)
    }
}

private final class GalleryMoreAction341: UIButton {
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        addTarget(self, action: #selector(run), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { return nil }

    @objc private func run() { action() }
}
