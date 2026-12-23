import UIKit

// 分享扩展（v1.0.14）：在别的 App 里点分享 → Muse，把文字/链接/图片
// 写进 App Group 共享收件箱，再打开主 App 导入发送到当前话题。
//
// 巨魔未签名安装下 App Group 容器是否可用未经真机验证：
// containerURL 为 nil 时降级——文字/链接经 musebridge://share?text= 传
// （限长），图片提示打开 Muse 在 App 内发送。绝不假装已通。
// 界面简单中文：内容摘要 + 「发送到 Muse」+「取消」。

final class ShareViewController: UIViewController {
    private var sharedText: String?
    private var sharedURL: String?
    private var sharedImageData: Data?
    private var sharedImageFilename: String?
    private var sharedImageMime: String?
    private var pendingLoads = 0
    private var didFinishLoading = false

    private let summaryLabel = UILabel()
    private let warningLabel = UILabel()
    private let sendButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let imageView = UIImageView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.03, green: 0.03, blue: 0.08, alpha: 1)
        buildUI()
        loadSharedContent()
    }

    // MARK: - 界面

    private func buildUI() {
        let titleLabel = UILabel()
        titleLabel.text = "分享到 Muse"
        titleLabel.font = UIFont.systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 14
        imageView.isHidden = true

        summaryLabel.font = UIFont.systemFont(ofSize: 15)
        summaryLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        summaryLabel.numberOfLines = 6
        summaryLabel.text = "正在读取分享内容…"

        warningLabel.font = UIFont.systemFont(ofSize: 13)
        warningLabel.textColor = UIColor.systemOrange
        warningLabel.numberOfLines = 0
        warningLabel.isHidden = true

        sendButton.setTitle("发送到 Muse", for: .normal)
        sendButton.titleLabel?.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        sendButton.setTitleColor(.white, for: .normal)
        sendButton.backgroundColor = UIColor(red: 1.0, green: 0.35, blue: 0.55, alpha: 1)
        sendButton.layer.cornerRadius = 24
        sendButton.isEnabled = false
        sendButton.alpha = 0.45
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)

        cancelButton.setTitle("取消", for: .normal)
        cancelButton.titleLabel?.font = UIFont.systemFont(ofSize: 16)
        cancelButton.setTitleColor(UIColor.white.withAlphaComponent(0.8), for: .normal)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            titleLabel, imageView, summaryLabel, warningLabel,
            sendButton, cancelButton,
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            imageView.heightAnchor.constraint(equalToConstant: 160),
            sendButton.heightAnchor.constraint(equalToConstant: 48),
            cancelButton.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private func refreshSummary() {
        var parts: [String] = []
        if let text = sharedText, !text.isEmpty {
            parts.append(text)
        }
        if let url = sharedURL, !url.isEmpty, url != sharedText {
            parts.append(url)
        }
        if sharedImageData != nil {
            parts.append("［图片］\(sharedImageFilename ?? "图片")")
        }
        if parts.isEmpty {
            summaryLabel.text = didFinishLoading
                ? "没有读到可分享的内容（支持文字、链接、图片）。"
                : "正在读取分享内容…"
        } else {
            summaryLabel.text = parts.joined(separator: "\n")
        }
        if let data = sharedImageData, let image = UIImage(data: data) {
            imageView.image = image
            imageView.isHidden = false
        } else {
            imageView.isHidden = true
        }

        let hasContent = !parts.isEmpty
        sendButton.isEnabled = hasContent && didFinishLoading
        sendButton.alpha = sendButton.isEnabled ? 1 : 0.45

        // 共享容器不可用时提前说明降级行为，不等点发送才发现。
        if didFinishLoading && !ShareInboxStore.isContainerAvailable {
            warningLabel.isHidden = false
            if sharedImageData != nil && sharedText == nil && sharedURL == nil {
                warningLabel.text = "共享容器不可用，图片没法从这里发。请打开 Muse，在 App 内点 ＋ 发送图片。"
                sendButton.setTitle("打开 Muse", for: .normal)
            } else if sharedImageData != nil {
                warningLabel.text = "共享容器不可用：文字/链接可以发，图片发不了（请在 Muse 里点 ＋ 发）。"
                sendButton.setTitle("只发送文字到 Muse", for: .normal)
            } else {
                warningLabel.text = "共享容器不可用，文字将直接传给 Muse（太长会截断）。"
                sendButton.setTitle("发送到 Muse", for: .normal)
            }
        } else {
            warningLabel.isHidden = true
            sendButton.setTitle("发送到 Muse", for: .normal)
        }
    }

    // MARK: - 读取分享内容（NSItemProvider 老 API）

    private func loadSharedContent() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []
        guard !providers.isEmpty else {
            didFinishLoading = true
            refreshSummary()
            return
        }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier("public.url") {
                pendingLoads += 1
                provider.loadItem(forTypeIdentifier: "public.url", options: nil) {
                    [weak self] item, _ in
                    DispatchQueue.main.async {
                        if let url = item as? URL {
                            self?.sharedURL = url.absoluteString
                        } else if let text = item as? String {
                            self?.sharedURL = text
                        }
                        self?.loadFinished()
                    }
                }
            }
            if provider.hasItemConformingToTypeIdentifier("public.plain-text") {
                pendingLoads += 1
                provider.loadItem(forTypeIdentifier: "public.plain-text", options: nil) {
                    [weak self] item, _ in
                    DispatchQueue.main.async {
                        if let text = item as? String {
                            self?.sharedText = text
                        } else if let data = item as? Data {
                            self?.sharedText = String(data: data, encoding: .utf8)
                        }
                        self?.loadFinished()
                    }
                }
            }
            if provider.hasItemConformingToTypeIdentifier("public.image") {
                pendingLoads += 1
                provider.loadItem(forTypeIdentifier: "public.image", options: nil) {
                    [weak self] item, _ in
                    DispatchQueue.main.async {
                        self?.acceptImage(item)
                        self?.loadFinished()
                    }
                }
            }
        }
        if pendingLoads == 0 {
            didFinishLoading = true
            refreshSummary()
        }
    }

    private func acceptImage(_ item: NSSecureCoding?) {
        if let image = item as? UIImage,
           let data = image.jpegData(compressionQuality: 0.9) {
            sharedImageData = data
            sharedImageFilename = "shared.jpg"
            sharedImageMime = "image/jpeg"
        } else if let url = item as? URL,
                  let data = try? Data(contentsOf: url) {
            sharedImageData = data
            sharedImageFilename = url.lastPathComponent
            sharedImageMime = Self.mimeType(forFilename: url.lastPathComponent)
        } else if let data = item as? Data {
            sharedImageData = data
            sharedImageFilename = "shared.jpg"
            sharedImageMime = "image/jpeg"
        }
    }

    private static func mimeType(forFilename filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        default: return "image/jpeg"
        }
    }

    private func loadFinished() {
        pendingLoads -= 1
        if pendingLoads <= 0 {
            didFinishLoading = true
        }
        refreshSummary()
    }

    // MARK: - 发送 / 取消

    @objc private func sendTapped() {
        // 首选：写共享收件箱，主 App 打开后导入发送（图片也能带）。
        if ShareInboxStore.isContainerAvailable {
            let written = ShareInboxStore.append(
                text: sharedText,
                url: sharedURL,
                imageData: sharedImageData,
                imageFilename: sharedImageFilename,
                imageMime: sharedImageMime)
            if written {
                openMainApp(urlString: "\(ShareInboxStore.urlScheme)://share")
                complete()
                return
            }
            // 写失败落到下面的降级，不假装成功。
        }

        // 降级：文字/链接经 URL 参数传（限长 1500 字），图片发不了已在界面说明。
        let combined = [sharedText, sharedURL]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if combined.isEmpty {
            // 只有图片且容器不可用：只打开 Muse，让用户在 App 内发。
            openMainApp(urlString: "\(ShareInboxStore.urlScheme)://share")
            complete()
            return
        }
        let limited = String(combined.prefix(1500))
        var components = URLComponents()
        components.scheme = ShareInboxStore.urlScheme
        components.host = "share"
        components.queryItems = [URLQueryItem(name: "text", value: limited)]
        if let url = components.url {
            openMainApp(url: url)
        }
        complete()
    }

    @objc private func cancelTapped() {
        extensionContext?.cancelRequest(
            withError: NSError(
                domain: "com.dong.musebridge.share", code: 0,
                userInfo: [NSLocalizedDescriptionKey: "用户取消分享"]))
    }

    private func complete() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    /// 分享扩展里 extensionContext.open 打不开主 App（那是今日小组件的），
    /// 沿 responder 链找 UIApplication 用 openURL 打开 musebridge://。
    /// 巨魔自用可接受；打开失败也不崩，内容已在收件箱里，
    /// 用户手动打开 Muse 回前台照样会导入。
    private func openMainApp(urlString: String) {
        guard let url = URL(string: urlString) else { return }
        openMainApp(url: url)
    }

    private func openMainApp(url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                // openURL: 是单参数老接口，perform 传一个参数正好；
                // 新接口 open(_:options:completionHandler:) 三个参数
                // 用 perform 传不全，不能用。
                application.perform(Selector("openURL:"), with: url)
                return
            }
            responder = current.next
        }
    }
}
