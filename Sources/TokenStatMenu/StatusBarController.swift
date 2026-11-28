import AppKit
import Combine
import SwiftUI

/// 将视图构建留在 UI 层，测试可用模拟模型包装实际构建器。
struct StatusBarContentFactories {
    let dashboard: @MainActor (AppModel) -> NSViewController
    /// Production-only factory that lets the SwiftUI view report its unconstrained content size.
    /// Test factories keep the simple dashboard closure and are not coupled to popover resizing.
    let adaptiveDashboard: (@MainActor (AppModel, @escaping @MainActor (CGSize) -> Void) -> NSViewController)?
    let tooltip: @MainActor (AppModel) -> String
    let projectedTooltip: (@MainActor (AppModel, Date, TokenHubQuotaPresentation) -> String)?
    init(dashboard: @escaping @MainActor (AppModel) -> NSViewController,
         tooltip: @escaping @MainActor (AppModel) -> String,
         projectedTooltip: (@MainActor (AppModel, Date, TokenHubQuotaPresentation) -> String)? = nil,
         adaptiveDashboard: (@MainActor (AppModel, @escaping @MainActor (CGSize) -> Void) -> NSViewController)? = nil) {
        self.dashboard = dashboard; self.adaptiveDashboard = adaptiveDashboard
        self.tooltip = tooltip; self.projectedTooltip = projectedTooltip
    }
    static var production: StatusBarContentFactories {
        StatusBarContentFactories(dashboard: { NSHostingController(rootView: DashboardView(model: $0)) },
            tooltip: { $0.menuTooltip },
            projectedTooltip: { model, now, projection in
                model.menuTooltip(at: now, quotaPresentation: projection)
            },
            adaptiveDashboard: { model, reportContentSize in
                NSHostingController(rootView: DashboardView(model: model,
                    preferredContentSizeChanged: reportContentSize))
            })
    }
}

@MainActor final class StatusBarController: NSObject, NSPopoverDelegate {
    private let item: NSStatusItem
    private let popover = NSPopover()
    private let model: AppModel
    private let factories: StatusBarContentFactories
    private var tooltipNeedsRefresh = true
    private var lastTooltipTimeState: PresentationTimeState?
    private var presentationObservers = Set<AnyCancellable>()
    private var lastTitle = ""
    private var lastColor: NSColor?
    private var lastDiagnostic = Date.distantPast
    private var lastIntrinsicPanelSize = CGSize.zero
    private let diagnosticsURL: URL?
    init(model: AppModel, factories: StatusBarContentFactories = .production,
         diagnosticsURL: URL? = StatusBarController.commandLineDiagnosticsURL()) {
        self.model = model
        self.factories = factories
        self.diagnosticsURL = diagnosticsURL
        // 保留强引用，否则 NSStatusItem 释放时会从菜单栏消失。
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        item.autosaveName = "TokenStatMenu.Metrics"
        popover.behavior = .transient; popover.animates = false; popover.delegate = self
        popover.contentSize = PanelMetrics.size
        if let button = item.button {
            button.target = self; button.action = #selector(toggle)
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.setAccessibilityLabel("TokenStatMenu 实时 Token 速度")
        }
        // 数据或偏好变化时重建提示文本，半秒定时器只检查低开销的时效边界。
        model.objectWillChange.sink { [weak self] in self?.tooltipNeedsRefresh = true }
            .store(in: &presentationObservers)
        NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.tooltipNeedsRefresh = true }
            .store(in: &presentationObservers)
        model.onTick = { [weak self] in self?.refreshTitle() }
        refreshTitle()
    }
    func refreshTitle() {
        let now = model.tokenHubNow()
        let projection = model.quotaPresentation(at: now)
        let title = model.title(at: now, quotaPresentation: projection)
        let color = model.alertColor(for: projection)
        if title != lastTitle || color != lastColor {
            lastTitle = title; lastColor = color
            item.button?.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: color
            ])
        }
        let timeState = model.presentationTimeState(at: now, quotaPresentation: projection)
        if tooltipNeedsRefresh || lastTooltipTimeState != timeState {
            item.button?.toolTip = factories.projectedTooltip?(model, now, projection) ?? factories.tooltip(model)
            tooltipNeedsRefresh = false
            lastTooltipTimeState = timeState
        }
        writeDiagnosticsIfRequested(at: now, projection: projection)
    }
    @objc func toggle() {
        if popover.isShown { popover.performClose(nil) } else { show() }
    }
    func show() {
        guard let button = item.button else { return }
        model.pruneHistoryBeforePanelDisplay()
        // 首次打开前不创建 SwiftUI 概览，创建后复用，以保留设置状态。
        if popover.contentViewController == nil {
            popover.contentViewController = factories.adaptiveDashboard?(model, { [weak self] size in
                self?.lastIntrinsicPanelSize = size
                self?.updatePopoverSize()
            }) ?? factories.dashboard(model)
        }
        updatePopoverSize()
        model.panelVisible = true
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            // 打开时不显示绿色默认按钮焦点环，按 Tab 后仍由原生导航设置焦点。
            window.makeFirstResponder(nil)
        }
    }
    func popoverDidClose(_ notification: Notification) { model.panelVisible = false }

    private func updatePopoverSize() {
        guard factories.adaptiveDashboard != nil else { return }
        let intrinsic = lastIntrinsicPanelSize == .zero ? PanelMetrics.size : lastIntrinsicPanelSize
        let preferred = PanelMetrics.preferredContentSize(intrinsic: intrinsic,
            availableHeight: availablePopoverHeight())
        guard preferred != popover.contentSize else { return }
        popover.contentSize = preferred
    }

    private func availablePopoverHeight() -> CGFloat {
        let screen = item.button?.window?.screen ?? NSScreen.main
        // Leave a small, stable margin for the menu bar and the popover arrow.
        return screen.map { $0.visibleFrame.height - 96 } ?? PanelMetrics.size.height
    }
    /// 集成测试可显式启用本地诊断，只输出允许的布尔值和资源计数。
    private func writeDiagnosticsIfRequested(at now: Date, projection: TokenHubQuotaPresentation) {
        guard let url = diagnosticsURL, now.timeIntervalSince(lastDiagnostic) >= 1 else { return }
        lastDiagnostic = now
        struct Report: Encodable {
            let seasunOnlyMode: Bool
            let backgroundServicesStarted: Bool
            let statusItemVisible: Bool
            let permissionPromptRequested: Bool
            let quotaPresent: Bool
            let directQuotaPresent: Bool
            let directQuotaStatus: String
            let fiveHourPresent: Bool
            let sevenDayPresent: Bool
            let fiveHourResetPresent: Bool
            let sevenDayResetPresent: Bool
            let resetTimePresent: Bool
            let monthlyUsagePresent: Bool
            let liveTokenSpeedPresent: Bool
            let sourceStatus: String
            let widgetSnapshotPublished: Bool
            let widgetChannelUnavailable: Bool
            let resetVoucherPresent: Bool
            let backgroundServiceResources: BackgroundServiceResources
        }
        let fiveHourResetPresent = projection.fiveHourCurrent.map { !$0.resetDisplay.isEmpty && $0.resetDisplay != "未知" } ?? false
        let sevenDayResetPresent = projection.sevenDayCurrent.map { !$0.resetDisplay.isEmpty && $0.resetDisplay != "未知" } ?? false
        let resetTimePresent = fiveHourResetPresent || sevenDayResetPresent
        let report = Report(
            seasunOnlyMode: model.isSeasunOnly,
            backgroundServicesStarted: model.backgroundServicesStarted,
            statusItemVisible: item.isVisible,
            permissionPromptRequested: model.permissionPromptRequested,
            quotaPresent: projection.fiveHourCurrent != nil || projection.sevenDayCurrent != nil || projection.monthlyCurrent != nil
                || model.quota != nil || model.fiveHourQuota != nil || model.sevenDayQuota != nil,
            directQuotaPresent: model.tokenHubQuotaIsDirect && projection.snapshotFresh,
            directQuotaStatus: model.tokenHubQuotaStatusText,
            fiveHourPresent: projection.fiveHourCurrent != nil,
            sevenDayPresent: projection.sevenDayCurrent != nil,
            fiveHourResetPresent: fiveHourResetPresent,
            sevenDayResetPresent: sevenDayResetPresent,
            resetTimePresent: resetTimePresent,
            monthlyUsagePresent: projection.monthlyCurrent != nil || model.quota?.used != nil,
            liveTokenSpeedPresent: model.config.dataSource == "localCodex"
                ? model.freshLocalLiveTurn(at: now) != nil : model.stats.active > 0,
            sourceStatus: model.sourceStatus,
            widgetSnapshotPublished: model.widgetSnapshotPublished,
            widgetChannelUnavailable: model.widgetChannelUnavailable,
            resetVoucherPresent: model.tokenHubQuotaSnapshot?.resetVoucherCount != nil,
            backgroundServiceResources: model.backgroundServiceResources)
        if let data = try? JSONEncoder().encode(report) {
            DispatchQueue.global(qos: .utility).async { try? data.write(to: url, options: .atomic) }
        }
    }

    private nonisolated static func commandLineDiagnosticsURL() -> URL? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--diagnostics-output"),
              arguments.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }
}
