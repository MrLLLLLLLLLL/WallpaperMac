import SwiftUI
import WallpaperMacCore

struct HiddenWallpaperAuthRequest: Identifiable {
    enum Mode: Equatable {
        case setPassword
        case unlock
        case resetPassword
        case changePassword
    }

    enum Purpose: Equatable {
        case enableVisibility
        case hide(Set<UUID>)
        case changePassword
    }

    let id: UUID
    let mode: Mode
    let purpose: Purpose

    init(id: UUID = UUID(), mode: Mode, purpose: Purpose) {
        self.id = id
        self.mode = mode
        self.purpose = purpose
    }
}

struct HiddenWallpaperAuthSheet: View {
    @ObservedObject var model: LibraryViewModel
    let request: HiddenWallpaperAuthRequest
    @Environment(\.dismiss) private var dismiss
    @State private var currentPassword = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var visibleFields: Set<Field> = []
    @State private var isSubmitting = false
    @State private var isResetConfirmationPresented = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case currentPassword
        case password
        case confirmation
    }

    private var activeMode: HiddenWallpaperAuthRequest.Mode {
        guard let activeRequest = model.hiddenAuthRequest, activeRequest.id == request.id else {
            return request.mode
        }
        return activeRequest.mode
    }

    private var isSettingPassword: Bool {
        activeMode == .setPassword || activeMode == .resetPassword
    }

    private var needsConfirmation: Bool {
        isSettingPassword || activeMode == .changePassword
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        switch activeMode {
        case .setPassword, .resetPassword:
            return !password.isEmpty && !confirmation.isEmpty
        case .unlock:
            return !password.isEmpty
        case .changePassword:
            return !currentPassword.isEmpty && !password.isEmpty && !confirmation.isEmpty
        }
    }

    private var title: String {
        switch activeMode {
        case .setPassword: return "设置隐藏壁纸密码"
        case .unlock: return "解锁隐藏壁纸"
        case .resetPassword: return "重置隐藏壁纸密码"
        case .changePassword: return "修改隐藏壁纸密码"
        }
    }

    private var icon: String {
        switch activeMode {
        case .setPassword, .resetPassword: return "lock.badge.plus"
        case .unlock: return "lock.open"
        case .changePassword: return "key.horizontal"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                Text(title)
                    .font(.title3.weight(.semibold))
            }

            description

            if activeMode == .changePassword {
                passwordInput("当前密码", text: $currentPassword, field: .currentPassword) {
                    focusedField = .password
                }
            }

            passwordInput(
                activeMode == .unlock ? "密码" : "新密码",
                text: $password,
                field: .password
            ) {
                if needsConfirmation {
                    focusedField = .confirmation
                } else {
                    submit()
                }
            }

            if activeMode == .unlock {
                Button("忘记密码？") {
                    isResetConfirmationPresented = true
                }
                .buttonStyle(.link)
                .font(.callout)
            }

            if needsConfirmation {
                passwordInput("确认新密码", text: $confirmation, field: .confirmation, onSubmit: submit)
                Text("至少 \(HiddenWallpaperLock.minimumPasswordLength) 个字符")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = model.hiddenAuthError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.danger)
            }

            HStack {
                Spacer()
                Button("取消") {
                    model.cancelHiddenAuth()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(primaryActionTitle) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear {
            focusedField = activeMode == .changePassword ? .currentPassword : .password
        }
        .onChange(of: model.hiddenAuthRequest?.id) { requestID in
            if requestID == nil {
                dismiss()
            }
        }
        .onChange(of: model.hiddenAuthError) { error in
            if error != nil {
                isSubmitting = false
            }
        }
        .confirmationDialog(
            "重置隐藏壁纸密码？",
            isPresented: $isResetConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("重置密码", role: .destructive) {
                model.beginHiddenPasswordReset(for: request.id)
                focusedField = .password
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("无需输入旧密码即可设置新密码。旧密码无法恢复；壁纸文件和隐藏状态会保留，继续当前操作时可能显示隐藏壁纸。此密码只控制应用内可见性，不会加密文件。")
        }
    }

    @ViewBuilder
    private var description: some View {
        switch activeMode {
        case .setPassword:
            Text("首次隐藏壁纸需要设置密码。密码校验信息保存在当前壁纸库中。")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .unlock:
            Text("输入密码后才能显示隐藏壁纸和编辑相关队列。")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .resetPassword:
            Text("设置新密码将替换当前密码，并继续刚才的操作。现有壁纸及其隐藏状态会保留。")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .changePassword:
            Text("验证当前密码后设置新密码。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var primaryActionTitle: String {
        switch activeMode {
        case .setPassword: return "设置并继续"
        case .unlock: return "解锁"
        case .resetPassword: return "重置并继续"
        case .changePassword: return "保存新密码"
        }
    }

    private func passwordInput(
        _ title: String,
        text: Binding<String>,
        field: Field,
        onSubmit: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Group {
                if visibleFields.contains(field) {
                    TextField(title, text: text)
                } else {
                    SecureField(title, text: text)
                }
            }
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .focused($focusedField, equals: field)
            .onSubmit(onSubmit)

            Button {
                if visibleFields.contains(field) {
                    visibleFields.remove(field)
                } else {
                    visibleFields.insert(field)
                }
            } label: {
                Image(systemName: visibleFields.contains(field) ? "eye.slash" : "eye")
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(visibleFields.contains(field) ? "隐藏密码" : "显示密码")
            .accessibilityLabel(visibleFields.contains(field) ? "隐藏密码" : "显示密码")
        }
        .padding(.horizontal, 9)
        .frame(height: 36)
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(AppTheme.Palette.hairlineStrong, lineWidth: 1)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        isSubmitting = true
        model.submitHiddenPassword(
            currentPassword: currentPassword,
            password: password,
            confirmation: needsConfirmation ? confirmation : nil
        )
    }
}
