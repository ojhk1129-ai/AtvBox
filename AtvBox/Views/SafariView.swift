import SafariServices
import SwiftUI

/// 在 App 里打开一个网页（扫一扫扫到的传文字页面），右上角有关闭。
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
