import WidgetKit
import SwiftUI

struct RelayEntry: TimelineEntry {
    let date: Date
    let snapshot: RelayWidgetSnapshot
}

struct RelayProvider: TimelineProvider {
    func placeholder(in context: Context) -> RelayEntry {
        RelayEntry(
            date: Date(),
            snapshot: RelayWidgetSnapshot(
                batteryPct: 84,
                liveHeartRate: 62,
                lastSyncAt: Date(),
                nextWakeLabel: "6:00–6:30 AM",
                updatedAt: Date()
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (RelayEntry) -> Void) {
        completion(RelayEntry(date: Date(), snapshot: SharedWidgetStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RelayEntry>) -> Void) {
        let entry = RelayEntry(date: Date(), snapshot: SharedWidgetStore.load())
        let refresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(refresh)))
    }
}

struct RelayWidgetEntryView: View {
    @Environment(\.widgetFamily) var family
    var entry: RelayEntry

    private var emerald: Color { Color(red: 74 / 255, green: 222 / 255, blue: 128 / 255) }
    private var warnAmber: Color { Color(red: 242 / 255, green: 155 / 255, blue: 84 / 255) }
    private var inkPrimary: Color { Color(red: 243 / 255, green: 242 / 255, blue: 238 / 255) }

    private var batteryColor: Color {
        guard let pct = entry.snapshot.batteryPct else { return .secondary }
        return pct <= 20 ? warnAmber : emerald
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            circularLockScreen
        case .accessoryRectangular:
            rectangularLockScreen
        default:
            smallHomeScreen
        }
    }

    // MARK: - Lock Screen Circular (Battery Gauge)

    private var circularLockScreen: some View {
        let pct = Double(entry.snapshot.batteryPct ?? 0) / 100.0
        return Gauge(value: pct) {
            Text("Strap")
        } currentValueLabel: {
            Text(entry.snapshot.batteryPct.map { "\($0)%" } ?? "—")
                .font(.system(.caption, design: .rounded).weight(.semibold).monospacedDigit())
        }
        .gaugeStyle(.accessoryCircular)
        .containerBackground(.clear, for: .widget)
    }

    // MARK: - Lock Screen Rectangular

    private var rectangularLockScreen: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("RelaySync")
                    .font(.caption2.weight(.semibold))
                Spacer()
                Text(entry.snapshot.batteryPct.map { "\($0)%" } ?? "—")
                    .font(.caption2.weight(.bold).monospacedDigit())
            }
            HStack(spacing: 8) {
                if let hr = entry.snapshot.liveHeartRate {
                    Text("\(hr) bpm")
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
                if let sync = entry.snapshot.lastSyncAt {
                    Text(sync, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("Waiting for sync")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .containerBackground(.clear, for: .widget)
    }

    // MARK: - Home Screen Small (Dark Obsidian Card)

    private var smallHomeScreen: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("STRAP")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.1)
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Circle()
                    .fill(batteryColor)
                    .frame(width: 7, height: 7)
            }

            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(entry.snapshot.batteryPct.map { "\($0)" } ?? "—")
                    .font(.system(size: 36, weight: .light, design: .default).monospacedDigit())
                    .foregroundStyle(inkPrimary)
                Text("%")
                    .font(.system(size: 16, weight: .medium, design: .default))
                    .foregroundStyle(batteryColor)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 2) {
                if let hr = entry.snapshot.liveHeartRate {
                    Text("\(hr) bpm")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                }
                if let sync = entry.snapshot.lastSyncAt {
                    Text("Synced \(sync.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                } else {
                    Text("Waiting for strap")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
        }
        .padding(14)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [
                    Color(red: 21 / 255, green: 21 / 255, blue: 27 / 255),
                    Color(red: 7 / 255, green: 7 / 255, blue: 9 / 255)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

@main
struct RelaySyncWidget: Widget {
    let kind = "RelaySyncWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: RelayProvider()) { entry in
            RelayWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Strap Battery & Sync")
        .description("View your strap battery, live heart rate, and last Apple Health sync at a glance.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .systemSmall])
    }
}
