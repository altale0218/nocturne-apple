import UIKit
import CryptoKit
import Security

extension UISwitch {
    static func settingsToggle(isOn: Bool, tint: UIColor? = nil) -> UISwitch {
        let control = UISwitch()
        if #available(iOS 14, *) { control.preferredStyle = .sliding }
        control.onTintColor = tint
        control.isOn = isOn
        control.sizeToFit()
        return control
    }
}

final class SettingsController: UITableViewController, UIAdaptivePresentationControllerDelegate, UISearchResultsUpdating, UISearchControllerDelegate {
    let storage: SecureStorage
    var changed: (() -> Void)?, modeChanged: (() -> Void)?
    private var sections: [[String]] = []
    private var titles: [String] = []
    private var pendingGalleryRefresh = false
    private var switchSave: DispatchWorkItem?
    private var query = ""
    private var searchRefresh: DispatchWorkItem?
    private var changingPassword = false
    private var selectedSetting: IndexPath?
    #if !NOCTURNE_LEGACY
    private var archiveCleanup: Task<Void, Never>?
    private var archiveProgress: String?
    #endif
    init(storage: SecureStorage) { self.storage = storage; if #available(iOS 13, *) { super.init(style: .insetGrouped) } else { super.init(style: .grouped) } }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad(); title = Strings.settings
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(done))
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 56
        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.delegate = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = Strings.text("搜索设置", "Search settings", "設定を検索", "搜尋設定")
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        refreshTitles()
        refreshSections()
        applyAppearance()
    }
    private func refreshSections() {
        let p = storage.state.settings
        sections = [["appearance", "accent", "language", "motion"],
                    ["size", "square", "names", "views", "duration"],
                    ["filmstrip", "swipeDismiss", "date", "fine"],
                    ["videoDoubleTap", "viewerMuted", "hold", "openMark"],
                    ["preview"], ["mode", "boundary", "privacy"], []]
        sections[6].append("storageAudit")
        if #available(iOS 15, *) { sections[6].append("crashReport") }
        if p.squareTiles { sections[1].insert("squareCorners", at: 2) }
        if storage.envelope.privateMode {
            sections[5].insert(contentsOf: ["password", "biometric"], at: 1)
            sections[6].append("localReleaseNotes")
        }
        #if !NOCTURNE_LEGACY
        if !storage.envelope.privateMode { sections[6].append("releaseMotionArchive") }
        if #available(iOS 16.2, *), !storage.envelope.privateMode {
            if NocturneTaskActivity.shipped { sections[4].append(contentsOf: ["activityCache", "activitySync", "activityDuplicateReview", "activityTest"]) }
            else { sections[4].append("activityUnavailable") }
        }
        #endif
        if p.previewVideos { sections[4].append("limit"); sections[4].append("markLoop"); if p.markerPreview122 == true { sections[4].append("markWindow") } }

        if p.videoDoubleTap204 ?? true { sections[3].insert(contentsOf: ["back", "forward"], at: 1) }
        if (p.openAtMarker122 ?? true) || p.markerPreview122 == true { sections[3].append("lead") }
        if !query.isEmpty {
            for section in sections.indices {
                if !titles[section].localizedCaseInsensitiveContains(query) {
                    sections[section] = sections[section].filter { label($0).localizedCaseInsensitiveContains(query) }
                }
            }
        }
    }
    func updateSearchResults(for searchController: UISearchController) {
        searchRefresh?.cancel()
        let next = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != query else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.query != next else { return }
            self.query = next
            let previous = self.sections
            self.refreshSections()
            if previous != self.sections { UIView.performWithoutAnimation { self.tableView.reloadData() } }
        }
        searchRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
    }
    func willPresentSearchController(_ searchController: UISearchController) {
        if tableView.isDecelerating { tableView.setContentOffset(tableView.contentOffset, animated: false) }
    }
    private func refreshTitles() {
        titles = [Strings.text("外观", "Appearance", "外観", "外觀"), Strings.text("主页", "Gallery", "ギャラリー", "主頁"),
                  Strings.text("查看器", "Viewer", "ビューアー", "檢視器"), Strings.text("播放", "Playback", "再生", "播放"),
                  Strings.text("性能", "Performance", "性能", "效能"), "Private · " + Strings.text("隐私", "Privacy", "プライバシー", "隱私"),
                  Strings.text("存储与诊断", "Storage and diagnostics", "ストレージと診断", "儲存與診斷")]

    }
    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].isEmpty ? nil : titles[section] }
    private var languageOptions: [(value: String, title: String)] {
        [
            ("zh-Hans", Strings.text("简体中文", "Simplified Chinese", "簡体字中国語", "簡體中文")),
            ("en", Strings.text("英语", "English", "英語", "英文")),
            ("zh-Hant", Strings.text("繁体中文", "Traditional Chinese", "繁体字中国語", "繁體中文")),
            ("ja", Strings.text("日语", "Japanese", "日本語", "日文"))
        ]
    }

    private func appearanceTitle(_ value: Appearance) -> String {
        switch value {
        case .system: return Strings.text("跟随系统", "Follow system", "システムに従う", "跟隨系統")
        case .light: return Strings.text("浅色", "Light", "ライト", "淺色")
        case .dark: return Strings.text("深色", "Dark", "ダーク", "深色")
        }
    }

    private var appearanceOptions: [Appearance] { [.system, .light, .dark] }

    private func label(_ id: String) -> String {
        if id == "crashReport" { return Strings.text("上传崩溃报告", "Upload crash report", "クラッシュレポートを送信", "上傳當機報告") }
        if id == "storageAudit" { return Strings.text("本机存储明细", "Local storage details", "端末のストレージ内訳", "本機儲存明細") }
        switch id {
        case "filmstrip": return Strings.text("显示底部预览条", "Show the filmstrip", "プレビュー列を表示", "顯示底部預覽條")
        case "swipeDismiss": return Strings.text("下滑退出查看器", "Swipe down to close viewer", "下にスワイプして閉じる", "下滑退出檢視器")
        case "viewerMuted": return Strings.text("查看器默认静音", "Mute viewer by default", "既定でミュート", "檢視器預設靜音")
        case "videoDoubleTap": return Strings.text("双击视频左右快退／快进", "Double-tap video to skip", "動画をダブルタップして移動", "雙擊影片左右快退／快進")
        case "privacy": return Strings.text("隐私政策", "Privacy policy", "プライバシーポリシー", "隱私權政策")
        case "password": return Strings.text("更改密码", "Change password", "パスワードを変更", "更改密碼")
        case "size": return Strings.text("片源大小", "Media size", "表示サイズ", "片源大小")
        case "date": return Strings.text("显示拍摄日期", "Show captured date", "撮影日を表示", "顯示拍攝日期")
        case "fine": return Strings.text("精细拖动 · 每帧点数", "Fine scrub · points per frame", "精密移動・1フレームのポイント数", "精細拖動・每幀點數")
        case "hold": return Strings.text("长按 2×，拖到底部锁定", "Hold 2×, drag down to lock", "長押し2倍速・下端で固定", "長按 2×，拖到底部鎖定")
        case "openMark": return Strings.text("预览未就绪时从标点前打开", "Open near marker if preview not ready", "プレビュー未準備時はマーク前から開く", "預覽未就緒時從標點前開啟")
        case "lead": return Strings.text("标点前秒数", "Seconds before marker", "マーク前の秒数", "標點前秒數")
        case "markLoop": return Strings.text("从标点循环预览", "Preview around marker", "マークから繰り返す", "從標點循環預覽")
        case "markWindow": return Strings.text("标点预览循环时长", "Marker preview loop duration", "マークプレビューの長さ", "標點預覽循環時長")
        case "appearance": return Strings.text("深浅色", "Appearance", "外観", "深淺色")
        case "square": return Strings.text("1:1方形缩略图", "Square thumbnails (1:1)", "正方形のサムネイル（1:1）", "1:1 方形縮圖")
        case "squareCorners": return Strings.text("1:1卡片保留圆角", "Round square thumbnail corners", "正方形サムネイルの角を丸くする", "1:1 縮圖保留圓角")
        case "biometric": return Strings.text("生物识别解锁", "Biometric unlock", "生体認証でロック解除", "生物辨識解鎖")
        case "language": return Strings.text("语言", "Language", "言語", "語言")
        case "accent": return Strings.text("主题色", "Accent color", "アクセントカラー", "主題色")
        case "motion": return Strings.text("减少动态效果", "Reduce motion", "視差効果を減らす", "減少動態效果")
        case "names": return Strings.text("按拍摄日期分组", "Group by capture date", "撮影日ごとにまとめる", "按拍攝日期分組")
        case "views": return Strings.text("显示观看次数", "Show view counts", "閲覧回数を表示", "顯示觀看次數")
        case "duration": return Strings.text("显示视频时长", "Show video duration", "動画の長さを表示", "顯示影片時長")
        case "sync": return Strings.text("开启自动同步", "Sync on open", "起動時に同期", "開啟自動同步")
        case "activityCache": return Strings.text("实时活动 · 缩略图准备", "Live Activity · Thumbnail preparation", "ライブアクティビティ・サムネイルの準備", "即時動態 · 縮圖準備")
        case "activitySync": return Strings.text("实时活动 · 图库同步", "Live Activity · Library sync", "ライブアクティビティ・ライブラリ同期", "即時動態 · 圖庫同步")
        case "activityDuplicateReview": return Strings.text("实时活动 · 重复与相似项目", "Live Activity · Duplicate and similar items", "ライブアクティビティ・重複と類似項目", "即時動態 · 重複與相似項目")
        case "activityTest": return Strings.text("测试灵动岛 · 20 秒", "Test Dynamic Island · 20 seconds", "Dynamic Island をテスト・20秒", "測試動態島 · 20 秒")
        case "releaseMotionArchive": return Strings.text("释放实况原件归档", "Free Live Photo archive storage", "Live Photos のオリジナルアーカイブを解放", "釋放原況照片原始檔封存")
        case "activityUnavailable": return Strings.text("实时活动 · 当前安装包未包含扩展", "Live Activities · Extension unavailable", "ライブアクティビティ・機能拡張なし", "即時動態 · 目前安裝包未包含延伸功能")
        case "preview": return Strings.text("同时预览视频", "Video previews", "動画プレビュー", "同時預覽影片")
        case "limit": return Strings.text("并行视频上限", "Preview limit", "同時動画の上限", "並行影片上限")
        case "back": return Strings.text("双击左侧回退", "Double-tap left rewind", "左をダブルタップで戻る", "雙擊左側後退")
        case "forward": return Strings.text("双击右侧前进", "Double-tap right forward", "右をダブルタップで進む", "雙擊右側前進")
        case "mode": return storage.envelope.privateMode ? Strings.text("返回普通图库", "Switch to ordinary", "通常モードに変更", "切換普通模式") : Strings.text("打开 Private", "Enable Private", "Private を有効化", "啟用 Private")
        case "boundary": return Strings.text("保护范围与性能影响", "Protection and performance", "保護範囲と性能への影響", "保護範圍與效能影響")
        default: return "Nocturne · " + Release.version
        }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "setting")
        let id = sections[indexPath.section][indexPath.row], p = storage.state.settings
        cell.detailTextLabel?.text = nil
        #if !NOCTURNE_LEGACY
        if id == "releaseMotionArchive" { cell.detailTextLabel?.text = archiveProgress }
        #endif
        cell.textLabel?.text = label(id); cell.textLabel?.font = .systemFont(ofSize: 14); cell.textLabel?.numberOfLines = 2
        var switchValue: Bool?
        switch id {
        case "square": switchValue = p.squareTiles
        case "squareCorners": switchValue = p.roundedSquare
        case "motion": switchValue = p.reducedMotion
        case "names": switchValue = p.groupDates199 ?? true
        case "views": switchValue = p.showViews
        case "duration": switchValue = p.showDuration
        case "preview": switchValue = p.previewVideos
        case "date": switchValue = p.showDate122 ?? true
        case "hold": switchValue = p.holdSpeed122 ?? true
        case "openMark": switchValue = p.openAtMarker122 ?? true
        case "markLoop": switchValue = p.markerPreview122 ?? false
        case "filmstrip": switchValue = p.showFilmstrip204 ?? true
        case "swipeDismiss": switchValue = p.swipeDismiss199 ?? true
        case "viewerMuted": switchValue = p.viewerMuted204 ?? false
        case "videoDoubleTap": switchValue = p.videoDoubleTap204 ?? true
        default: switchValue = nil
        }
        #if !NOCTURNE_LEGACY
        if #available(iOS 16.2, *) {
            if id == "activityCache" { switchValue = NocturneTaskActivity.wants(.cache) }
            if id == "activitySync" { switchValue = NocturneTaskActivity.wants(.sync) }
            if id == "activityDuplicateReview" { switchValue = NocturneTaskActivity.wants(.duplicateReview) }
        }
        #endif
        if let value = switchValue {
            let tint = Theme.accent(p.accentHex)
            let toggle = (cell.accessoryView as? UISwitch) ?? .settingsToggle(isOn: value, tint: tint)
            cell.clipsToBounds = false
            toggle.removeTarget(self, action: #selector(toggled(_:)), for: .valueChanged)
            toggle.accessibilityIdentifier = id
            toggle.accessibilityLabel = cell.textLabel?.text
            if toggle.onTintColor != tint { toggle.onTintColor = tint }
            if toggle.isOn != value { toggle.setOn(value, animated: false) }
            toggle.addTarget(self, action: #selector(toggled(_:)), for: .valueChanged)
            cell.accessoryType = .none
            cell.accessoryView = toggle
            cell.selectionStyle = .none
        } else {
            cell.accessoryView = nil
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
        }
        #if !NOCTURNE_LEGACY
        if #available(iOS 16.2, *), (["activityCache", "activitySync", "activityDuplicateReview"].contains(id)), !NocturneTaskActivity.systemEnabled {
            cell.detailTextLabel?.text = "系统已关闭"
        }
        #endif
        if id == "size", let index = GalleryRules122.gallerySizes.firstIndex(of: p.sizePreset) { cell.detailTextLabel?.text = GalleryRules122.gallerySizeTitles[index] }
        if id == "lead" { cell.detailTextLabel?.text = "\(Int(p.markerLead)) s" }
        if id == "markWindow" { cell.detailTextLabel?.text = "\(Int(p.markerWindow)) s" }
        if id == "fine" { cell.detailTextLabel?.text = "\(p.finePixels) pt" }
        if id == "language" { cell.detailTextLabel?.text = languageOptions.first { $0.value == Strings.language }?.title }
        if id == "biometric" { cell.detailTextLabel?.text = storage.envelope.biometric193 == true ? Strings.text("已启用", "Enabled", "有効", "已啟用") : Strings.text("未启用", "Disabled", "無効", "未啟用") }
        if id == "appearance" { cell.detailTextLabel?.text = appearanceTitle(p.appearance) }
        cell.accessibilityIdentifier = id == "accent" ? "settings-accent" : nil
        if id == "accent" {
            let swatch = UIView(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
            swatch.backgroundColor = Theme.accent(p.accentHex)
            swatch.layer.cornerRadius = 12
            swatch.layer.borderColor = UIColor.separator.cgColor
            swatch.layer.borderWidth = 1 / UIScreen.main.scale
            cell.accessoryView = swatch
            cell.accessibilityValue = p.accentHex ?? "#2969DB"
        } else {
            cell.accessibilityValue = nil
        }
        if id == "limit" { cell.detailTextLabel?.text = String(p.maximumPreviews) }
        if id == "back" { cell.detailTextLabel?.text = "\(Int(p.skipBackward)) s" }
        if id == "forward" { cell.detailTextLabel?.text = "\(Int(p.skipForward)) s" }
        if #available(iOS 14, *), let menu = settingsMenu(id) {
            let button = UIButton(type: .system)
            button.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            button.setImage(UIImage(systemName: "chevron.up.chevron.down"), for: .normal)
            button.accessibilityLabel = label(id)
            button.accessibilityValue = cell.detailTextLabel?.text
            button.menu = menu
            button.showsMenuAsPrimaryAction = true
            cell.accessoryType = .none
            cell.accessoryView = button
            cell.selectionStyle = .none
        }
        return cell
    }

    @available(iOS 14, *)
    private func settingsMenu(_ id: String) -> UIMenu? {
        let names: [String]
        let values: [String]
        let selected: String
        let apply: (inout LibraryState, String) -> Void
        let preferences = storage.state.settings
        switch id {
        case "size":
            names = GalleryRules122.gallerySizeTitles
            values = GalleryRules122.gallerySizes.map { String($0) }
            selected = String(preferences.sizePreset)
            apply = { $0.settings.gallerySize122 = Int($1) }
        case "language":
            names = languageOptions.map(\.title)
            values = languageOptions.map(\.value)
            selected = Strings.language
            apply = { state, value in state.settings.language = value; Strings.language = value }
        case "appearance":
            names = appearanceOptions.map(appearanceTitle)
            values = appearanceOptions.map(\.rawValue)
            selected = preferences.appearance.rawValue
            apply = { state, value in
                if let appearance = Appearance(rawValue: value) { state.settings.appearance = appearance }
            }
        default:
            return nil
        }
        return UIMenu(title: label(id), children: zip(names, values).map { name, value in
            UIAction(title: name, state: selected == value ? .on : .off) { [weak self] _ in
                self?.applyChoice(value, apply: apply)
            }
        })
    }

    @objc private func toggled(_ sender: UISwitch) {
        #if !NOCTURNE_LEGACY
        if #available(iOS 16.2, *) {
            switch sender.accessibilityIdentifier {
            case "activityCache": NocturneTaskActivity.setEnabled(sender.isOn, for: .cache); return
            case "activitySync": NocturneTaskActivity.setEnabled(sender.isOn, for: .sync); return
            case "activityDuplicateReview": NocturneTaskActivity.setEnabled(sender.isOn, for: .duplicateReview); return
            default: break
            }
        }
        #endif
        storage.update { state in
            switch sender.accessibilityIdentifier {
            case "filmstrip": state.settings.showFilmstrip204 = sender.isOn
            case "swipeDismiss": state.settings.swipeDismiss199 = sender.isOn
            case "viewerMuted": state.settings.viewerMuted204 = sender.isOn
            case "videoDoubleTap": state.settings.videoDoubleTap204 = sender.isOn
            case "names":
                if sender.isOn && (state.settings.sortGallery199 ?? 0) >= 2 { state.settings.sortGallery199 = 0 }
            default: break
            }
            switch sender.accessibilityIdentifier { case "square": state.settings.squareTiles193 = sender.isOn; case "squareCorners": state.settings.roundedSquare193 = sender.isOn; case "motion": state.settings.reducedMotion = sender.isOn; case "names": state.settings.groupDates199 = sender.isOn; case "views": state.settings.showViews = sender.isOn; case "duration": state.settings.showDuration = sender.isOn; case "sync": state.settings.automaticSync = sender.isOn; case "preview": state.settings.previewVideos = sender.isOn; case "date": state.settings.showDate122 = sender.isOn; case "hold": state.settings.holdSpeed122 = sender.isOn; case "openMark": state.settings.openAtMarker122 = sender.isOn; case "markLoop": state.settings.markerPreview122 = sender.isOn; default: break }
        }
        scheduleSwitchSave()
        pendingGalleryRefresh = true
        let previous = sections
        refreshSections()

        var removed: [IndexPath] = []
        var inserted: [IndexPath] = []
        for section in sections.indices {
            let before = Set(previous[section]), after = Set(sections[section])
            for (row, id) in previous[section].enumerated() where !after.contains(id) {
                removed.append(IndexPath(row: row, section: section))
            }
            for (row, id) in sections[section].enumerated() where !before.contains(id) {
                inserted.append(IndexPath(row: row, section: section))
            }
        }
        if !removed.isEmpty || !inserted.isEmpty {
            tableView.performBatchUpdates {
                tableView.deleteRows(at: removed, with: .automatic)
                tableView.insertRows(at: inserted, with: .automatic)
            }
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        selectedSetting = indexPath
        tableView.deselectRow(at: indexPath, animated: true)
        let id = sections[indexPath.section][indexPath.row]
        if #available(iOS 14, *), (tableView.cellForRow(at: indexPath)?.accessoryView as? UIButton)?.menu != nil { return }
        switch id {
        case "privacy": showPrivacyChoices()
        case "password": showPasswordChange()
        case "size":
            let values = GalleryRules122.gallerySizes.map { String($0) }
            choices(id, names: GalleryRules122.gallerySizeTitles, values: values) { $0.settings.gallerySize122 = Int($1) }
        case "lead": number(id, current: storage.state.settings.markerLead, range: 0...120) { $0.settings.markerLead122 = $1 }
        case "markWindow": number(id, current: storage.state.settings.markerWindow, range: 1...120) { $0.settings.markerWindow122 = $1 }
        case "fine": number(id, current: storage.state.settings.finePixels, range: 1...6) { $0.settings.finePixels122 = $1 }
        case "biometric": configureBiometric193()
        case "language": choices(id, names: languageOptions.map(\.title), values: languageOptions.map(\.value)) { state, value in state.settings.language = value; Strings.language = value }
        case "appearance": choices(id, names: appearanceOptions.map(appearanceTitle), values: appearanceOptions.map(\.rawValue)) { state, value in
            if let appearance = Appearance(rawValue: value) { state.settings.appearance = appearance }
        }
        case "accent": chooseAccent()
        case "limit": number(id, current: Double(storage.state.settings.maximumPreviews), range: 1...16) { $0.settings.maximumPreviews = Int($1) }
        case "back": number(id, current: storage.state.settings.skipBackward, range: 1...120) { $0.settings.skipBackward = $1 }
        case "forward": number(id, current: storage.state.settings.skipForward, range: 1...120) { $0.settings.skipForward = $1 }
        case "mode": changeMode()
        case "boundary": message(label(id), Strings.text("缓存始终经过认证加密。Private 增加每次开启的密码验证，影响解锁耗时；不会逐帧验证密码或降低原片分辨率。系统相册中的原片仍由系统管理，不会因为开启 Private 自动隐藏或加密复制。本工程未经过安全审计。", "Caches always use authenticated encryption. Private adds startup password verification, affecting unlock time, not per-frame playback or original resolution. Originals in Photos remain managed by the system and are not hidden or copied by enabling Private. This engineering preview has not had a security audit.", "キャッシュは常に認証付き暗号化。Private は起動時のパスワード検証を追加し、解除時間に影響します。フレーム処理や元画像の解像度は変えません。システム写真の元ファイルは自動的に非表示や複製になりません。セキュリティ監査は未実施です。", "快取始終使用驗證加密。Private 增加啟動密碼驗證，影響解鎖時間，不影響逐幀播放與原片解析度。系統相簿原片不會自動隱藏或加密複製。本工程未經安全審計。"))
        case "activityUnavailable": message("实时活动", "此安装包省略了实时活动扩展。请安装保留扩展的完整 IPA，并在 iOS 的 Nocturne 设置中允许实时活动。")
        #if !NOCTURNE_LEGACY
        case "activityTest":
            if #available(iOS 16.2, *) {
                guard NocturneTaskActivity.systemEnabled else {
                    message(label(id), "请到 iOS 的 Nocturne 设置中允许实时活动，再重试。")
                    return
                }
                do { try NocturneTaskActivity.startTest() }
                catch { message(label(id), "iOS 未能启动实时活动。请检查系统设置后重试。") }
            }
        case "releaseMotionArchive": confirmArchiveRelease()
        #endif
        case "storageAudit": showStorageAudit()
        case "crashReport": if #available(iOS 15, *) { CrashReports209.shared.present(from: self) }
        case "localReleaseNotes": message("Nocturne · " + Release.version, Release.notes + "\n\n" + Release.history)
        default: break
        }
    }
    #if !NOCTURNE_LEGACY
    private func confirmArchiveRelease() {
        if archiveCleanup != nil {
            let running = UIAlertController(title: "正在核验实况照片", message: archiveProgress, preferredStyle: .alert)
            running.addAction(UIAlertAction(title: "继续核验", style: .cancel))
            running.addAction(UIAlertAction(title: "停止核验", style: .default) { [weak self] _ in self?.archiveCleanup?.cancel() })
            present(running, animated: true)
            return
        }
        guard let lease = try? storage.resourceLease193() else { return }
        let alert = UIAlertController(title: "释放实况原件归档？",
            message: "仅释放已核验保存在系统相册中的实况照片所对应的 Android 原件副本。保留系统实况和查重记录。允许 iCloud 回读时，系统可联网读取对应的实况资源。日后如需逐字节还原 Android 文件，请保留 Android 原件或另外备份。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: "仅核验本机并释放", style: .destructive) { [weak self] _ in
            self?.releaseArchive(lease: lease, allowICloud: false)
        })
        alert.addAction(UIAlertAction(title: "允许 iCloud 回读并释放", style: .destructive) { [weak self] _ in
            self?.releaseArchive(lease: lease, allowICloud: true)
        })
        present(alert, animated: true)
    }

    private func releaseArchive(lease: Int, allowICloud: Bool) {
        let storage = self.storage
        showArchiveProgress("正在读取相册")
        archiveCleanup = Task.detached(priority: .utility) { [weak self] in
            let archive = XiaomiOriginalArchive(storage: storage, lease: lease)
            let result: String
            do {
                let summary = try await archive.releaseVerified(library: PhotoSyncLibrary(storage: storage), allowICloud: allowICloud) { [weak self] done, total in
                    DispatchQueue.main.async { self?.showArchiveProgress("核验 \(done) / \(total)") }
                }
                let lines = XiaomiOriginalArchive.ReleaseStatus.allCases.compactMap { status -> String? in
                    guard let amount = summary.amounts[status] else { return nil }
                    let size = ByteCountFormatter.string(fromByteCount: amount.bytes, countStyle: .file)
                    return "\(status.rawValue) · \(amount.count) 份 · \(size)"
                }
                result = lines.isEmpty ? "未发现实况原件归档。" : lines.joined(separator: "\n")
            } catch {
                result = Task.isCancelled ? "已停止。可以再次运行以继续核验。" : "未能完成核验。请检查相册访问权限后再试。"
            }
            await self?.finishArchiveRelease(result)
        }
    }

    private func showArchiveProgress(_ progress: String?) {
        archiveProgress = progress
        guard let row = sections[6].firstIndex(of: "releaseMotionArchive") else { return }
        tableView.cellForRow(at: IndexPath(row: row, section: 6))?.detailTextLabel?.text = progress
    }

    private func finishArchiveRelease(_ result: String) {
        archiveCleanup = nil
        showArchiveProgress(nil)
        guard viewIfLoaded?.window != nil else { return }
        if let alert = presentedViewController as? UIAlertController, alert.title == "正在核验实况照片" {
            alert.dismiss(animated: true) { [weak self] in self?.message("实况原件归档", result) }
        } else if presentedViewController == nil {
            message("实况原件归档", result)
        }
    }
    #endif
    private func showStorageAudit() {
        let root = storage.root
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let files = FileManager.default
            let parent = root.deletingLastPathComponent()
            let categories = [("缩略图与预览缓存", "Cache"), ("同步实况原件归档", "AlbumOriginals"),
                ("同步临时文件", "AlbumStaging"), ("同步回执", "AlbumSync"),
                ("Private 媒体", "Media193"), ("临时导出文件", "ProtectedExport193")]
            let roots = ["Nocturne", "NocturneOrdinary193", "NocturnePrivate193"].map {
                parent.appendingPathComponent($0, isDirectory: true)
            }
            var lines: [String] = []
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            for (title, name) in categories {
                var bytes: Int64 = 0
                for library in roots {
                    guard let entries = files.enumerator(at: library.appendingPathComponent(name), includingPropertiesForKeys: keys)
                        else { continue }
                    for case let url as URL in entries {
                        autoreleasepool {
                            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                                  values.isSymbolicLink != true else { return }
                            bytes += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
                        }
                    }
                }
                lines.append(title + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
            let summary = lines.joined(separator: "\n")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.viewIfLoaded?.window != nil, self.presentedViewController == nil else { return }
                self.message("本机存储明细", summary)
            }
        }
    }
    private func applyChoice(_ value: String, apply: (inout LibraryState, String) -> Void) {
        self.storage.update { apply(&$0, value) }
                try? self.storage.save()
        self.title = Strings.settings
        navigationItem.searchController?.searchBar.placeholder = Strings.text("搜索设置", "Search settings", "設定を検索", "搜尋設定")
        self.applyAppearance()
        self.refreshTitles()
        self.refreshSections()
        self.tableView.reloadData()
        self.applyGallerySettings()
    }
    private func choices(_ id: String, names: [String], values: [String], apply: @escaping (inout LibraryState, String) -> Void) {
        let alert = UIAlertController(title: label(id), message: nil, preferredStyle: .alert)
        for (name, value) in zip(names, values) {
            alert.addAction(UIAlertAction(title: name, style: .default) { _ in
                self.applyChoice(value, apply: apply)
            })
        }
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        alert.popoverPresentationController?.sourceView = tableView
        if let selectedSetting = selectedSetting, let cell = tableView.cellForRow(at: selectedSetting) {
            alert.popoverPresentationController?.sourceRect = cell.frame
        } else {
            alert.popoverPresentationController?.sourceRect = CGRect(x: tableView.bounds.midX, y: tableView.bounds.midY, width: 1, height: 1)
        }
        present(alert, animated: true)
    }
    private func number(_ id: String, current: Double, range: ClosedRange<Double>, apply: @escaping (inout LibraryState, Double) -> Void) {
        let alert = UIAlertController(title: label(id), message: "\(range.lowerBound)–\(range.upperBound)", preferredStyle: .alert)
        alert.addTextField { $0.text = String(current); $0.keyboardType = .decimalPad }
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            guard let text = alert.textFields?.first?.text, let value = Double(text.replacingOccurrences(of: ",", with: ".")), value.isFinite, range.contains(value) else { self.message(label: self.label(id), body: "Invalid value"); return }
            self.storage.update { apply(&$0, value) }; try? self.storage.save(); self.tableView.reloadData(); self.applyGallerySettings()
        }); present(alert, animated: true)
    }
    private func configureBiometric193() {
        guard storage.envelope.privateMode else { return }
        let enabled = storage.envelope.biometric193 == true
        let alert = UIAlertController(title: enabled ? "关闭生物识别解锁？" : "启用生物识别解锁？", message: "由系统Face ID或Touch ID验证；密码入口保留。新增生物特征或关闭系统密码后可能需要重新启用。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: enabled ? "关闭" : "启用", style: .default) { [weak self] _ in
            guard let self = self else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                do { if enabled { try self.storage.disableBiometric193() } else { try self.storage.enableBiometric193() }
                    DispatchQueue.main.async { self.tableView.reloadData() }
                } catch { DispatchQueue.main.async { self.message("生物识别", "未完成设置；资料库密码和原有资料保持不变。") } }
            }
        }); present(alert, animated: true)
    }
    private func changeMode() {
        let change = modeChanged
        navigationItem.searchController?.isActive = false
        dismiss(animated: true) { change?() }
    }

    private func showPrivacyChoices() {
        let picker = UIAlertController(title: label("privacy"), message: nil, preferredStyle: .alert)
        picker.addAction(UIAlertAction(title: "简明版", style: .default) { [weak self] _ in
            self?.message("隐私政策 · 简明版", "照片、视频和文件夹访问用于浏览、导入和刷新本机图库。Android 可请求通知、安装更新和系统生物识别权限；Windows Private 使用指定且已解锁的 BitLocker 文件夹。应用不采集指纹或面部模板。\n\n联网用于浏览器、云更新、已配对设备同步和设备统计。照片、文件路径、Private 内容和密钥不会发送给更新或统计服务。\n\n设备统计默认开启，收集随机安装 ID、版本、已知安装时间、设备型号与系统版本；Windows 还收集 CPU、GPU 和内存配置。")
        })
        picker.addAction(UIAlertAction(title: "完整版", style: .default) { [weak self] _ in
            self?.message("隐私政策 · 完整版", "Nocturne 隐私政策\n生效日期：2026年11月2日 · 版本227\n\n一、照片与 Private\n普通图库在本机读取所选照片/视频。Private 文件、缩略图和索引保存在应用加密空间；Windows Private 仅使用你指定且已解锁的 BitLocker 存储位置。照片、文件路径、Private 内容、密码、解密密钥、配对凭据、浏览记录和本地缓存不会上传至设备统计或软件更新服务器。图库不会自动上传云相册。\n\n二、设备与版本统计\n新版默认开启设备统计，不额外弹出首次统计告知。本版不提供应用内统计开关或自行删除云端记录的按钮；既有撤回选择升级后保留。统计与图库、Private、更新及设备同步完全分离。\n发送随机安装ID、当前版本和Build、可取得的首次安装/当前版本安装时间、已记录版本履历及前后关系、最后上报时间。Android还发送品牌、型号及系统版本；Windows还发送设备品牌型号、系统版本、CPU/GPU型号和物理内存容量。不读取IMEI、MAC、硬件序列号、TPM或系统设备唯一ID。缺失的旧版安装时间保持未知。随机ID仍可关联同一安装实例，设备参数也可能具有识别性，统计并非完全匿名。\n首次启用、版本或设备参数变化时发送；无变化时正常最多每七天一次，失败退避。统计由独立HTTPS服务传送至Cloudflare Workers/D1，可能存储在境外，由受身份验证的管理后台访问；不是端到端加密。Cloudflare作为网络服务商会接触来源IP等网络元数据，应用统计数据库不记录IP，不启用请求正文日志。统计记录在服务运行期间保留；服务端清理或终止服务时删除对应记录。此前已撤回的安装实例仍停止上报，未完成的删除请求联网后继续执行。为防止旧请求复活，删除后保留随机凭据的不可逆摘要约30天，随后自动清理。平台备份的物理清理时间不由本应用保证。\n\n三、权限用途\n照片/视频读取和用户所选媒体权限：展示、导入及刷新本机内容；文件夹授权仅访问用户选择的来源。照片位置权限用于读取原始拍摄位置，不申请GPS实时定位。旧版Android存储写入权限用于用户确认的保存。通知、前台媒体处理/数据同步及唤醒权限用于后台处理任务和必要进度，不用于统计保活。网络/网络状态权限用于浏览器、云更新、已配对的局域网同步和设备统计；多播权限用于局域网设备发现。安装未知应用权限仅用于用户确认的软件更新，系统负责安装确认。生物识别权限调用系统认证，不读取或保存指纹/面部模板；Private密码与本地加密密钥不进入统计。拒绝可选权限不影响无关功能，可能使对应功能不可用。没有申请通讯录、麦克风或实时位置。\n\n四、浏览器、更新与同步\n浏览器网站和搜索引擎按正常网络请求获取网址、IP及用户主动提交内容；浏览器历史依用户选择在本机保存，网站Cookie用于对应网站。HTTPS保护传输；用户选择HTTP时，中间网络可能读取或修改内容。云更新从用户选择的Cloudflare、Gitee 或 GitHub获取公开版本和签名安装包，服务方可接触请求IP，不上传图库。设备相册同步须独立配对、验证目标及用户授权，通过加密链路传输；普通内容可按同步规则保存至系统相册，Private内容加密保存，不自动转发给非目标设备。\n\n五、删除与管理\n可在系统设置撤回媒体/通知等系统权限。本页仅提供政策说明，不提供统计配置或删除按钮。移入/移出Private、媒体删除仍遵循身份验证、原件完整性和系统授权规则；不能清除第三方既有副本、系统回收站或云备份。卸载可能删除本地密钥与应用私有内容，请先安全移出或备份。政策变更通过版本日志及本页说明，新增数据用途需重新告知。问题可通过应用诊断导出后由用户自行审核提交，不会自动上传照片或原始日志。")
        })
        picker.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        present(picker, animated: true)
    }
    private func showPasswordChange() {
        guard !changingPassword, storage.envelope.privateMode else { return }
        let form = UIAlertController(title: label("password"), message: "新密码至少 10 位。", preferredStyle: .alert)
        for prompt in ["当前密码", "新密码", "确认新密码"] {
            form.addTextField { field in
                field.placeholder = prompt
                field.isSecureTextEntry = true
                if #available(iOS 12, *) { field.textContentType = prompt == "当前密码" ? .password : .newPassword }
            }
        }
        form.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        form.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak form] _ in
            guard let self = self, let fields = form?.textFields, fields.count == 3 else { return }
            let current = fields[0].text ?? "", replacement = fields[1].text ?? ""
            guard !current.isEmpty, replacement.count >= 10, replacement == fields[2].text else {
                self.message(self.label("password"), "请填写当前密码，并确认两次输入的新密码一致。")
                return
            }
            self.changingPassword = true
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try self.storage.changePrivatePassword(current: current, replacement: replacement) }
                DispatchQueue.main.async {
                    self.changingPassword = false
                    guard self.viewIfLoaded?.window != nil else { return }
                    switch result {
                    case .success:
                        self.tableView.reloadData()
                        self.message(self.label("password"), "密码已更新。如需使用 Face ID 或 Touch ID，请重新启用生物识别解锁。")
                    case .failure(StorageError.invalidCredentials): self.message(self.label("password"), "当前密码不正确。")
                    case .failure: self.message(self.label("password"), "未能保存新密码。请检查存储空间后重试。")
                    }
                }
            }
        })
        present(form, animated: true)
    }
    private func message(_ label: String, _ body: String) { let alert = UIAlertController(title: label, message: body, preferredStyle: .alert); alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true) }
    private func message(label: String, body: String) { message(label, body) }
    private func applyGallerySettings() {
        pendingGalleryRefresh = false
        changed?()
    }
    private func chooseAccent() {
        if #available(iOS 14, *) {
            let previous = storage.state.settings
            let palette = AccentPaletteController(title: label("accent"),
                                                  color: Theme.accent(previous.accentHex),
                                                  customColors: previous.customAccentColors ?? [])
            palette.applyColor = { [weak self] hex, colors in
                guard let self else { return false }
                guard previous.accentHex != hex || (previous.customAccentColors ?? []) != colors else { return true }
                self.storage.update { state in
                    state.settings.accentHex = hex
                    state.settings.customAccentColors = colors
                }
                do {
                    try self.storage.save()
                } catch {
                    self.storage.update { state in
                        state.settings.accentHex = previous.accentHex
                        state.settings.customAccentColors = previous.customAccentColors
                    }
                    return false
                }
                self.applyAppearance()
                self.tableView.reloadData()
                self.applyGallerySettings()
                return true
            }
            navigationController?.pushViewController(palette, animated: true)
        } else {
            choices("accent", names: ["Blue", "Teal", "Purple", "Red", "Orange"],
                    values: ["#2969DB", "#356F67", "#7454AA", "#BD3650", "#B85D24"]) { $0.settings.accentHex = $1 }
        }
    }

    private func applyAppearance() {
        let accent = Theme.accent(storage.state.settings.accentHex)
        view.tintColor = accent
        navigationController?.view.tintColor = accent
        if #available(iOS 13, *) {
            let appearance = storage.state.settings.appearance
            let style: UIUserInterfaceStyle = appearance == .system ? .unspecified : appearance == .dark ? .dark : .light
            navigationController?.overrideUserInterfaceStyle = style
            overrideUserInterfaceStyle = style
        }
    }
    private func scheduleSwitchSave() {
        switchSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.flushSwitchSave() }
        switchSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: save)
    }
    private func flushSwitchSave() {
        guard let save = switchSave else { return }
        switchSave = nil
        save.cancel()
        if storage.isUnlocked193 { try? storage.save() }
    }
    private func refreshGalleryIfNeeded() {
        flushSwitchSave()
        if pendingGalleryRefresh { applyGallerySettings() }
    }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        refreshGalleryIfNeeded()
    }
    @objc private func done() {
        dismiss(animated: true) { self.refreshGalleryIfNeeded() }
    }
}




private enum AppleUpdateSource: String, CaseIterable, Sendable {
    case cloudflare, gitee, github
    var label: String {
        switch self { case .cloudflare: return "Cloudflare"; case .gitee: return "Gitee"; case .github: return "GitHub" }
    }
    var icon: String {
        switch self { case .cloudflare: return "cloud.fill"; case .gitee: return "chevron.left.forwardslash.chevron.right"; case .github: return "point.3.connected.trianglepath.dotted" }
    }
    private static let giteeAPI = "https://gitee.com/api/v5/repos/altalatic/nocturne-releases/releases"
    func permits(_ url: URL, redirect: Bool) -> Bool {
        guard url.scheme == "https", let host = url.host, url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        switch self {
        case .cloudflare:
            return host == "nocturne-updates.pages.dev" && url.query == nil
                && (url.path == "/releases/apple.json" || url.path.range(of: #"^/packages/apple/[1-9][0-9]*-[0-9a-f]{64}\.ipa$"#, options: .regularExpression) != nil)
        case .github:
            if redirect && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host) { return true }
            return host == "github.com" && url.query == nil
                && url.path.hasPrefix("/altale0218/nocturne-releases/releases/download/")
        case .gitee:
            if redirect && host == "foruda.gitee.com" { return true }
            return host == "gitee.com" && url.query == nil
                && url.path.hasPrefix("/api/v5/repos/altalatic/nocturne-releases/releases/")
        }
    }

    func catalogURL() async throws -> URL {
        switch self {
        case .cloudflare:
            return URL(string: "https://nocturne-updates.pages.dev/releases/apple.json")!
        case .github:
            return URL(string: "https://github.com/altale0218/nocturne-releases/releases/download/ota-catalog/apple.json")!
        case .gitee:
            let tag = URL(string: Self.giteeAPI + "/tags/apple-ota-catalog")!
            let body = try await AppleUpdateNetwork.read(tag, source: self)
            let release = try JSONDecoder().decode(GiteeRelease.self, from: body)
            guard release.id > 0 else { throw AppleUpdateNetwork.Invalid.catalog }
            let list = URL(string: Self.giteeAPI + "/\(release.id)/attach_files")!
            let result = try await AppleUpdateNetwork.read(list, source: self)
            let assets = try JSONDecoder().decode([GiteeAsset].self, from: result).filter { $0.name == "apple.json" }
            guard assets.count == 1, let asset = assets.first, asset.id > 0 else { throw AppleUpdateNetwork.Invalid.catalog }
            return URL(string: Self.giteeAPI + "/\(release.id)/attach_files/\(asset.id)/download")!
        }
    }
    private struct GiteeRelease: Decodable { let id: Int64 }
    private struct GiteeAsset: Decodable { let id: Int64; let name: String }
}

private enum AppleUpdateNetwork {
    enum Invalid: Error { case catalog, endpoint, package }
    private static let publisher = "ae3b0557e3f11a0927212bb49c2d2e7a70db33e842dfce04dec616f2276a57e2"
    private static let catalogLimit = 128 * 1024
    private static let packageLimit: Int64 = 512 * 1024 * 1024
    private struct Catalog: Decodable { let schema: Int; let ready: Bool; let releases: [Proof] }
    private struct Proof: Decodable { let payload: String; let signature: String; let certificate: String }

    struct Offer: Decodable, Sendable {
        let schema: Int, kind: String, bundle: String, version: String, channel: String
        let build: Int, size: Int64, sha256: String, notes: String
        let downloads: [String: URL]
        var fileName: String { "Nocturne-iOS-\(version)-\(build)\(channel == "beta" ? "-beta" : "").ipa" }
    }

    private final class Redirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let source: AppleUpdateSource
        init(_ source: AppleUpdateSource) { self.source = source }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { source.permits($0, redirect: true) } == true ? request : nil)
        }
    }

    private static func connection(_ source: AppleUpdateSource) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 14
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: Redirect(source), delegateQueue: nil)
    }

    static func read(_ url: URL, source: AppleUpdateSource) async throws -> Data {
        guard source.permits(url, redirect: false) else { throw Invalid.endpoint }
        let session = connection(source)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json, application/octet-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = http.url, source.permits(final, redirect: true),
              http.expectedContentLength <= Int64(catalogLimit) else { throw Invalid.endpoint }
        var content = Data()
        for try await byte in bytes {
            guard content.count < catalogLimit else { throw Invalid.catalog }
            content.append(byte)
        }
        return content
    }

    static func check(_ source: AppleUpdateSource, installed: Int, beta: Bool) async throws -> Offer? {
        let url = try await source.catalogURL()
        let data = try await read(url, source: source)
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard catalog.schema == 1, catalog.ready, catalog.releases.count <= 8, !catalog.releases.isEmpty else { throw Invalid.catalog }
        let offers = catalog.releases.compactMap { try? validate($0) }
        guard !offers.isEmpty else { throw Invalid.catalog }
        return offers.filter { $0.build > installed && ($0.channel == "stable" || beta) && $0.downloads[source.rawValue] != nil }
            .max { $0.build < $1.build }
    }

    private static func validate(_ proof: Proof) throws -> Offer {
        guard let cert = Data(base64Encoded: proof.certificate),
              AppleSyncTransport.hex(Data(SHA256.hash(data: cert))) == publisher,
              let certificate = SecCertificateCreateWithData(nil, cert as CFData),
              let key = SecCertificateCopyKey(certificate),
              let payload = Data(base64Encoded: proof.payload), payload.count <= 18_000,
              let signature = Data(base64Encoded: proof.signature),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, payload as CFData, signature as CFData, nil)
              else { throw Invalid.catalog }
        let offer = try JSONDecoder().decode(Offer.self, from: payload)
        guard offer.schema == 1, offer.kind == "apple", offer.bundle == "com.nocturne.gallery",
              [ "stable", "beta" ].contains(offer.channel), (1...1_000_000).contains(offer.build),
              offer.version.range(of: #"^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$"#, options: .regularExpression) != nil,
              offer.sha256.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              (1...packageLimit).contains(offer.size), offer.notes.utf8.count <= 8_000, !offer.downloads.isEmpty
              else { throw Invalid.catalog }
        for (name, url) in offer.downloads {
            guard let source = AppleUpdateSource(rawValue: name), source.permits(url, redirect: false) else { throw Invalid.endpoint }
            if source == .cloudflare, url.path != "/packages/apple/\(offer.build)-\(offer.sha256).ipa" { throw Invalid.endpoint }
        }
        return offer
    }

    static func save(_ offer: Offer, source: AppleUpdateSource) async throws -> URL {
        guard let url = offer.downloads[source.rawValue], source.permits(url, redirect: false) else { throw Invalid.endpoint }
        let session = connection(source)
        defer { session.finishTasksAndInvalidate() }
        let (temp, response) = try await session.download(from: url)
        let files = FileManager.default
        defer { try? files.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = http.url, source.permits(final, redirect: true),
              let size = try files.attributesOfItem(atPath: temp.path)[.size] as? NSNumber,
              size.int64Value == offer.size else { throw Invalid.package }
        let handle = try FileHandle(forReadingFrom: temp)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard AppleSyncTransport.hex(Data(hash.finalize())) == offer.sha256 else { throw Invalid.package }
        try Task.checkCancellation()
        let folder = try files.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("VerifiedUpdates/\(offer.sha256)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let local = folder.appendingPathComponent(offer.fileName)
        if files.fileExists(atPath: local.path) { try files.replaceItem(at: local, withItemAt: temp, backupItemName: nil, options: [], resultingItemURL: nil) }
        else { try files.moveItem(at: temp, to: local) }
        return local
    }
}

@MainActor final class AppleUpdateController: UITableViewController {
    private var channel = UserDefaults.standard.bool(forKey: "update.beta")
    private var source = UserDefaults.standard.string(forKey: "update.source") ?? "auto"
    private var active: Task<Void, Never>?
    private var generation = 0
    private var offer: (AppleUpdateNetwork.Offer, AppleUpdateSource)?
    private var local: URL?
    private var status = Strings.text("检查云端软件更新", "Check for software updates", "アップデートを確認", "檢查雲端軟體更新")
    private var spinning = false
    private var downloading = false

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = Strings.text("软件更新", "Software Update", "ソフトウェアアップデート", "軟體更新")
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(closeUpdatePage))
        navigationItem.leftBarButtonItem?.tintColor = navigationController?.view.tintColor ?? view.tintColor
        check()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { active?.cancel(); generation += 1 }
    }
    @objc private func closeUpdatePage() { dismiss(animated: true) }
    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { [3, 3, 2][section] }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { [Strings.text("当前版本", "Current Version", "現在のバージョン", "目前版本"),Strings.text("云端更新", "Online Update", "オンライン更新", "雲端更新"),Strings.text("更新日志", "Release Notes", "リリースノート", "更新日誌")][section] }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var title = "", symbol = "", subtitle: String?
        var interactive = true
        switch (indexPath.section, indexPath.row) {
        case (0,0): title = "Nocturne · \(Release.version)"; subtitle = "Build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")"; symbol = "app.badge.checkmark"; interactive = false
        case (0,1):
            title = Strings.text("接收测试版更新", "Receive beta updates", "ベータ版を受け取る", "接收測試版更新"); symbol = "testtube.2"; interactive = false
            let control = UISwitch.settingsToggle(isOn: channel); control.isEnabled = !downloading
            cell.clipsToBounds = false
            control.addTarget(self, action: #selector(changeChannel(_:)), for: .valueChanged); cell.accessoryView = control
        case (0,2):
            let selected = AppleUpdateSource(rawValue: source)
            title = Strings.text("更新源", "Update source", "更新元", "更新來源"); subtitle = selected?.label ?? Strings.text("自动选择 · Cloudflare / Gitee / GitHub", "Automatic · Cloudflare / Gitee / GitHub", "自動選択 · Cloudflare / Gitee / GitHub", "自動選擇 · Cloudflare / Gitee / GitHub"); symbol = selected?.icon ?? "arrow.triangle.branch"; interactive = !downloading
        case (1,0):
            title = status; symbol = "icloud"; interactive = false
            if spinning { let spinner = UIActivityIndicatorView(style: .medium); spinner.startAnimating(); cell.accessoryView = spinner }
        case (1,1): title = Strings.text("检查更新", "Check for Updates", "アップデートを確認", "檢查更新"); symbol = "arrow.clockwise"; interactive = !downloading
        case (1,2):
            title = local == nil ? Strings.text("下载更新", "Download Update", "アップデートをダウンロード", "下載更新") : Strings.text("另存到文件", "Save to Files", "ファイルに保存", "另存到檔案")
            subtitle = offer.map { ($0.0.channel == "beta" ? Strings.text("测试版", "Beta", "ベータ版", "測試版") : Strings.text("正式版", "Stable", "正式版", "正式版")) + " · " + $0.0.version + " · " + $0.1.label }
            symbol = local == nil ? "arrow.down.circle" : "folder"; interactive = offer != nil && !downloading
        case (2,0): title = Strings.text("当前版本日志", "Current Release Notes", "現在のリリースノート", "目前版本記錄"); symbol = "doc.text"
        default: title = Strings.text("历史版本日志", "Release History", "リリース履歴", "歷史版本記錄"); symbol = "clock.arrow.circlepath"
        }
        let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium))
            ?? UIImage(systemName: "circle")
        let icon = UIImageView(image: image?.withRenderingMode(.alwaysTemplate))
        icon.tintColor = view.tintColor
        icon.contentMode = .center
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        let labels = UIStackView()
        labels.axis = .vertical
        labels.spacing = 2
        for (value, style) in [(title as String?, UIFont.TextStyle.body), (subtitle, .footnote)] {
            guard let value else { continue }
            let label = UILabel()
            label.text = value
            label.font = .preferredFont(forTextStyle: style)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = style == .body ? .label : .secondaryLabel
            label.numberOfLines = 0
            labels.addArrangedSubview(label)
        }
        let row = UIStackView(arrangedSubviews: [icon, labels])
        row.alignment = .center
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(row)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            row.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -10)
        ])
        if interactive { cell.accessoryType = .disclosureIndicator } else { cell.selectionStyle = .none }
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        switch (path.section, path.row) {
        case (0,2): if !downloading { selectSource() }
        case (1,1): if !downloading { check() }
        case (1,2): if !downloading { confirmDownload() }
        case (2,0): message(Strings.text("当前版本", "Current Version", "現在のバージョン", "目前版本"), Release.notes)
        case (2,1): message(Strings.text("历史版本", "Release History", "リリース履歴", "歷史版本"), Release.history)
        default: break
        }
    }
    @objc private func changeChannel(_ control: UISwitch) {
        channel = control.isOn; UserDefaults.standard.set(channel, forKey: "update.beta"); check()
    }
    private func selectSource() {
        let dialog = UIAlertController(title: Strings.text("更新源", "Update source", "更新元", "更新來源"), message: nil, preferredStyle: .alert)
        for (key, label) in [("auto", "自动选择")] + AppleUpdateSource.allCases.map({ ($0.rawValue, $0.label) }) {
            dialog.addAction(UIAlertAction(title: (source == key ? "✓  " : "") + label, style: .default) { [weak self] _ in
                guard let self else { return }
                self.source = key; UserDefaults.standard.set(key, forKey: "update.source"); self.check()
            })
        }
        dialog.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(dialog, animated: true)
    }
    private struct Result: Sendable {
        let source: AppleUpdateSource, offer: AppleUpdateNetwork.Offer?, failure: String?
    }
    private func check() {
        active?.cancel(); generation += 1
        let attempt = generation, beta = channel
        let installed = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        let targets = AppleUpdateSource(rawValue: source).map { [$0] } ?? AppleUpdateSource.allCases
        local = nil; offer = nil; spinning = true
        status = targets.count > 1 ? Strings.text("正在检查 Cloudflare、Gitee 和 GitHub…", "Checking Cloudflare, Gitee, and GitHub…", "Cloudflare、Gitee、GitHub を確認中…", "正在檢查 Cloudflare、Gitee 和 GitHub…") : "正在通过 \(targets[0].label) 检查更新…"
        tableView.reloadData()
        active = Task { [weak self] in
            await withTaskGroup(of: Result.self) { group in
                for target in targets {
                    group.addTask {
                        do { return Result(source: target, offer: try await AppleUpdateNetwork.check(target, installed: installed, beta: beta), failure: nil) }
                        catch {
                            let reason: String
                            switch error {
                            case AppleUpdateNetwork.Invalid.catalog, is DecodingError: reason = "目录格式或签名校验失败"
                            case AppleUpdateNetwork.Invalid.endpoint: reason = "服务器响应或重定向无效"
                            case let network as URLError: reason = "网络连接失败（\(network.errorCode)）"
                            default: reason = "无法读取更新目录"
                            }
                            return Result(source: target, offer: nil, failure: reason)
                        }
                    }
                }
                var tested = 0, succeeded = 0
                var failures: [String] = []
                for await result in group {
                    guard let self, !Task.isCancelled, self.generation == attempt else { group.cancelAll(); return }
                    tested += 1
                    if let failure = result.failure { failures.append("\(result.source.label) · \(failure)") }
                    else { succeeded += 1 }
                    if let candidate = result.offer, candidate.build > (self.offer?.0.build ?? installed) { self.offer = (candidate, result.source) }
                    self.spinning = tested < targets.count
                    if let current = self.offer { self.status = "发现\(current.0.channel == "beta" ? Strings.text("测试版", "Beta", "ベータ版", "測試版") : Strings.text("正式版", "Stable", "正式版", "正式版")) · \(current.0.version)" }
                    else if succeeded > 0 { self.status = Strings.text("已是最新版本", "You're up to date", "最新版です", "已是最新版本") }
                    else if !self.spinning { self.status = failures.joined(separator: "\n") }
                    self.tableView.reloadData()
                }
            }
        }
    }
    private func confirmDownload() {
        if let local { export(local); return }
        guard let offer else { return }
        let kind = offer.0.channel == "beta" ? Strings.text("测试版", "Beta", "ベータ版", "測試版") : Strings.text("正式版", "Stable", "正式版", "正式版")
        let size = ByteCountFormatter.string(fromByteCount: offer.0.size, countStyle: .file)
        let dialog = UIAlertController(title: "下载 \(kind) \(offer.0.version)",
            message: "\(offer.1.label) · \(size)\n\n\(offer.0.notes)\n\n下载后可存入「文件」，再用 AltStore 等已配置的工具签名安装。", preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "取消", style: .cancel))
        dialog.addAction(UIAlertAction(title: Strings.text("下载更新", "Download Update", "アップデートをダウンロード", "下載更新"), style: .default) { [weak self] _ in self?.download(offer) })
        present(dialog, animated: true)
    }
    private func download(_ chosen: (AppleUpdateNetwork.Offer, AppleUpdateSource)) {
        active?.cancel(); generation += 1
        let attempt = generation
        downloading = true; spinning = true; status = Strings.text("正在下载并校验安装包…", "Downloading and verifying the installation package…", "インストールパッケージをダウンロードして検証中…", "正在下載並驗證安裝套件…"); tableView.reloadData()
        active = Task { [weak self] in
            do {
                let url = try await AppleUpdateNetwork.save(chosen.0, source: chosen.1)
                guard let self, self.generation == attempt, !Task.isCancelled else { return }
                self.local = url
                self.status = Strings.text("安装包已校验，可存入「文件」", "Package verified. You can save it to Files.", "検証が完了しました。「ファイル」に保存できます。", "安裝套件已驗證，可存入「檔案」")
            } catch {
                guard let self, self.generation == attempt, !Task.isCancelled else { return }
                self.status = Strings.text("下载或校验失败，请重新检查更新", "Download or verification failed. Check for updates again.", "ダウンロードまたは検証に失敗しました。アップデートを再確認してください。", "下載或驗證失敗，請重新檢查更新")
            }
            guard let self, self.generation == attempt, !Task.isCancelled else { return }
            self.downloading = false; self.spinning = false; self.tableView.reloadData()
            if let local = self.local, self.viewIfLoaded?.window != nil { self.export(local) }
        }
    }
    private func export(_ url: URL) {
        present(UIDocumentPickerViewController(forExporting: [url], asCopy: true), animated: true)
    }
    private func message(_ title: String, _ text: String) {
        let dialog = UIAlertController(title: title, message: text, preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "好", style: .cancel)); present(dialog, animated: true)
    }
}

@available(iOS 14.0, *)
private final class AccentPaletteController: UIViewController, UIColorPickerViewControllerDelegate {
    var applyColor: ((String, [String]) -> Bool)?
    private let colorWell = UIColorWell()
    private let custom = UIButton(type: .system)
    private var swatches: [(hex: String, button: UIButton)] = []
    private let customSwatches = UIStackView()
    private let customScroll = UIScrollView()
    private var customColors: [String]
    private let colors: [(label: String, hex: String)] = [
        (Strings.text("蓝色", "Blue", "ブルー", "藍色"), "#2969DB"),
        (Strings.text("青色", "Teal", "ティール", "青色"), "#356F67"),
        (Strings.text("绿色", "Green", "グリーン", "綠色"), "#268044"),
        (Strings.text("紫色", "Purple", "パープル", "紫色"), "#7454AA"),
        (Strings.text("红色", "Red", "レッド", "紅色"), "#BD3650"),
        (Strings.text("橙色", "Orange", "オレンジ", "橙色"), "#B85D24")
    ]

    init(title: String, color: UIColor, customColors: [String]) {
        self.customColors = Array(customColors.prefix(12))
        super.init(nibName: nil, bundle: nil)
        self.title = title
        colorWell.selectedColor = color
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: Strings.cancel, style: .plain,
                                                            target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: Strings.text("应用", "Apply", "適用", "套用"), style: .done,
            target: self, action: #selector(apply))

        custom.setImage(UIImage(systemName: "plus"), for: .normal)
        custom.accessibilityLabel = Strings.text("添加自选颜色", "Add custom color", "カスタムカラーを追加", "加入自選顏色")
        custom.layer.cornerRadius = 12
        custom.heightAnchor.constraint(equalToConstant: 50).isActive = true
        custom.widthAnchor.constraint(equalToConstant: 68).isActive = true
        custom.addTarget(self, action: #selector(chooseCustom), for: .touchUpInside)
        let presets = UIStackView()
        presets.axis = .vertical
        presets.spacing = 12
        for start in stride(from: 0, to: colors.count, by: 3) {
            let row = UIStackView()
            row.distribution = .fillEqually
            row.spacing = 12
            for index in start..<min(start + 3, colors.count) {
                let entry = colors[index]
                row.addArrangedSubview(swatch(for: entry.hex, label: entry.label))
            }
            presets.addArrangedSubview(row)
        }

        let footer = UIStackView(arrangedSubviews: [custom, UIView()])
        customSwatches.spacing = 12
        customSwatches.translatesAutoresizingMaskIntoConstraints = false
        customScroll.addSubview(customSwatches)
        customScroll.showsHorizontalScrollIndicator = false
        let stack = UIStackView(arrangedSubviews: [presets, customScroll, footer])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let safe = view.safeAreaLayoutGuide
        let width = stack.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -40)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width, stack.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            stack.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            stack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 20),
            customScroll.heightAnchor.constraint(equalToConstant: 50),
            customSwatches.leadingAnchor.constraint(equalTo: customScroll.contentLayoutGuide.leadingAnchor),
            customSwatches.trailingAnchor.constraint(equalTo: customScroll.contentLayoutGuide.trailingAnchor),
            customSwatches.topAnchor.constraint(equalTo: customScroll.frameLayoutGuide.topAnchor),
            customSwatches.bottomAnchor.constraint(equalTo: customScroll.frameLayoutGuide.bottomAnchor)
        ])
        if let active = selectedHex, !colors.contains(where: { $0.hex == active }), !customColors.contains(active) {
            customColors.insert(active, at: 0)
            if customColors.count > 12 { customColors.removeLast() }
        }
        rebuildCustomSwatches()
        refreshSelection()
    }

    private var selectedHex: String? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard colorWell.selectedColor?.getRed(&red, green: &green, blue: &blue, alpha: &alpha) == true else { return nil }
        let rgb = [red, green, blue].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", rgb[0], rgb[1], rgb[2])
    }

    private func swatch(for hex: String, label: String) -> UIButton {
        let button = UIButton(type: .system)
        button.backgroundColor = Theme.accent(hex)
        button.tintColor = .white
        button.layer.cornerRadius = 12
        button.heightAnchor.constraint(equalToConstant: 50).isActive = true
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak self] _ in
            self?.colorWell.selectedColor = Theme.accent(hex)
            self?.refreshSelection()
        }, for: .touchUpInside)
        swatches.append((hex, button))
        return button
    }

    private func rebuildCustomSwatches() {
        let old = customSwatches.arrangedSubviews
        swatches.removeAll { entry in old.contains { $0 === entry.button } }
        for button in old { customSwatches.removeArrangedSubview(button); button.removeFromSuperview() }
        for hex in customColors {
            let button = swatch(for: hex, label: hex)
            button.widthAnchor.constraint(equalToConstant: 60).isActive = true
            customSwatches.addArrangedSubview(button)
        }
        customScroll.isHidden = customColors.isEmpty
        for constraint in customScroll.constraints where constraint.firstAttribute == .height {
            constraint.constant = customColors.isEmpty ? 0 : 50
        }
    }

    @objc private func refreshSelection() {
        let hex = selectedHex
        navigationItem.rightBarButtonItem?.isEnabled = hex != nil
        for (value, button) in swatches {
            let selected = value == hex
            button.setImage(selected ? UIImage(systemName: "checkmark") : nil, for: .normal)
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }

    @objc private func chooseCustom() {
        let picker = UIColorPickerViewController()
        picker.supportsAlpha = false
        picker.selectedColor = colorWell.selectedColor ?? .systemBlue
        picker.delegate = self
        present(picker, animated: true)
    }

    func colorPickerViewControllerDidFinish(_ viewController: UIColorPickerViewController) {
        colorWell.selectedColor = viewController.selectedColor
        if let hex = selectedHex, !colors.contains(where: { $0.hex == hex }), !customColors.contains(hex) {
            customColors.insert(hex, at: 0)
            if customColors.count > 12 { customColors.removeLast() }
            rebuildCustomSwatches()
        }
        refreshSelection()
    }

    func colorPickerViewControllerDidSelectColor(_ viewController: UIColorPickerViewController) {
        colorWell.selectedColor = viewController.selectedColor
        refreshSelection()
    }

    @objc private func cancel() {
        navigationController?.popViewController(animated: true)
    }

    @objc private func apply() {
        guard let hex = selectedHex else { return }
        if applyColor?(hex, customColors) == true {
            navigationController?.popViewController(animated: true)
        } else {
            let alert = UIAlertController(
                title: Strings.text("无法保存主题色", "Couldn’t save the accent color", "アクセントカラーを保存できませんでした", "無法儲存主題色"),
                message: Strings.text("请重试。", "Try again.", "もう一度お試しください。", "請再試一次。"),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        }
    }
}
