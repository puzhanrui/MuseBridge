import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import QuickLook

// 附件相关的 UIKit 封装：照片选择（PHPicker，iOS 14+，不需要相册权限）、
// 文件选择（UIDocumentPicker asCopy，iOS 14+）、图片全屏查看、QuickLook 预览、分享面板。

// MARK: - 照片选择

struct PhotoPickerView: UIViewControllerRepresentable {
    /// 拿到图片字节、文件名、mime 后回调（主线程）。
    var onPick: (Data, String, String) -> Void
    var onError: (String) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: PhotoPickerView

        init(parent: PhotoPickerView) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider else {
                parent.onCancel()
                return
            }

            let onPick = parent.onPick
            let onError = parent.onError

            // 视频：走文件表示（loadDataRepresentation 对视频不可靠），
            // 先看大小，超 20MB 不读进内存。
            if let videoIdentifier = provider.registeredTypeIdentifiers.first(where: {
                UTType($0)?.conforms(to: .movie) == true
            }) {
                let utType = UTType(videoIdentifier)
                let mime = utType?.preferredMIMEType ?? "video/quicktime"
                let ext = utType?.preferredFilenameExtension ?? "mov"
                let filename = PhotoPickerView.filename(
                    suggestedName: provider.suggestedName, extension: ext)
                _ = provider.loadFileRepresentation(
                    forTypeIdentifier: videoIdentifier) { url, _ in
                    // 回调里的临时文件回调结束即失效，必须在这里同步读完。
                    var data: Data?
                    var tooLarge = false
                    if let url = url {
                        if let size = (try? FileManager.default
                            .attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
                           size.intValue > AppState.maxAttachmentBytes {
                            tooLarge = true
                        } else {
                            data = try? Data(contentsOf: url)
                        }
                    }
                    DispatchQueue.main.async {
                        if tooLarge {
                            onError("视频太大了，最大支持 20MB，换个短一点的再发。")
                        } else if let data = data, !data.isEmpty {
                            onPick(data, filename, mime)
                        } else {
                            onError("这个视频读不出来，请换一个再试。")
                        }
                    }
                }
                return
            }

            // 图片：挑一个图片类型标识（jpeg/png/heic 等），mime 与扩展名都从 UTType 推。
            let typeIdentifier = provider.registeredTypeIdentifiers.first { identifier in
                UTType(identifier)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            let utType = UTType(typeIdentifier)
            let mime = utType?.preferredMIMEType ?? "image/jpeg"
            let ext = utType?.preferredFilenameExtension ?? "jpg"
            let filename = PhotoPickerView.filename(
                suggestedName: provider.suggestedName, extension: ext)

            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                DispatchQueue.main.async {
                    if let data = data, !data.isEmpty {
                        onPick(data, filename, mime)
                    } else {
                        onError("这张照片读不出来，请换一张再试。")
                    }
                }
            }
        }
    }

    /// suggestedName 可能带扩展名也可能不带，统一补成「名字.<ext>」；没有名字用「照片.<ext>」。
    static func filename(suggestedName: String?, extension ext: String) -> String {
        let base = (suggestedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return "照片.\(ext)"
        }
        if (base as NSString).pathExtension.isEmpty {
            return "\(base).\(ext)"
        }
        return base
    }
}

// MARK: - 文件选择

struct DocumentPickerView: UIViewControllerRepresentable {
    var onPick: (Data, String, String) -> Void
    var onError: (String) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // asCopy: 系统把文件拷贝到 App 沙盒，不需要安全域书签。
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var parent: DocumentPickerView

        init(parent: DocumentPickerView) {
            self.parent = parent
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            controller.dismiss(animated: true)
            guard let url = urls.first else {
                parent.onCancel()
                return
            }

            // asCopy 本不需要，仍按规范处理 security-scoped 以防万一。
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }

            let filename = url.lastPathComponent
            // 先看大小，超 20MB 不读进内存直接提示（AppState 发送前也会再拦一次）。
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
               size.intValue > AppState.maxAttachmentBytes {
                parent.onError(
                    "文件太大了（\(RelayAttachment.formatBytes(size.intValue))），最大支持 20MB，换个小一点的再发。")
                return
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                parent.onError("这个文件读不出来，请换一个再试。")
                return
            }
            let ext = url.pathExtension
            let mime = UTType(filenameExtension: ext)?.preferredMIMEType
                ?? "application/octet-stream"
            parent.onPick(data, filename, mime)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            controller.dismiss(animated: true)
            parent.onCancel()
        }
    }
}

// MARK: - 图片全屏查看（可双指缩放、双击放大/还原、可分享）

struct ImagePreviewView: View {
    let image: UIImage
    let filename: String
    var onClose: () -> Void

    @State private var scale: CGFloat = 1
    @State private var gestureScale: CGFloat = 1
    @State private var showShare = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale * gestureScale)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in gestureScale = value }
                        .onEnded { value in
                            scale = min(max(scale * value, 1), 5)
                            gestureScale = 1
                        })
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        scale = scale > 1 ? 1 : 2.5
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack {
                HStack(spacing: 12) {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(0.15)))
                    }
                    Text(filename)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(0.15)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheetView(items: [image])
        }
    }
}

// MARK: - 文件预览（QuickLook，自带分享按钮）

struct QuickLookSheetView: View {
    let url: URL
    /// 显示名用附件原文件名（缓存文件名带 id 前缀，不好看）。
    let filename: String
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.white.opacity(0.15)))
                }
                Text(filename)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.pageBase)

            QuickLookPreview(url: url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.pageBase.ignoresSafeArea())
    }
}

struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.url = url
        uiViewController.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(
            _ controller: QLPreviewController,
            previewItemAt index: Int
        ) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - 系统分享面板

struct ShareSheetView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
