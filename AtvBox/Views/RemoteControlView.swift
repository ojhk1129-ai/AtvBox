import SwiftUI

/// 电视遥控器：从详情页左边滑出来的半透明面板（照 OK影视台单那个样式）。
/// 方向键、确定、返回、主页、菜单、音量、电源，走 ADB input keyevent。
struct RemoteControlView: View {
    /// 当前连接（nil 时按钮禁用）。
    var connection: ADBConnection?
    var onClose: () -> Void = {}

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Text("遥控器")
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .foregroundColor(.white.opacity(0.7))
                }
            }

            // 电源
            HStack {
                Spacer()
                keyButton(systemImage: "power", label: "电源", code: 26, tint: .red)
            }

            // 方向盘：上 / 下 / 左 / 右 + 中间确定
            VStack(spacing: 10) {
                keyButton(systemImage: "chevron.up", label: "上", code: 19)
                HStack(spacing: 10) {
                    keyButton(systemImage: "chevron.left", label: "左", code: 21)
                    keyButton(systemImage: "circle", label: "确定", code: 23, prominent: true)
                    keyButton(systemImage: "chevron.right", label: "右", code: 22)
                }
                keyButton(systemImage: "chevron.down", label: "下", code: 20)
            }

            // 返回 / 主页 / 菜单
            HStack(spacing: 10) {
                keyButton(systemImage: "arrow.uturn.left", label: "返回", code: 4)
                keyButton(systemImage: "house", label: "主页", code: 3)
                keyButton(systemImage: "line.3.horizontal", label: "菜单", code: 82)
            }

            // 音量
            HStack(spacing: 10) {
                keyButton(systemImage: "speaker.wave.2", label: "音量+", code: 24)
                keyButton(systemImage: "speaker", label: "音量-", code: 25)
                keyButton(systemImage: "speaker.slash", label: "静音", code: 164)
            }

            Spacer()
            Text("点一下发一个按键")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.6))
        }
        .padding(20)
        .frame(width: 280)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.75))
    }

    private func keyButton(systemImage: String, label: String, code: Int, tint: Color? = nil, prominent: Bool = false) -> some View {
        Button {
            press(code)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title2)
                Text(label)
                    .font(.caption)
            }
            .frame(width: prominent ? 72 : 64, height: prominent ? 72 : 64)
            .background(prominent ? Color.blue : (tint ?? Color.white.opacity(0.18)))
            .foregroundColor(.white)
            .clipShape(Circle())
        }
        .disabled(connection == nil)
    }

    /// 按键即发即走，不等回执卡界面。
    private func press(_ code: Int) {
        guard let conn = connection else { return }
        Task {
            try? await conn.sendKeyEvent(code)
        }
    }
}
