import Foundation
import UIKit
import UniformTypeIdentifiers

// MARK: - Responder Chain URL Opener (App-Extension Safe)

/// Declares the ObjC selectors supported by `UIApplication` without referencing unavailable
/// `UIApplication.shared` APIs under `APPLICATION_EXTENSION_API_ONLY = YES`.
@objc private protocol ShareExtensionURLOpener {
    @objc(openURL:options:completionHandler:)
    optional func ld_open(_ url: URL, options: [String: Any], completionHandler: ((Bool) -> Void)?)

    @objc(openURL:)
    optional func ld_legacyOpenURL(_ url: URL) -> Bool
}

// MARK: - Link Extraction & Deep-Link Builder

enum ShareLinkPayloadBuilder {
    static let urlScheme = "linkdl"
    static let parseHost = "parse"
    static let maxPayloadLength = 2048

    /// Builds `linkdl://parse?url=<encoded>` matching `AppRouter.handleIncomingURL(_:)`.
    static func makeDeepLink(for rawPayload: String) -> URL? {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bounded = trimmed.count > maxPayloadLength
            ? String(trimmed.prefix(maxPayloadLength))
            : trimmed
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = parseHost
        components.queryItems = [URLQueryItem(name: "url", value: bounded)]
        return components.url
    }

    /// Extracts a URL or link-bearing share snippet from arbitrary shared text.
    /// Preserves short pan-share snippets that contain extraction codes (e.g. `提取码`) so the host
    /// app's `HomeViewModel.classifyInput` / `PanEngine.detect` can parse both URL and password.
    static func extractPayload(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Direct magnet or Telegram deep link
        if let direct = firstRegexMatch(in: trimmed, pattern: #"(?:magnet:\?[^\s]+|tg://[^\s]+)"#) {
            return direct
        }

        // Standard web URLs via NSDataDetector
        var detectedURL: String?
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = detector.firstMatch(in: trimmed, options: [], range: range),
               let url = match.url {
                let scheme = url.scheme?.lowercased() ?? ""
                if scheme == "http" || scheme == "https" {
                    detectedURL = url.absoluteString
                }
            }
        }

        guard let detectedURL else { return nil }

        // Keep short share text intact if it carries a cloud-drive extraction code.
        let lower = trimmed.lowercased()
        let carriesExtractionCode = lower.contains("提取码")
            || lower.contains("访问码")
            || lower.contains("密码")
            || lower.contains("pwd")
        if carriesExtractionCode && trimmed.count <= 512 {
            return trimmed
        }
        return detectedURL
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}

// MARK: - ShareViewController

/// Minimal native iOS Share Extension view controller (PLAN.md §7 / M11 optional).
///
/// Extracts a URL or share text from Safari / third-party apps and hands it to the main app
/// via `linkdl://parse?url=...` without requiring an App Group container.
@objc(ShareViewController)
public final class ShareViewController: UIViewController {
    private var hasStartedExtraction = false
    private var extractedPayload: String?
    private var deepLinkURL: URL?

    // Native UI components
    private let backdropView = UIView()
    private let cardEffectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let stackView = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let buttonStack = UIStackView()
    private let openButton = UIButton(type: .system)
    private let copyButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)

    public override func viewDidLoad() {
        super.viewDidLoad()
        configureUI()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStartedExtraction else { return }
        hasStartedExtraction = true
        beginExtraction()
    }

    // MARK: - Native UI Setup

    private func configureUI() {
        view.backgroundColor = .clear

        backdropView.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdropView)

        cardEffectView.layer.cornerRadius = 20
        cardEffectView.layer.cornerCurve = .continuous
        cardEffectView.clipsToBounds = true
        cardEffectView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cardEffectView)

        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 12
        stackView.translatesAutoresizingMaskIntoConstraints = false
        cardEffectView.contentView.addSubview(stackView)

        let headerStack = UIStackView(arrangedSubviews: [spinner, titleLabel])
        headerStack.axis = .horizontal
        headerStack.alignment = .center
        headerStack.spacing = 10

        spinner.hidesWhenStopped = true
        spinner.startAnimating()

        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.text = "正在发送到链接解析下载器…"
        titleLabel.numberOfLines = 2

        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 3
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.isHidden = true

        var openConfig = UIButton.Configuration.filled()
        openConfig.title = "在主应用中打开"
        openConfig.cornerStyle = .medium
        openButton.configuration = openConfig
        openButton.addTarget(self, action: #selector(handleOpenTapped), for: .touchUpInside)
        openButton.isHidden = true

        var copyConfig = UIButton.Configuration.tinted()
        copyConfig.title = "复制链接"
        copyConfig.cornerStyle = .medium
        copyButton.configuration = copyConfig
        copyButton.addTarget(self, action: #selector(handleCopyTapped), for: .touchUpInside)
        copyButton.isHidden = true

        var closeConfig = UIButton.Configuration.plain()
        closeConfig.title = "取消"
        closeButton.configuration = closeConfig
        closeButton.addTarget(self, action: #selector(handleCloseTapped), for: .touchUpInside)

        buttonStack.axis = .vertical
        buttonStack.spacing = 8
        buttonStack.addArrangedSubview(openButton)
        buttonStack.addArrangedSubview(copyButton)
        buttonStack.addArrangedSubview(closeButton)

        stackView.addArrangedSubview(headerStack)
        stackView.addArrangedSubview(detailLabel)
        stackView.addArrangedSubview(buttonStack)

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            cardEffectView.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            cardEffectView.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            cardEffectView.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
            cardEffectView.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            cardEffectView.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),

            stackView.topAnchor.constraint(equalTo: cardEffectView.contentView.topAnchor, constant: 20),
            stackView.bottomAnchor.constraint(equalTo: cardEffectView.contentView.bottomAnchor, constant: -16),
            stackView.leadingAnchor.constraint(equalTo: cardEffectView.contentView.leadingAnchor, constant: 20),
            stackView.trailingAnchor.constraint(equalTo: cardEffectView.contentView.trailingAnchor, constant: -20)
        ])

        if !UIAccessibility.isReduceMotionEnabled {
            cardEffectView.alpha = 0
            cardEffectView.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.2,
                options: [.allowUserInteraction]
            ) {
                self.cardEffectView.alpha = 1
                self.cardEffectView.transform = .identity
            }
        }
    }

    // MARK: - Attachment Extraction

    private func beginExtraction() {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }

        Task { [weak self] in
            let payload = await Self.extractFirstPayload(from: providers)
            await MainActor.run {
                self?.handleExtractedPayload(payload)
            }
        }
    }

    private static func extractFirstPayload(from providers: [NSItemProvider]) async -> String? {
        // 1. Prefer explicit URL attachments (Safari web page / share link)
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let urlString = await loadURLString(from: provider) {
                return urlString
            }
        }

        // 2. Fall back to plain text attachments (Bilibili/Douyin/Pan share snippets)
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = await loadPlainText(from: provider),
               let payload = ShareLinkPayloadBuilder.extractPayload(from: text) {
                return payload
            }
        }

        return nil
    }

    private static func loadURLString(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url.absoluteString)
                } else if let nsURL = item as? NSURL, let absolute = nsURL.absoluteString {
                    continuation.resume(returning: absolute)
                } else if let text = item as? String {
                    continuation.resume(returning: ShareLinkPayloadBuilder.extractPayload(from: text))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadPlainText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let text = item as? String {
                    continuation.resume(returning: text)
                } else if let attributed = item as? NSAttributedString {
                    continuation.resume(returning: attributed.string)
                } else if let data = item as? Data, let text = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @MainActor
    private func handleExtractedPayload(_ payload: String?) {
        spinner.stopAnimating()

        guard let payload, let targetURL = ShareLinkPayloadBuilder.makeDeepLink(for: payload) else {
            titleLabel.text = "未识别到可解析的链接"
            detailLabel.text = "请从 Safari 或应用分享菜单中选择包含网址、磁力或 Telegram 链接的内容。"
            detailLabel.isHidden = false
            closeButton.configuration?.title = "完成"
            return
        }

        extractedPayload = payload
        deepLinkURL = targetURL
        detailLabel.text = payload
        detailLabel.isHidden = false

        openHostApp(with: targetURL) { [weak self] opened in
            guard let self else { return }
            if opened {
                self.completeExtension()
            } else {
                self.titleLabel.text = "无法自动唤起主应用"
                self.openButton.isHidden = false
                self.copyButton.isHidden = false
                self.closeButton.configuration?.title = "完成"
            }
        }
    }

    // MARK: - Host App Launch

    @MainActor
    private func openHostApp(with url: URL, completion: @escaping @MainActor (Bool) -> Void) {
        let modernSelector = NSSelectorFromString("openURL:options:completionHandler:")
        let legacySelector = NSSelectorFromString("openURL:")

        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: modernSelector) {
                let opener = unsafeBitCast(current, to: ShareExtensionURLOpener.self)
                opener.ld_open?(url, options: [:]) { success in
                    Task { @MainActor in
                        completion(success)
                    }
                }
                return
            }
            if current.responds(to: legacySelector) {
                let opener = unsafeBitCast(current, to: ShareExtensionURLOpener.self)
                let opened = opener.ld_legacyOpenURL?(url) ?? false
                completion(opened)
                return
            }
            responder = current.next
        }

        extensionContext?.open(url) { success in
            Task { @MainActor in
                completion(success)
            }
        }
    }

    // MARK: - Actions

    @objc private func handleOpenTapped() {
        guard let deepLinkURL else { return }
        openHostApp(with: deepLinkURL) { [weak self] opened in
            if opened {
                self?.completeExtension()
            } else {
                self?.titleLabel.text = "请复制链接后打开链接解析下载器"
            }
        }
    }

    @objc private func handleCopyTapped() {
        guard let extractedPayload else { return }
        UIPasteboard.general.string = extractedPayload
        titleLabel.text = "链接已复制到剪贴板"
        var config = copyButton.configuration
        config?.title = "已复制"
        copyButton.configuration = config
        copyButton.isEnabled = false
    }

    @objc private func handleCloseTapped() {
        completeExtension()
    }

    private func completeExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
