import SwiftUI

@MainActor struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ValueState private var draft: SeasunPreferences
    @Environment(\.openURL) private var openURL
    private let scrolls: Bool

    init(model: AppModel, scrolls: Bool = true) {
        self.model = model
        self.scrolls = scrolls
        _draft = State(initialValue: model.preferences)
    }

    /// 设置状态与概览使用同一份有效后台响应，不能因 AX 兼容读取成功就标记后台已连接。
    var sourceStatusText: String {
        if model.tokenHubQuotaIsDirect {
            return model.freshTokenHubQuota(at: model.tokenHubNow()) != nil
                ? "企业后台直接来源：已直接读取"
                : "企业后台直接来源：快照已过期，等待自动刷新"
        }
        if model.tokenHubDirectFailure != nil { return model.userFacingStatus }
        return "企业后台直接来源：尚未连接，等待自动读取"
    }

    static func versionText(bundle: Bundle = .main) -> String {
        guard bundle.bundleIdentifier == "com.tupig.TokenStatMenu",
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !version.isEmpty, !build.isEmpty else { return "开发运行（未打包）" }
        return "版本 \(version)（构建 \(build)）"
    }

    var body: some View {
        Group {
            if scrolls { ScrollView(.vertical, showsIndicators: false) { settingsContent } }
            else { settingsContent }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupBox("企业后台") {
                VStack(alignment: .leading, spacing: 5) {
                    Text(sourceStatusText)
                        .accessibilityElement(children: .ignore)
                        .accessibilityIdentifier("seasun-source-status")
                        .accessibilityLabel(sourceStatusText)
                    if let lastRead = model.lastSuccessfulTokenHubReadAt {
                        Text("最近读取 \(lastRead.formatted(date: .abbreviated, time: .standard))")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            .accessibilityLabel("Seasun Token Hub")

            GroupBox("偏好") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("刷新间隔")
                        Spacer()
                        TextField("60", value: $draft.refreshSeconds, format: .number)
                            .frame(width: 58)
                            .multilineTextAlignment(.trailing)
                            .labelsHidden()
                            .help("可设为 15–3600 秒")
                            .accessibilityIdentifier("refresh-seconds")
                            .accessibilityLabel("刷新秒数")
                        Text("秒").foregroundStyle(.secondary)
                    }
                    Color.clear.frame(width: 0, height: 0)
                        .accessibilityElement()
                        .accessibilityIdentifier("refresh-seconds-value")
                        .accessibilityLabel("当前刷新秒数 \(draft.refreshSeconds)")
                    Toggle("界面兼容读取", isOn: $draft.tokenHubCompatibilityReadEnabled)
                        .help("关闭后仍会自动读取企业后台。")
                        .accessibilityIdentifier("token-hub-compatibility-toggle")
                        .accessibilityLabel("Token Hub 界面兼容读取（可选）")
                    if draft.tokenHubCompatibilityReadEnabled {
                        if !model.tokenHubQuotaIsDirect {
                            Text(model.tokenHubQuotaStatusText)
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityElement(children: .ignore)
                                .accessibilityIdentifier("token-hub-quota-status")
                                .accessibilityLabel(model.tokenHubQuotaStatusText)
                        }
                        Button("请求辅助功能访问…") {
                            model.requestTokenHubAccessibilityAccess()
                        }
                        .disabled(model.isTestFixture)
                        .help("仅用于读取 Token Hub 界面快照。")
                    }
                    HStack(spacing: 8) {
                        Button("保存偏好") {
                            if model.savePreferences(draft) { draft = model.preferences }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("重载偏好") {
                            model.reload()
                            draft = model.preferences
                        }
                        .accessibilityLabel("重新加载偏好")
                    }
                    if !model.message.isEmpty {
                        Text(model.message).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }

            HStack(spacing: 8) {
                Text(Self.versionText())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("app-version")
                Spacer()
                Button("检查更新…") {
                    AppUpdateSource.openProjectReleases(using: openURL.callAsFunction)
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("check-for-updates")
                .accessibilityLabel("检查更新")
                .accessibilityHint("打开官方发布页面")
            }
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}
