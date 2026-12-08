#if os(iOS)
import ActivityKit
import SwiftUI
import WidgetKit
import BoleraCore

/// Download progress on the Lock Screen and in the Dynamic Island.
struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            DownloadLockScreenView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.75))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: icon(s)).font(.title2).foregroundStyle(accent).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(percent(s)).font(.title3.monospacedDigit().weight(.semibold)).padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        Text(s.title).font(.headline).lineLimit(1)
                        if let sub = s.subtitle { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: s.progress).tint(accent)
                        HStack {
                            Text(status(s))
                            Spacer()
                            Text(count(s))
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: icon(s)).foregroundStyle(accent)
            } compactTrailing: {
                Text(percent(s)).font(.caption.monospacedDigit().weight(.semibold))
            } minimal: {
                ProgressView(value: s.progress) { Image(systemName: icon(s)).font(.system(size: 9)) }
                    .progressViewStyle(.circular).tint(accent)
            }
            .keylineTint(accent)
        }
    }
}

private struct DownloadLockScreenView: View {
    let state: DownloadActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon(state))
                .font(.title)
                .foregroundStyle(accent)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(state.finished ? "Downloads Finished" : state.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(percent(state)).font(.subheadline.monospacedDigit().weight(.semibold))
                }
                if !state.finished, let sub = state.subtitle {
                    Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                ProgressView(value: state.progress).tint(accent)
                HStack {
                    Text(status(state))
                    Spacer()
                    Text(count(state))
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .foregroundStyle(.white)
    }
}

/// Bolera purple.
private let accent = Color(red: 0.68, green: 0.36, blue: 0.95)

private func icon(_ s: DownloadActivityAttributes.ContentState) -> String {
    s.finished ? "checkmark.circle.fill" : s.paused ? "pause.circle.fill" : "arrow.down.circle.fill"
}

private func percent(_ s: DownloadActivityAttributes.ContentState) -> String {
    s.finished ? "Done" : "\(Int((s.progress * 100).rounded()))%"
}

private func status(_ s: DownloadActivityAttributes.ContentState) -> String {
    if s.finished { return "All downloaded" }
    if s.paused { return "Paused" }
    return "Downloading"
}

private func count(_ s: DownloadActivityAttributes.ContentState) -> String {
    "\(s.done) of \(s.total) track\(s.total == 1 ? "" : "s")"
}
#endif
