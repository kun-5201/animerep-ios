import SwiftUI

/// 注册页：三步走完——图形验证码 → 短信/邮箱验证码 → 提交注册，成功后自动登录。
/// 协议见 GAP_AUDIT.md §8。dots 是用户读图后填的答案文本（原 App 是输入框 + 确认，
/// 不是点选坐标）；每一步失败都显示服务端返回的原样 message，不编造。
struct RegisterView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var api = APIClient.shared

    @State private var isEmailMode = true
    @State private var account = ""
    @State private var userName = ""
    @State private var password = ""
    @State private var captchaAnswer = ""
    @State private var smsCode = ""

    @State private var captchaImage: UIImage?
    @State private var captchaUUID: String?
    @State private var captchaLoading = false
    @State private var lastCaptchaAt: Date?
    @State private var showCaptchaZoom = false

    @State private var codeSent = false
    @State private var countdown = 0
    @State private var isSendingCode = false
    @State private var isRegistering = false
    @State private var errorMessage: String?

    private let countdownSeconds = 60

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("注册方式", selection: $isEmailMode) {
                    Text("邮箱注册").tag(true)
                    Text("手机号注册").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                VStack(spacing: 14) {
                    TextField(isEmailMode ? "请输入邮箱帐号" : "请输入手机号码", text: $account)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(isEmailMode ? .emailAddress : .phonePad)
                        .padding()
                        .glassCard(cornerRadius: 12)

                    TextField("请输入用户名", text: $userName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding()
                        .glassCard(cornerRadius: 12)

                    SecureField("请输入密码（至少 6 位）", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding()
                        .glassCard(cornerRadius: 12)
                }
                .padding(.horizontal)

                // 图形验证码：图只有 150x40、字符重叠旋转变色，人眼很难读，
                // 所以全宽显示 + 点图全屏放大（双指缩放/拖动），全屏里点图换一张。
                VStack(spacing: 8) {
                    if let captchaImage {
                        Image(uiImage: captchaImage)
                            .resizable()
                            .aspectRatio(150 / 40, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .glassCard(cornerRadius: 12)
                            .onTapGesture { showCaptchaZoom = true }
                    } else if captchaLoading {
                        ProgressView()
                            .aspectRatio(150 / 40, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                    } else {
                        Button("点此加载验证码") { Task { await loadCaptcha() } }
                            .font(.subheadline)
                            .foregroundColor(AnimerepTokens.accent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glassPill()
                            .aspectRatio(150 / 40, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                    }
                    TextField("请输入图中字符（按从左到右顺序）", text: $captchaAnswer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding()
                        .glassCard(cornerRadius: 12)
                    Text("看不清点图片放大，点图片换一张")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
                .fullScreenCover(isPresented: $showCaptchaZoom) {
                    if let captchaImage {
                        CaptchaZoomView(
                            image: captchaImage,
                            onRefresh: {
                                await loadCaptcha()
                                return errorMessage
                            },
                            onClose: { showCaptchaZoom = false }
                        )
                    }
                }

                // 短信 / 邮箱验证码
                HStack(spacing: 12) {
                    TextField("请输入验证码", text: $smsCode)
                        .keyboardType(.numberPad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding()
                        .glassCard(cornerRadius: 12)
                    Button {
                        Task { await sendCode() }
                    } label: {
                        if isSendingCode {
                            ProgressView().tint(.white)
                        } else if countdown > 0 {
                            Text("\(countdown)s 后重发")
                                .font(.subheadline)
                                .foregroundColor(.white)
                        } else {
                            Text("获取验证码")
                                .font(.subheadline)
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 120)
                    .padding(.vertical, 14)
                    .glassAccent(cornerRadius: 12)
                    .disabled(isSendingCode || countdown > 0)
                }
                .padding(.horizontal)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Button {
                    Task { await doRegister() }
                } label: {
                    if isRegistering {
                        ProgressView().tint(.white)
                    } else {
                        Text("注册并登录")
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .glassAccent(cornerRadius: 12)
                .padding(.horizontal)
                .disabled(isRegistering || !canRegister)

                Spacer()
            }
            .padding(.top, 24)
        }
        .navigationTitle("注册")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadCaptcha() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if countdown > 0 { countdown -= 1 }
        }
    }

    private var canRegister: Bool {
        !account.isEmpty && !userName.isEmpty && password.count >= 6 && !smsCode.isEmpty
    }

    /// 换一张图形验证码。原 App 3 秒内重复获取会提示过于频繁，限制保留。
    /// 返回是否真的换到新图（限流/失败时返回 false，errorMessage 里有原因）。
    @discardableResult
    private func loadCaptcha() async -> Bool {
        if let lastCaptchaAt, Date().timeIntervalSince(lastCaptchaAt) < 3 {
            errorMessage = "获取问题过于频繁，请稍后重试！"
            return false
        }
        captchaLoading = true
        errorMessage = nil
        do {
            let data = try await api.fetchCaptcha()
            lastCaptchaAt = Date()
            captchaUUID = data.uuid
            captchaAnswer = ""
            let b64 = data.image_base64.split(separator: ",", maxSplits: 1).last.map(String.init)
                ?? data.image_base64
            if let raw = Data(base64Encoded: b64), let image = UIImage(data: raw) {
                captchaImage = image
            } else {
                errorMessage = "验证码图片加载失败，请点图片重试"
                captchaLoading = false
                return false
            }
        } catch {
            errorMessage = error.localizedDescription
            captchaLoading = false
            return false
        }
        captchaLoading = false
        return true
    }

    private func sendCode() async {
        let account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEmailMode, !isValidEmail(account) {
            errorMessage = "请输入正确的邮箱"
            return
        }
        if !isEmailMode, !isValidPhone(account) {
            errorMessage = "请输入正确的中国大陆号码"
            return
        }
        guard let uuid = captchaUUID, !uuid.isEmpty else {
            errorMessage = "请先完成图形验证码"
            return
        }
        // 答案去首尾空白再发：多一个空格服务端就判错。
        let answer = captchaAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else {
            errorMessage = "请先完成图形验证码"
            return
        }
        isSendingCode = true
        errorMessage = nil
        do {
            try await api.sendSmsCode(account: account, uuid: uuid, dots: answer)
            codeSent = true
            countdown = countdownSeconds
        } catch {
            // 图形验证码答错：服务端回 429101「验证不通过」，自动换一张新图，
            // 不让用户对着旧图死磕；3 秒限流内换不到时保留限流提示。
            if isCaptchaMismatch(error) {
                if await loadCaptcha() {
                    errorMessage = "图形验证码不对，已换一张，请重新输入"
                }
            } else {
                errorMessage = error.localizedDescription
            }
        }
        isSendingCode = false
    }

    /// 服务端认定的图形验证码答错：code 429101，message「验证不通过」。
    /// 错答案与空答案都回同一码，服务端不给格式区分信号。
    private func isCaptchaMismatch(_ error: Error) -> Bool {
        if let apiError = error as? APIError, case .server(let code, let message) = apiError {
            return code == 429101 || message.contains("验证不通过")
        }
        return false
    }

    private func doRegister() async {
        let account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEmailMode, !isValidEmail(account) {
            errorMessage = "请输入正确的邮箱"
            return
        }
        if !isEmailMode, !isValidPhone(account) {
            errorMessage = "请输入正确的中国大陆号码"
            return
        }
        if userName.trimmingCharacters(in: .whitespaces).isEmpty {
            errorMessage = "请输入用户名"
            return
        }
        if password.count < 6 {
            errorMessage = "密码不得小于6个字符"
            return
        }
        if smsCode.isEmpty {
            errorMessage = "请输入验证码"
            return
        }
        isRegistering = true
        errorMessage = nil
        do {
            _ = try await api.register(
                account: account,
                userName: userName.trimmingCharacters(in: .whitespaces),
                smsCode: smsCode.trimmingCharacters(in: .whitespaces),
                password: password
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        isRegistering = false
    }

    private func isValidEmail(_ text: String) -> Bool {
        let pattern = #"^[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private func isValidPhone(_ text: String) -> Bool {
        let pattern = #"^1[3-9]\d{9}$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}
