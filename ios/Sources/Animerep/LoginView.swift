import SwiftUI

struct LoginView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var api = APIClient.shared

    @State private var isEmailMode = true
    @State private var account = ""
    @State private var password = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?
    private enum Field { case account, password }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Picker("登录方式", selection: $isEmailMode) {
                    Text("邮箱登录").tag(true)
                    Text("手机号登录").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                VStack(spacing: 14) {
                    TextField(isEmailMode ? "请输入邮箱帐号" : "请输入手机号码", text: $account)
                        .focused($focusedField, equals: .account)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(isEmailMode ? .emailAddress : .phonePad)
                        .padding()
                        .glassCard(cornerRadius: 12)
                    SecureField("请输入密码", text: $password)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { Task { await doLogin() } }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding()
                        .glassCard(cornerRadius: 12)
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
                    Task { await doLogin() }
                } label: {
                    if isLoading {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text("登录")
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .glassAccent(cornerRadius: 12)
                .padding(.horizontal)
                .disabled(isLoading || account.isEmpty || password.isEmpty)

                Text("登录后观看历史会记录到服务端，换设备也能接着看。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                NavigationLink("没有账号？去注册") {
                    RegisterView()
                }
                .font(.subheadline)
                .padding(.top, 4)

                Spacer()
            }
            .padding(.top, 24)
            .navigationTitle("登录")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                // 只预填上次登录的账号，密码永不落盘、每次手输。
                if account.isEmpty, let saved = TokenStore.loadAccount() {
                    account = saved
                    isEmailMode = saved.contains("@")
                }
            }
            .onChange(of: api.isLoggedIn) { loggedIn in
                // 注册页自动登录成功后，登录页也一并退出
                if loggedIn { dismiss() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func doLogin() async {
        let account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEmailMode, !isValidEmail(account) {
            errorMessage = "请输入正确的邮箱"
            return
        }
        if password.count < 6 {
            errorMessage = "密码不得小于6个字符"
            return
        }
        focusedField = nil
        isLoading = true
        errorMessage = nil
        do {
            _ = try await api.login(account: account, password: password)
            password = ""
            dismiss()
        } catch {
            // 显示服务端返回的原样 message，不编造
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func isValidEmail(_ text: String) -> Bool {
        let pattern = #"^[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}
