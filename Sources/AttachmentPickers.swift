import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import QuickLook

// 附件相关的 UIKit 封装：照片选择（PHPicker，iOS 14+，不需要相册权限）、
// 文件选择（UIDocumentPicker asCopy，iOS 14+）、图片全屏查看、QuickLook 预览、分享面板。

// MARK: - 照片选择（可多选，最多 4 张/个，与中继单条上限一致）

struct PhotoPickerView: UIViewControllerRepresentable {
    /// 还能再选几个（输入区已有附件时相应减少），至少 1。
    var maxSelection: Int = 4
    /// 拿到多张图片/视频的字节、文件名、mime 后回调（主线程，顺序与选择一致）。
    var onPick: ([(Data, String, String)]) -> Void
    var onError: (String) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = max(1, min(maxSelection, 4))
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
            guard !results.isEmpty else {
                parent.onCancel()
                return
            }
            let onPick = parent.onPick
            let onError = parent.onError
            let providers = results.map { $0.itemProvider }
            Task {
                var picked: [(Data, String, String)] = []
                var failed = 0
                var tooLarge = false
                // 逐个顺序读，保持选择顺序，也避免多张大图同时进内存。
                for provider in providers {
                    switch await PhotoPickerView.load(provider) {
                    case .success(let item):
                        picked.append(item)
                    case .tooLarge:
                        tooLarge = true
                        failed += 1
                    case .failed:
                        failed += 1
                    }
                }
                await MainActor.run {
                    if !picked.isEmpty {
                        onPick(picked)
                    }
                    if tooLarge {
                        onError("有视频太大了，最大支持 20MB，已跳过太大的那个。")
                    } else if failed > 0 && picked.isEmpty {
                        onError("选的照片读不出来，请换一张再试。")
                    } else if failed > 0 {
                        onError("有 \(failed) 张读不出来，已跳过，其余已添加。")
                    }
                }
            }
        }
    }

    enum LoadResult {
        case success((Data, String, String))
        case tooLarge
        case failed
    }

    static func load(_ provider: NSItemProvider) async -> LoadResult {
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
            return await withCheckedContinuation { continuation in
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
                    if tooLarge {
                        continuation.resume(returning: .tooLarge)
                    } else if let data = data, !data.isEmpty {
                        continuation.resume(returning: .success((data, filename, mime)))
                    } else {
                        continuation.resume(returning: .failed)
                    }
                }
            }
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
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                if let data = data, !data.isEmpty {
                    continuation.resume(returning: .success((data, filename, mime)))
                } else {
                    continuation.resume(returning: .failed)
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

// MARK: - 文件选择（可多选，最多 4 个）

struct DocumentPickerView: UIViewControllerRepresentable {
    var onPick: ([(Data, String, String)]) -> Void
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
        picker.allowsMultipleSelection = true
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
            guard !urls.isEmpty else {
                parent.onCancel()
                return
            }
            var picked: [(Data, String, String)] = []
            for url in urls {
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
                        "「\(filename)」太大了（\(RelayAttachment.formatBytes(size.intValue))），最大支持 20MB，这次没有添加。")
                    return
                }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    parent.onError("「\(filename)」读不出来，这次没有添加，请换一个再试。")
                    return
                }
                let ext = url.pathExtension
                let mime = UTType(filenameExtension: ext)?.preferredMIMEType
                    ?? "application/octet-stream"
                picked.append((data, filename, mime))
            }
            parent.onPick(picked)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            controller.dismiss(animated: true)
            parent.onCancel()
        }
    }
}

// MARK: - 附件导出保存（保存到「文件」App）

/// 保存/分享前把附件拷成原文件名：缓存文件名带 id 前缀（如 <id>-youtube.js），
/// 直接导出会把前缀带进「文件」，导入 CatFlix 时名字也变了，必须还原。
enum AttachmentExport {
    static func sanitizedFilename(_ raw: String) -> String {
        var name = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            name = "file"
        }
        return name
    }

    /// 拷一份到临时目录、文件名用附件原名（扩展名保真），返回导出 URL。
    static func prepareCopy(from source: URL, filename: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-export", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(sanitizedFilename(filename))
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: source, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    /// 只有 UIImage、没有原文件时（发送前预览）把图片数据写成文件再导出；
    /// 扩展名跟实际数据走（png 用 png，其余 jpeg），不拿 .heic 名装 jpeg 数据。
    static func prepareImageCopy(image: UIImage, filename: String) -> URL? {
        let ext = (filename as NSString).pathExtension.lowercased()
        let data: Data?
        let outExt: String
        if ext == "png" {
            data = image.pngData()
            outExt = "png"
        } else {
            data = image.jpegData(compressionQuality: 0.95)
            outExt = "jpg"
        }
        guard let data = data, !data.isEmpty else { return nil }
        let base = (sanitizedFilename(filename) as NSString)
            .deletingPathExtension
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-export", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(
            "\(base.isEmpty ? "图片" : base).\(outExt)")
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch {
            return nil
        }
    }
}

/// 系统「保存到文件」面板（UIDocumentPicker 导出模式，iOS 14+）：
/// 用户选「文件」App 里的位置，系统把文件拷过去，文件名/扩展名原样。
struct DocumentExporterView: UIViewControllerRepresentable {
    let url: URL
    var onDone: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController, context: Context
    ) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var parent: DocumentExporterView

        init(parent: DocumentExporterView) {
            self.parent = parent
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            controller.dismiss(animated: true)
            parent.onDone()
        }

        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController
        ) {
            controller.dismiss(animated: true)
            parent.onCancel()
        }
    }
}

// MARK: - 图片全屏查看（可双指缩放、双击放大/还原、可保存到文件/分享）

struct ImagePreviewView: View {
    @EnvironmentObject private var state: AppState
    let image: UIImage
    let filename: String
    /// 原文件本地 URL（收到的图片有，发送前预览为 nil 走图片数据导出）。
    var fileURL: URL? = nil
    var onClose: () -> Void

    @State private var scale: CGFloat = 1
    @State private var gestureScale: CGFloat = 1
    @State private var showShare = false
    @State private var exportURL: URL?
    @State private var showExporter = false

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
                        saveToFiles()
                    } label: {
                        Text("保存到文件")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 40)
                            .background(Capsule().fill(Color.white.opacity(0.15)))
                    }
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
            // 有原文件就分享文件本身（保文件名），没有才分享图片。
            if let fileURL = fileURL,
               let copy = AttachmentExport.prepareCopy(
                   from: fileURL, filename: filename) {
                ShareSheetView(items: [copy])
            } else {
                ShareSheetView(items: [image])
            }
        }
        .sheet(isPresented: $showExporter) {
            if let exportURL = exportURL {
                DocumentExporterView(url: exportURL, onDone: {
                    showExporter = false
                    state.log("attachment_saved", "image")
                    state.notice = "已保存到「文件」，去「文件」App 里看"
                }, onCancel: {
                    showExporter = false
                })
            }
        }
    }

    private func saveToFiles() {
        let copy: URL?
        if let fileURL = fileURL {
            copy = AttachmentExport.prepareCopy(
                from: fileURL, filename: filename)
        } else {
            copy = AttachmentExport.prepareImageCopy(
                image: image, filename: filename)
        }
        guard let copy = copy else {
            state.notice = "保存失败，文件读不出来，请重试"
            return
        }
        exportURL = copy
        showExporter = true
    }
}

// MARK: - 文件预览（QuickLook + 保存到文件/分享）

// QuickLook 嵌在自制 sheet 里时系统分享按钮不出现（顶栏是自制的），
// 之前点开文件只能看、存不出去。顶栏明确加「保存到文件」和分享，
// 导出前拷成原文件名，.js 等文本类附件原样存进「文件」App。
struct QuickLookSheetView: View {
    @EnvironmentObject private var state: AppState
    let url: URL
    /// 显示名用附件原文件名（缓存文件名带 id 前缀，不好看）。
    let filename: String
    var onClose: () -> Void

    @State private var exportURL: URL?
    @State private var showExporter = false
    @State private var showShare = false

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
                Button {
                    saveToFiles()
                } label: {
                    Text("保存到文件")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(Capsule().fill(Color.white.opacity(0.15)))
                }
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
            .padding(.vertical, 10)
            .background(Color.pageBase)

            QuickLookPreview(url: url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.pageBase.ignoresSafeArea())
        .sheet(isPresented: $showExporter) {
            if let exportURL = exportURL {
                DocumentExporterView(url: exportURL, onDone: {
                    showExporter = false
                    state.log("attachment_saved", "file")
                    state.notice = "已保存到「文件」，去「文件」App 里看"
                }, onCancel: {
                    showExporter = false
                })
            }
        }
        .sheet(isPresented: $showShare) {
            if let copy = AttachmentExport.prepareCopy(
                from: url, filename: filename) {
                ShareSheetView(items: [copy])
            }
        }
    }

    private func saveToFiles() {
        guard let copy = AttachmentExport.prepareCopy(
            from: url, filename: filename) else {
            state.notice = "保存失败，文件读不出来，请重试"
            return
        }
        exportURL = copy
        showExporter = true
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
