import UIKit
import UniformTypeIdentifiers

/// 文件选择桥：绕过 SwiftUI 的 .fileImporter。
///
/// LiveContainer 里 SwiftUI 的 fileImporter 打不开，改用 UIKit 的
/// UIDocumentPickerViewController，从最顶层 VC 直出。
/// 关键：asCopy: true，让系统把选中的文件拷进 App 沙盒 tmp，
/// 读文件不需要安全作用域，全程不调 startAccessing。
/// 类型过滤不在 picker 里较真（只传宽类型 .data 兜底），各处按扩展名自己验。
enum DocumentPickerError: Error, LocalizedError {
    case cancelled
    case noPresenter
    case notAPK

    var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消"
        case .noPresenter: return "找不到可以弹出选择器的窗口"
        case .notAPK: return "请选择 .apk 文件"
        }
    }
}

final class DocumentPickerBridge: NSObject, UIDocumentPickerDelegate {
    private static var current: DocumentPickerBridge?

    private let completion: (Result<URL, Error>) -> Void

    private init(completion: @escaping (Result<URL, Error>) -> Void) {
        self.completion = completion
    }

    /// 选一个 APK 文件。成功给 URL（已是沙盒 tmp 里的副本），取消或出错给 error。
    static func pickAPK(completion: @escaping (Result<URL, Error>) -> Void) {
        let bridge = DocumentPickerBridge(completion: completion)
        current = bridge

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType.data], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = bridge

        guard let presenter = TopViewController.current() else {
            current = nil
            completion(.failure(DocumentPickerError.noPresenter))
            return
        }
        presenter.present(picker, animated: true)
    }

    private func finish(_ result: Result<URL, Error>) {
        Self.current = nil
        DispatchQueue.main.async { [completion] in completion(result) }
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            finish(.failure(DocumentPickerError.cancelled))
            return
        }
        guard url.pathExtension.lowercased() == "apk" else {
            finish(.failure(DocumentPickerError.notAPK))
            return
        }
        finish(.success(url))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(.failure(DocumentPickerError.cancelled))
    }
}
