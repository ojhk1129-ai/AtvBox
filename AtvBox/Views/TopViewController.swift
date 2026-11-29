import UIKit

/// 取最顶层 VC：keyWindow 的 root，一路跟到 presented。
/// LiveContainer 里 SwiftUI 的弹窗 / 选择器经常弹不出来，
/// UIKit 的从最顶层 VC 直出才稳。
enum TopViewController {
    static func current() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
