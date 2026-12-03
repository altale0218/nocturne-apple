import UIKit

enum Theme {
    static let blue = UIColor(red: 0.16, green: 0.41, blue: 0.86, alpha: 1)
    static func accent(_ hex: String?) -> UIColor {
        guard let hex, hex.count == 7, hex.first == "#",
              let value = UInt32(hex.dropFirst(), radix: 16) else { return blue }
        return UIColor(red: CGFloat((value >> 16) & 255) / 255,
                       green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    static func background(_ dark: Bool) -> UIColor { dark ? UIColor(white: 0.065, alpha: 1) : UIColor(white: 0.965, alpha: 1) }
    static func text(_ dark: Bool) -> UIColor { dark ? UIColor(white: 0.94, alpha: 1) : UIColor(red: 0.10, green: 0.15, blue: 0.20, alpha: 1) }
    static func muted(_ dark: Bool) -> UIColor { dark ? UIColor(white: 0.62, alpha: 1) : UIColor(white: 0.42, alpha: 1) }
    static func button(_ symbol: String, target: Any?, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        if #available(iOS 13, *), let icon = UIImage(systemName: symbol) { button.setImage(icon, for: .normal) }
        else { button.setTitle(["chevron.left": "‹", "ellipsis": "•••", "play.fill": "▶", "pause.fill": "Ⅱ", "gearshape": "⚙", "line.3.horizontal": "☰", "arrow.clockwise": "↻"][symbol] ?? "◇", for: .normal) }
        button.tintColor = Theme.blue
        button.addTarget(target, action: action, for: .touchUpInside)
        button.layer.cornerRadius = 14
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            var style = UIButton.Configuration.glass(); style.image = button.image(for: .normal); style.baseForegroundColor = Theme.blue
            button.configuration = style; button.backgroundColor = .clear
        }
        #endif
        button.accessibilityLabel = symbol
        return button
    }
    static func animate(reduced: Bool, _ changes: @escaping () -> Void, completion: ((Bool) -> Void)? = nil) {
        UIView.animate(withDuration: reduced ? 0 : 0.38, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.25, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: completion)
    }
}
final class PreparationPanel: UIView {
    let title = UILabel(), progress = UIProgressView(progressViewStyle: .default)
    private var normalized = CGPoint(x: 1, y: 0.2)
    private var origin = CGPoint.zero
    private var fade: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.98, alpha: 0.92); layer.cornerRadius = 18
        layer.shadowColor = UIColor.black.cgColor; layer.shadowOpacity = 0.10; layer.shadowRadius = 12
        title.font = .systemFont(ofSize: 12, weight: .medium); title.textColor = UIColor(white: 0.2, alpha: 1)
        addSubview(title); addSubview(progress)
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        let tap = UITapGestureRecognizer(target: self, action: #selector(activate)); addGestureRecognizer(tap)
        if let point = UserDefaults.standard.array(forKey: "preparationPosition") as? [Double], point.count == 2 { normalized = CGPoint(x: point[0], y: point[1]) }
        accessibilityLabel = Strings.text("缩略图准备进度", "Thumbnail preparation progress", "サムネイル準備の進捗", "縮圖準備進度")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews(); title.frame = CGRect(x: 14, y: 10, width: bounds.width - 28, height: 20); progress.frame = CGRect(x: 14, y: 38, width: bounds.width - 28, height: 4) }
    func restore(in parent: UIView) {
        let area = parent.bounds.inset(by: parent.safeAreaInsets).insetBy(dx: 10, dy: 10)
        let width = max(0, min(260, area.width))
        let x = min(1, max(0, normalized.x)), y = min(1, max(0, normalized.y))
        frame = CGRect(x: area.minX + x * max(0, area.width - width),
                       y: area.minY + y * max(0, area.height - 56), width: width, height: 56)
    }
    @objc private func activate() {
        fade?.cancel(); alpha = 1
        let work = DispatchWorkItem { [weak self] in UIView.animate(withDuration: 0.3) { self?.alpha = 0.35 } }
        fade = work; DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }
    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        if gesture.state == .began { origin = frame.origin; activate() }
        let delta = gesture.translation(in: parent), area = parent.bounds.inset(by: parent.safeAreaInsets).insetBy(dx: 10, dy: 10)
        frame.origin = CGPoint(x: max(area.minX, min(area.maxX - frame.width, origin.x + delta.x)), y: max(area.minY, min(area.maxY - frame.height, origin.y + delta.y)))
        if gesture.state == .ended || gesture.state == .cancelled {
            normalized = CGPoint(x: (frame.minX - area.minX) / max(1, area.width - frame.width), y: (frame.minY - area.minY) / max(1, area.height - frame.height))
            UserDefaults.standard.set([Double(normalized.x), Double(normalized.y)], forKey: "preparationPosition")
            activate()
        }
    }
    func update(_ value: Double, message: String) {
        hideWork?.cancel(); title.text = message; title.adjustsFontSizeToFitWidth = true; title.minimumScaleFactor = 0.75
        progress.setProgress(Float(max(0, min(1, value))), animated: true)
        isHidden = message.isEmpty
        if !isHidden && fade == nil { activate() }
        if value >= 1 && !message.isEmpty {
            activate(); UIAccessibility.post(notification: .announcement, argument: message)
            let work = DispatchWorkItem { [weak self] in self?.isHidden = true }; hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }
    }
    deinit { fade?.cancel(); hideWork?.cancel() }
}

/// System compositor material, never a screenshot/readback blur implementation.
final class NativeGlass193: UIVisualEffectView {
    override init(effect: UIVisualEffect? = nil) {
        super.init(effect: nil); clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh193), name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
        refresh193()
    }
    required init?(coder: NSCoder) { super.init(coder: coder); refresh193() }
    @objc private func refresh193() {
        #if compiler(>=6.2)
        if #available(iOS 26, *) { cornerConfiguration = .capsule() }
        #endif
        if UIAccessibility.isReduceTransparencyEnabled {
            effect = nil
            if #available(iOS 13, *) { backgroundColor = .secondarySystemBackground } else { backgroundColor = .white }
            return
        }
        backgroundColor = .clear
        #if compiler(>=6.2)
        if #available(iOS 26, *) { effect = UIGlassEffect(style: .regular); return }
        #endif
        if #available(iOS 13, *) { effect = UIBlurEffect(style: .systemMaterial) } else { effect = UIBlurEffect(style: .light) }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        #if compiler(>=6.2)
        if #available(iOS 26, *) { return }
        #endif
        layer.cornerRadius = min(26, bounds.height / 2)
        if #available(iOS 13, *) { layer.cornerCurve = .continuous }
    }
    deinit { NotificationCenter.default.removeObserver(self) }
}

/// Give UIKit an alpha image it can copy into its visual-effect backdrop.
private final class BlurFadeMask: UIImageView {
    var hold: CGFloat = 0
}

func applyBlurMask(to effect: UIVisualEffectView, holdUntil: CGFloat) {
    let bounds = effect.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }
    let height = bounds.height
    let hold = min(max(0, holdUntil), max(0, height - 0.5))
    if let mask = effect.mask as? BlurFadeMask, mask.frame.height == height, mask.hold == hold {
        if mask.frame != bounds { mask.frame = bounds }
        return
    }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: height), format: format).image { context in
        let levels: [CGFloat] = [1, 0.95, 0.76, 0.49, 0.22, 0.05, 0]
        let colors = levels.map { UIColor(white: 0, alpha: $0).cgColor } as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: nil) else { return }
        context.cgContext.drawLinearGradient(gradient, start: CGPoint(x: 0, y: hold),
                                             end: CGPoint(x: 0, y: height), options: [.drawsBeforeStartLocation])
    }
    let mask = BlurFadeMask(frame: bounds)
    mask.hold = hold
    mask.image = image
    mask.contentMode = .scaleToFill
    effect.mask = mask
}


final class NativeMoreButton: UIButton {
    var onOpeningChanged: ((Bool) -> Void)?

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        GalleryWorkBudget.prioritizeInteraction()
        return super.beginTracking(touch, with: event)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        GalleryWorkBudget.prioritizeInteraction()
        guard let animator else { return }
        onOpeningChanged?(true)
        animator.addCompletion { [weak self] in self?.onOpeningChanged?(false) }
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willEndFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        onOpeningChanged?(false)
    }
}
