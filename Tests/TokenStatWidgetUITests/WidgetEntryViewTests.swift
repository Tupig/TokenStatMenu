import AppKit
import SwiftUI
import Vision
import WidgetKit
import XCTest
import TokenStatWidgetShared
@testable import TokenStatWidgetUI

@MainActor
final class WidgetEntryViewTests: XCTestCase {
    func testTimelineProviderReadsOnceAndProjectsExpiryBoundaries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: .init(remainingPercent: 50, resetsAt: now.addingTimeInterval(60)),
            sevenDay: .init(remainingPercent: 70, resetsAt: now.addingTimeInterval(600)),
            monthly: nil, local: nil)
        var reads = 0
        let provider = WidgetProvider(now: { now }, available: { true }, read: { reads += 1; return snapshot })
        let timeline = provider.timeline()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(timeline.policy, .after(now.addingTimeInterval(300)))
        let reset = now.addingTimeInterval(60)
        let validUntil = now.addingTimeInterval(120)
        let firstExpired = validUntil.addingTimeInterval(0.001)
        XCTAssertEqual(timeline.entries.map(\.date), [now, reset, firstExpired, now.addingTimeInterval(600)])
        guard timeline.entries.count == 4 else { return }
        XCTAssertNil(timeline.entries[1].snapshot?.currentWindow(snapshot.fiveHour, field: .fiveHour, at: reset))
        XCTAssertNotNil(timeline.entries[1].snapshot?.currentWindow(snapshot.sevenDay, field: .sevenDay, at: reset))
        XCTAssertNotNil(timeline.entries[2].snapshot?.currentWindow(snapshot.sevenDay, field: .sevenDay, at: validUntil))
        XCTAssertNil(timeline.entries[2].snapshot?.currentWindow(snapshot.sevenDay, field: .sevenDay, at: timeline.entries[2].date))
    }

    func testVEXP3TimelineAndRenderedExpiryUseTheCurrentVoucherProjection() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = now.addingTimeInterval(60)
        let quotaReset = now.addingTimeInterval(90)
        let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: .init(remainingPercent: 70, resetsAt: quotaReset),
            monthly: nil, local: nil, resetVoucherCount: 3, resetVoucherExpiresAt: expiry)
        let provider = WidgetProvider(now: { now }, available: { true }, read: { snapshot })
        let timeline = provider.timeline()
        XCTAssertEqual(timeline.entries.map(\.date), [now, expiry, quotaReset, now.addingTimeInterval(120.001)],
                       "voucher expiry is independent from a later quota reset")
        guard timeline.entries.count >= 2 else { return }
        let before = timeline.entries[0].snapshot
        let atExpiry = timeline.entries[1].snapshot
        XCTAssertEqual(before?.currentResetVoucherCount(at: now), 3)
        XCTAssertEqual(before?.currentResetVoucherExpiresAt(at: now), expiry)
        XCTAssertNil(atExpiry?.currentResetVoucherCount(at: expiry))
        XCTAssertNil(atExpiry?.currentResetVoucherExpiresAt(at: expiry))
        XCTAssertNotNil(atExpiry?.currentWindow(atExpiry?.sevenDay, field: .sevenDay, at: expiry),
                        "only the voucher state expires")

        let equalResetSnapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: .init(remainingPercent: 70, resetsAt: expiry),
            monthly: nil, local: nil, resetVoucherCount: 3, resetVoucherExpiresAt: expiry)
        let equalResetTimeline = WidgetProvider(now: { now }, available: { true }, read: { equalResetSnapshot }).timeline()
        XCTAssertEqual(equalResetTimeline.entries.map(\.date), [now, expiry, now.addingTimeInterval(120.001)],
                       "equal voucher and quota boundaries use one exact deduplicated timeline entry")
        guard equalResetTimeline.entries.count >= 2 else { return }
        let atEqualBoundary = equalResetTimeline.entries[1].snapshot
        XCTAssertNil(atEqualBoundary?.currentResetVoucherCount(at: expiry))
        XCTAssertNil(atEqualBoundary?.currentWindow(atEqualBoundary?.sevenDay, field: .sevenDay, at: expiry))

        let originalTimeZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        defer { NSTimeZone.default = originalTimeZone }
        for dark in [false, true] {
            let live = try await render(.init(date: now, snapshot: snapshot, channelAvailable: true),
                                        dark: dark, wallClock: { now })
            XCTAssertTrue(live.text.contains("3张"), live.text)
            // `render` removes OCR spaces before assertions, so preserve the
            // formatted date components while matching that normalized output.
            XCTAssertTrue(live.text.contains("重置01-1516:01"), live.text)
            XCTAssertTrue(live.text.contains("到期01-1516:01"), live.text)
            let expired = try await render(.init(date: expiry, snapshot: snapshot, channelAvailable: true),
                                           dark: dark, needsUnknown: true, wallClock: { expiry })
            XCTAssertFalse(expired.text.contains("3张"), expired.text)
            XCTAssertTrue(expired.labels.contains("未知"), expired.text)
            XCTAssertTrue(expired.text.contains("70.00%"), expired.text)
        }
    }

    func testTimelineProviderPreservesUnavailableAndInvalidReadStates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var reads = 0
        let provider = WidgetProvider(now: { now }, available: { false }, read: {
            reads += 1; throw WidgetSnapshotStore.StoreError.unavailable
        })
        let timeline = provider.timeline()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(timeline.entries.count, 1)
        XCTAssertEqual(timeline.entries[0].date, now)
        XCTAssertNil(timeline.entries[0].snapshot)
        XCTAssertFalse(timeline.entries[0].channelAvailable)
    }

    func testTimelineProviderDoesNotCacheSnapshotAcrossRefreshes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var current: WidgetQuotaSnapshot? = WidgetQuotaSnapshot(
            writtenAt: now, observedAt: now, validUntil: now.addingTimeInterval(120),
            hubSource: .direct, hubState: .ready, fiveHour: nil, sevenDay: nil,
            monthly: nil, local: nil)
        var channel = true
        let provider = WidgetProvider(now: { now }, available: { channel }, read: { current })
        XCTAssertNotNil(provider.timeline().entries[0].snapshot)
        current = nil; channel = false
        let removed = provider.timeline().entries[0]
        XCTAssertNil(removed.snapshot)
        XCTAssertFalse(removed.channelAvailable)
    }

    func testTimelineProviderProjectsClockRollbackUntilFreshSnapshotArrives() {
        let initialTime = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = initialTime
        func snapshot(writtenAt: Date, percent: Double) -> WidgetQuotaSnapshot {
            WidgetQuotaSnapshot(writtenAt: writtenAt, observedAt: writtenAt,
                validUntil: writtenAt.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
                fiveHour: nil, sevenDay: .init(remainingPercent: percent, resetsAt: nil),
                monthly: nil, local: nil)
        }
        var current = snapshot(writtenAt: clock, percent: 75)
        let provider = WidgetProvider(now: { clock }, available: { true }, read: { current })
        func presentedPercent(in timeline: WidgetEntry) -> Double? {
            timeline.snapshot?.currentWindow(timeline.snapshot?.sevenDay, field: .sevenDay,
                at: timeline.date)?.remainingPercent
        }

        XCTAssertEqual(presentedPercent(in: provider.timeline().entries[0]), 75)
        clock = initialTime.addingTimeInterval(-3600)
        XCTAssertNil(presentedPercent(in: provider.timeline().entries[0]))
        current = snapshot(writtenAt: clock, percent: 42)
        XCTAssertEqual(presentedPercent(in: provider.timeline().entries[0]), 42)
    }

    func testActualWidgetRendersSchemaV2UnlimitedAndExceededStates() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = #"""
        {"schemaVersion":2,"writtenAtMs":1800000000000,"observedAtMs":1800000000000,
         "validUntilMs":1800000120000,"hubSource":"direct","hubState":"ready",
         "fiveHour":null,
         "sevenDay":{"remainingPercent":0,"resetsAtMs":1800007200000,
                      "usedAmount":120,"limitAmount":100,"sourceSymbol":"🪙"},
         "monthly":null,"local":null,"resetVoucherCount":0,
         "states":{"fiveHour":{"kind":"unlimited","resetsAtMs":1800003600000},
                   "sevenDay":{"kind":"exceeded","resetsAtMs":1800007200000},
                   "monthly":{"kind":"exceeded","resetsAtMs":null}}}
        """#
        let snapshot = try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now)
        for dark in [false, true] {
            let rendered = try await render(
                WidgetEntry(date: now, snapshot: snapshot, channelAvailable: true), dark: dark, wallClock: { now })
            XCTAssertTrue(rendered.labels.contains("不限额"), rendered.labels)
            XCTAssertTrue(rendered.labels.contains("5小时"), rendered.text)
            XCTAssertTrue(rendered.labels.contains("已超限"), rendered.labels)
            XCTAssertTrue(rendered.text.contains("120"), rendered.text)
            XCTAssertTrue(rendered.text.contains("0张"), rendered.text)
        }
    }

    func testActualWidgetRendersCurrentUnknownExpiredResetAndUnavailableStates() async throws {
        // 渲染夹具显式冻结墙钟；评估日期仍保留计划条目边界。
        let now = Date().addingTimeInterval(3600)
        func snapshot(observed: Date, reset: Date, sevenReset: Date? = nil,
                      state: WidgetQuotaSnapshot.HubState = .ready) -> WidgetQuotaSnapshot {
            WidgetQuotaSnapshot(writtenAt: observed, observedAt: observed,
                validUntil: observed.addingTimeInterval(120), hubSource: .direct, hubState: state,
                fiveHour: .init(remainingPercent: 87.66, resetsAt: reset, limitAmount: 500, sourceSymbol: "$"),
                sevenDay: .init(remainingPercent: 43.22, resetsAt: sevenReset ?? now.addingTimeInterval(600), limitAmount: 2000, sourceSymbol: "$"),
                monthly: .init(usedAmount: 1234.56, limitAmount: nil, sourceSymbol: "$"),
                local: nil, resetVoucherCount: 3)
        }
        let current = snapshot(observed: now, reset: now.addingTimeInterval(600))
        let expired = snapshot(observed: now.addingTimeInterval(-121), reset: now.addingTimeInterval(600))
        let reset = snapshot(observed: now, reset: now.addingTimeInterval(-1))
        func assertLabels(_ result: RenderResult) {
            for label in ["7天", "月度用量"] {
                XCTAssertTrue(result.labels.contains(label), "top-1: \(result.text)\n候选: \(result.labels)")
            }
            XCTAssertTrue(result.hasExactVoucherLabel,
                "券标签须有产品 Text 精确文案及图像证据；top-1: \(result.text)")
        }
        func assertNoOldValues(_ result: RenderResult) {
            let text = result.text
            for old in ["87.66", "43.22", "1,234.56", "3张"] { XCTAssertFalse(text.contains(old), text) }
        }
        for dark in [false, true] {
            let live = try await render(.init(date: now, snapshot: current, channelAvailable: true), dark: dark, wallClock: { now })
            assertLabels(live)
            XCTAssertTrue(live.labels.contains("5小时"), live.text)
            XCTAssertTrue(live.text.contains("87.66%"), live.text)
            XCTAssertTrue(live.text.contains("43.22%"), live.text)
            XCTAssertTrue(live.text.contains("1,234.56"), live.text)
            XCTAssertTrue(live.text.contains("3张"), live.text)
            let stale = try await render(.init(date: now, snapshot: expired, channelAvailable: true), dark: dark, needsUnknown: true, wallClock: { now })
            XCTAssertTrue(stale.labels.contains("未知"), stale.text)
            assertLabels(stale)
            XCTAssertFalse(stale.labels.contains("5小时"), stale.text)
            assertNoOldValues(stale)
            let resetText = try await render(.init(date: now, snapshot: reset, channelAvailable: true), dark: dark, wallClock: { now })
            XCTAssertFalse(resetText.text.contains("87.66"), resetText.text)
            XCTAssertTrue(resetText.text.contains("43.22%"), resetText.text)
            assertLabels(resetText)
            XCTAssertFalse(resetText.labels.contains("5小时"), resetText.text)
            XCTAssertTrue(resetText.text.contains("1,234.56") && resetText.text.contains("3张"), resetText.text)
            let sevenExpired = snapshot(observed: now, reset: now.addingTimeInterval(600), sevenReset: now.addingTimeInterval(-1))
            let reverse = try await render(.init(date: now, snapshot: sevenExpired, channelAvailable: true), dark: dark, needsUnknown: true, wallClock: { now })
            assertLabels(reverse)
            XCTAssertTrue(reverse.labels.contains("5小时"), reverse.text)
            XCTAssertTrue(reverse.text.contains("87.66%") && reverse.labels.contains("未知"), reverse.text)
            XCTAssertFalse(reverse.text.contains("43.22"), reverse.text)
            XCTAssertTrue(reverse.text.contains("1,234.56") && reverse.text.contains("3张"), reverse.text)
            for vouchers: Int? in [nil, 0] {
                let partial = WidgetQuotaSnapshot(writtenAt: now, observedAt: now, validUntil: now.addingTimeInterval(120),
                    hubSource: .direct, hubState: .ready, fiveHour: nil, sevenDay: current.sevenDay,
                    monthly: nil, local: nil, resetVoucherCount: vouchers)
                let text = try await render(.init(date: now, snapshot: partial, channelAvailable: true), dark: dark, needsUnknown: true, wallClock: { now })
                assertLabels(text)
                XCTAssertFalse(text.labels.contains("5小时"), text.text)
                XCTAssertTrue(text.text.contains("43.22%") && text.labels.contains("未知"), text.text)
                XCTAssertFalse(text.text.contains("87.66") || text.text.contains("1,234.56") || text.text.contains("3张"), text.text)
                XCTAssertEqual(text.text.contains("0张"), vouchers == 0, text.text)
            }
            for invalid in [
                snapshot(observed: now, reset: now.addingTimeInterval(600), state: .unavailable),
                snapshot(observed: now.addingTimeInterval(60), reset: now.addingTimeInterval(600)),
            ] {
                let text = try await render(.init(date: now, snapshot: invalid, channelAvailable: true), dark: dark, needsUnknown: true, wallClock: { now })
                XCTAssertTrue(text.labels.contains("未知"), text.text)
                assertLabels(text)
                assertNoOldValues(text)
            }
            let empty = try await render(.init(date: now, snapshot: nil, channelAvailable: true), dark: dark, wallClock: { now })
            XCTAssertTrue(empty.labels.contains("尚未获取数据"), empty.text)
            let unavailable = try await render(.init(date: now, snapshot: current, channelAvailable: false), dark: dark, wallClock: { now })
            XCTAssertTrue(unavailable.labels.contains("共享通道不可用"), unavailable.text)
            assertNoOldValues(unavailable)
        }
    }

    func testActualWidgetHidesRetainedEntryWrittenAfterWallClock() async throws {
        let written = Date().addingTimeInterval(3600)
        let snapshot = WidgetQuotaSnapshot(writtenAt: written, observedAt: written,
            validUntil: written.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: .init(remainingPercent: 87.66, resetsAt: nil),
            sevenDay: .init(remainingPercent: 43.22, resetsAt: nil),
            monthly: nil, local: nil, resetVoucherCount: 3)
        let entry = WidgetEntry(date: written, snapshot: snapshot, channelAvailable: true)

        let result = try await render(entry, dark: false, needsUnknown: true)
        XCTAssertTrue(result.labels.contains("未知"), result.text)
        XCTAssertFalse(result.labels.contains("5小时"), result.text)
        XCTAssertFalse(result.text.contains("87.66"), result.text)
        XCTAssertFalse(result.text.contains("43.22"), result.text)
        XCTAssertFalse(result.text.contains("3张"), result.text)
    }

    func testEvaluationDateUsesWallClockBeforeFutureSnapshotAndKeepsPlannedBoundariesAfterward() {
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = WidgetQuotaSnapshot(writtenAt: written, observedAt: written,
            validUntil: written.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: nil, monthly: nil, local: nil)

        XCTAssertEqual(WidgetEntryView.evaluationDate(entryDate: written.addingTimeInterval(60), snapshot: snapshot,
                                                      wallClock: written.addingTimeInterval(-1)), written.addingTimeInterval(-1),
                       "clock rollback must remain before writtenAt so shared freshness hides the future snapshot")
        XCTAssertEqual(WidgetEntryView.evaluationDate(entryDate: written.addingTimeInterval(-1), snapshot: snapshot,
                                                      wallClock: written), written,
                       "writtenAt equality is a valid current observation")
        XCTAssertEqual(WidgetEntryView.evaluationDate(entryDate: written.addingTimeInterval(20), snapshot: snapshot,
                                                      wallClock: written.addingTimeInterval(40)), written.addingTimeInterval(40),
                       "late rendering advances freshness to the real wall clock")
        XCTAssertEqual(WidgetEntryView.evaluationDate(entryDate: written.addingTimeInterval(90), snapshot: snapshot,
                                                      wallClock: written.addingTimeInterval(40)), written.addingTimeInterval(90),
                       "a scheduled entry retains its reset or expiry boundary")
    }

    private struct RenderResult {
        let text: String
        let labels: String
        let voucherTitle: Text

        var hasExactVoucherLabel: Bool {
            // Vision 在部分 macOS 上把券稳定识别为劵。仅在同一实际视图
            // 使用精确的“重置券”Text 时接受这一处图像歧义，不替换整图文本。
            voucherTitle == Text("重置券") &&
                (labels.contains("重置券") || labels.contains("重置劵"))
        }
    }

    func testVoucherOracleRejectsWrongOrEmptyProductTextAndMissingOCR() {
        XCTAssertTrue(RenderResult(text: "", labels: "重置劵", voucherTitle: Text("重置券")).hasExactVoucherLabel)
        XCTAssertFalse(RenderResult(text: "", labels: "重置劵", voucherTitle: Text("重置劵")).hasExactVoucherLabel)
        XCTAssertFalse(RenderResult(text: "", labels: "重置券", voucherTitle: Text("")).hasExactVoucherLabel)
        XCTAssertFalse(RenderResult(text: "", labels: "", voucherTitle: Text("重置券")).hasExactVoucherLabel)
    }

    /// 补救只处理真实 OCR 结果；满足全部标签后不再重复识别。
    private func enrichLabels(_ initial: [String], required: [[String]],
                              attempts: [() throws -> [String]]) throws -> [String] {
        var result = initial
        func complete() -> Bool {
            let text = result.joined(separator: "\n").replacingOccurrences(of: " ", with: "")
            return required.allSatisfy { variants in variants.contains { text.contains($0) } }
        }
        for attempt in attempts {
            if complete() { break }
            result += try attempt()
        }
        return result
    }

    func testLabelRescueIsLazyStopsWhenCompleteAndNeverInventsMissingEvidence() throws {
        var calls = 0
        let required = [["月度用量"], ["重置券", "重置劵"]]
        let alreadyComplete = try enrichLabels(["月度用量", "重置劵"], required: required,
            attempts: [{ calls += 1; return ["不应执行"] }])
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(alreadyComplete, ["月度用量", "重置劵"])
        let rescued = try enrichLabels(["月慶用量"], required: required, attempts: [
            { calls += 1; return ["月度用量"] },
            { calls += 1; return ["重置券"] },
            { calls += 100; return [] },
        ])
        XCTAssertEqual(calls, 2, "全部补齐后不能执行剩余补救")
        XCTAssertTrue(rescued.contains("月度用量") && rescued.contains("重置券"))
        calls = 0
        let missing = try enrichLabels([], required: required, attempts: [
            { calls += 1; return [] }, { calls += 1; return ["月慶用量"] },
        ])
        XCTAssertEqual(calls, 2, "缺失时必须跑完现有补救链")
        XCTAssertFalse(missing.contains("月度用量") || missing.contains("重置券"))
        enum RescueError: Error, Equatable { case failed }
        calls = 0
        XCTAssertThrowsError(try enrichLabels([], required: required, attempts: [
            { throw RescueError.failed }, { calls += 1; return ["不应执行"] },
        ])) { XCTAssertEqual($0 as? RescueError, .failed) }
        XCTAssertEqual(calls, 0, "失败必须立即传播，不能继续补救或假通过")
    }

    private func render(_ entry: WidgetEntry, dark: Bool, needsUnknown: Bool = false,
                        wallClock: (() -> Date)? = nil) async throws -> RenderResult {
        let bounds = NSRect(x: 0, y: 0, width: 164, height: 164)
        let productView = wallClock.map { WidgetEntryView(entry: entry, wallClock: $0) }
            ?? WidgetEntryView(entry: entry)
        let view = productView
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: bounds.width, height: bounds.height)
            .background(dark ? Color.black : Color.white)
        let host = NSHostingView(rootView: view)
        host.frame = bounds
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: 984, pixelsHigh: 984, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = bounds.size
        host.cacheDisplay(in: bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        let image = try XCTUnwrap(bitmap.cgImage)
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let observations = request.results ?? []
        let text = observations.compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n").replacingOccurrences(of: " ", with: "")
        // 数值与旧值泄露仍核对关闭纠正的整图 top-1。中文标签另核对
        // 原始候选和启用系统纠正的真实行区域；不注入预期词，不能据此
        // 宣称每个中文字形正确，也不代替原生辅助功能检查。
        let initialLabels = observations.flatMap { $0.topCandidates(10) }.map(\.string)
        // required 仅控制补救何时停止，不传入 Vision，也不补写识别结果。
        var required: [[String]]
        if !entry.channelAvailable { required = [["共享通道不可用"]] }
        else if entry.snapshot == nil { required = [["尚未获取数据"]] }
        else { required = [["7天"], ["月度用量"], ["重置券", "重置劵"]] }
        if needsUnknown { required.append(["未知"]) }
        var attempts: [() throws -> [String]] = []
        for observation in observations {
            let recognized = observation.topCandidates(1).first?.string ?? ""
            guard recognized.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { continue }
            let box = observation.boundingBox
            let region = CGRect(x: box.minX * CGFloat(image.width) - 12,
                y: (1 - box.maxY) * CGFloat(image.height) - 12,
                width: box.width * CGFloat(image.width) + 24,
                height: box.height * CGFloat(image.height) + 24)
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
            guard let crop = image.cropping(to: region) else { continue }
            // 不同 macOS Vision 对 6× 小字的字形分割不同。用原始行和
            // 降采样行各取系统识别结果，不注入预期词，也不替换错字。
            for scale: CGFloat in [1, 0.5] {
                attempts.append {
                    let context = try XCTUnwrap(CGContext(data: nil,
                        width: max(1, Int(CGFloat(crop.width) * scale)),
                        height: max(1, Int(CGFloat(crop.height) * scale)),
                        bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.interpolationQuality = .high
                    context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
                    let lineImage = try XCTUnwrap(context.makeImage())
                    let lineRequest = VNRecognizeTextRequest()
                    lineRequest.recognitionLevel = .accurate
                    lineRequest.recognitionLanguages = ["zh-Hans", "en-US"]
                    lineRequest.usesLanguageCorrection = true
                    try VNImageRequestHandler(cgImage: lineImage, options: [:]).perform([lineRequest])
                    return (lineRequest.results ?? []).flatMap { $0.topCandidates(10) }.map(\.string)
                }
            }
        }
        let labels = try enrichLabels(initialLabels, required: required, attempts: attempts)
        return RenderResult(text: text, labels: labels.joined(separator: "\n").replacingOccurrences(of: " ", with: ""),
                            voucherTitle: productView.voucherTitle)
    }
}
