import SwiftUI
import WidgetKit
#if SWIFT_PACKAGE
import TokenStatWidgetShared
#endif

/// 读取应用最近发布的 App Group 快照，不访问网络或偏好设置。
struct WidgetProvider: TimelineProvider {
    private let now: () -> Date
    private let available: () -> Bool
    private let read: () throws -> WidgetQuotaSnapshot?

    init(now: @escaping () -> Date = { .now },
         available: @escaping () -> Bool = { WidgetSnapshotStore.isAvailable() },
         read: @escaping () throws -> WidgetQuotaSnapshot? = { try WidgetSnapshotStore.read() }) {
        self.now = now
        self.available = available
        self.read = read
    }

    func placeholder(in context: Context) -> WidgetEntry {
        WidgetEntry(date: .now, snapshot: nil, channelAvailable: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (WidgetEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WidgetEntry>) -> Void) {
        completion(timeline())
    }

    /// WidgetKit 与离线测试共用的时间线。
    func timeline() -> Timeline<WidgetEntry> {
        let entry = currentEntry()
        // 到期条目只做失效投影；不把旧快照重新当成当前数据。
        let boundaries = entry.snapshot?.timelineDates(after: entry.date) ?? []
        let entries = [entry] + boundaries.map {
            WidgetEntry(date: $0, snapshot: entry.snapshot, channelAvailable: entry.channelAvailable)
        }
        return Timeline(entries: entries, policy: .after(entry.date.addingTimeInterval(300)))
    }

    private func currentEntry() -> WidgetEntry {
        let channelAvailable = available()
        let snapshot = (try? read()) ?? nil
        return WidgetEntry(date: now(), snapshot: snapshot, channelAvailable: channelAvailable)
    }
}

struct TokenStatWidget: Widget {
    let kind = "TokenStatMenuWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WidgetProvider()) { entry in
            if #available(macOS 14.0, *) {
                WidgetEntryView(entry: entry)
                    .containerBackground(.background, for: .widget)
            } else {
                WidgetEntryView(entry: entry)
                    .padding()
            }
        }
        .configurationDisplayName("Token 与额度")
        .description("显示 5 小时限额、7 天限额、月度用量与可用重置券。未获取到的值显示为未知。")
        .supportedFamilies([.systemSmall])
    }
}

#if !SWIFT_PACKAGE
@main
#endif
struct TokenStatWidgetBundle: WidgetBundle {
    var body: some Widget { TokenStatWidget() }
}
