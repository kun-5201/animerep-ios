import CoreImage
import SwiftUI
import UIKit

/// 反馈入口：用户自己的 QQ 群“kun 软件反馈”（群号 724899514）。
/// 点反馈 → 实时解码 bundle 里的二维码图拿到加群链接 → QQ 已装就直接打开
/// QQ 申请入群页；解不出链接或没装 QQ 时，退回显示二维码页（扫码加群 + 复制群号）。
/// 不再走动漫共和国的 POST /app/feedbacks/create（APIClient.sendFeedback 已删）。
enum FeedbackQQ {
    static let groupName = "kun 软件反馈"
    static let groupNumber = "724899514"
    static let qrImageName = "feedback-qq-group"

    /// 从 bundle 里的二维码图实时解码加群链接。
    /// 实测解出 https://qm.qq.com/q/p2JzZr6DpS（2026-12-08，用 zxing 解码用户给的原图）。
    static func decodeJoinLink() -> URL? {
        guard let url = Bundle.main.url(forResource: qrImageName, withExtension: "jpg"),
              let ciImage = CIImage(contentsOf: url)
        else { return nil }
        let options: [String: Any] = [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: options)
        else { return nil }
        let features = detector.features(in: ciImage).compactMap { $0 as? CIQRCodeFeature }
        guard let text = features.first?.messageString?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let link = URL(string: text)
        else { return nil }
        return link
    }

    /// 是否装了 QQ。canOpenURL 需 Info.plist 里声明 mqqapi/mqq/qq（见 project.yml）。
    static var isQQInstalled: Bool {
        guard let probe = URL(string: "mqqapi://") else { return false }
        return UIApplication.shared.canOpenURL(probe)
    }

    /// 点反馈的主入口：能直跳就打开 QQ 申请入群页，返回 true；
    /// 解不出链接或没装 QQ 返回 false，调用方弹二维码页兜底。
    @discardableResult
    static func tryOpenJoin() -> Bool {
        guard let link = decodeJoinLink(), isQQInstalled else { return false }
        UIApplication.shared.open(link, options: [:], completionHandler: nil)
        return true
    }
}

/// 反馈兜底页：二维码大图（用户给的原图，原样显示）+ 群名 + 群号 + 复制群号；
/// 能解出加群链接时才有“打开 QQ 加群”按钮（解不出只留复制群号，不编链接、不做假跳转）。
struct FeedbackQRView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private let joinLink = FeedbackQQ.decodeJoinLink()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let image = UIImage(named: FeedbackQQ.qrImageName) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(
                                RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
                    }
                    Text(FeedbackQQ.groupName)
                        .font(.animerepBody(size: AnimerepTokens.size20))
                        .fontWeight(.semibold)
                    Text("群号：\(FeedbackQQ.groupNumber)")
                        .font(.animerepBody(size: AnimerepTokens.size16))
                        .foregroundColor(.secondary)
                    Text("扫一扫二维码，加入群聊")
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(.secondary)
                    Button {
                        UIPasteboard.general.string = FeedbackQQ.groupNumber
                        copied = true
                    } label: {
                        Text(copied ? "已复制群号" : "复制群号")
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .glassAccent(cornerRadius: 12)
                    if let link = joinLink {
                        Button {
                            UIApplication.shared.open(link, options: [:], completionHandler: nil)
                        } label: {
                            Text("打开 QQ 加群")
                                .fontWeight(.semibold)
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .glassAccent(cornerRadius: 12)
                    }
                }
                .padding()
            }
            .navigationTitle("反馈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
