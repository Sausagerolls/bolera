import SwiftUI
import BoleraCore

struct MainTabView: View {
    @EnvironmentObject var auth: AuthManager
    @State private var showNowPlaying = false
    @ObservedObject private var connectivity = ConnectivityStore.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                Tab("Home", systemImage: "house.fill") {
                    NavigationStack {
                        HomeView()
                            .background(BoleraBackground())
                    }
                    .modifier(MiniPlayerScrollInset())
                }
                Tab("Library", systemImage: "music.note.list") {
                    NavigationStack {
                        LibraryView()
                            .background(BoleraBackground())
                    }
                    .modifier(MiniPlayerScrollInset())
                }
                Tab("Settings", systemImage: "gear") {
                    NavigationStack {
                        SettingsView()
                            .background(BoleraBackground())
                    }
                    .modifier(MiniPlayerScrollInset())
                }
                Tab("Search", systemImage: "magnifyingglass", role: .search) {
                    NavigationStack {
                        SearchView()
                            .background(BoleraBackground())
                    }
                    .modifier(MiniPlayerScrollInset())
                }
            }

            // Mini-player overlay isolated into its own view so the
            // AudioPlayer's 10×/sec time updates don't re-evaluate the
            // entire TabView body on every tick (caused scroll jitter).
            MiniPlayerOverlay(showNowPlaying: $showNowPlaying)

            // Small pill above the tab bar (and mini player) instead of a
            // full-width strip over the navigation bar's buttons. Hidden in
            // Offline Mode, which the user turned on themselves.
            if connectivity.downloadsOnly {
                OfflinePill(text: "Not Signed In · Tap to Sign In", icon: "person.crop.circle.badge.exclamationmark") {
                    AudioPlayer.shared.stop()
                    connectivity.setDownloadsOnly(false)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if connectivity.showsOfflineNotice {
                OfflinePill(text: "Offline · Tap to Reconnect", icon: "wifi.slash") {
                    ConnectivityStore.shared.forceReconnect()
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: connectivity.showsOfflineNotice)
        .animation(.easeInOut(duration: 0.25), value: connectivity.downloadsOnly)
        .onAppear {
            AudioPlayer.shared.authManager = auth
        }
        .fullScreenCover(isPresented: $showNowPlaying) {
            NowPlayingContent(collapse: { showNowPlaying = false })
        }
    }
}

/// Hosts the mini player conditional. Observes the narrow visibility
/// flag rather than the full `AudioPlayer`, so the body only re-runs
/// when playback starts or stops — not on every 0.1s tick. (When the
/// outer wrapper re-ran 10×/sec the SwiftUI diffing + ultraThinMaterial
/// recomposition stole main-thread time from the scroll handler in the
/// visible tab, producing jitter.)
private struct MiniPlayerOverlay: View {
    @EnvironmentObject var visibility: PlayerVisibilityState
    @Environment(\.horizontalSizeClass) private var hSize
    @Binding var showNowPlaying: Bool

    var body: some View {
        if visibility.isVisible {
            MiniPlayerView()
                .contentShape(Rectangle())
                .onTapGesture { showNowPlaying = true }
                .padding(.horizontal, 8)
                // Compact width (iPhone, iPad slide-over/narrow split) puts the
                // TabView's bar at the bottom, so lift the mini player clear of
                // it. Regular width (iPad full screen) moves the bar to the top,
                // leaving the bottom edge free — a 60pt lift there just floats
                // the player above an empty gap, so use a small margin instead.
                .padding(.bottom, hSize == .compact ? 60 : 8)
                // Pin to the tab bar, not the keyboard. Without this the overlay
                // rides the keyboard safe area: it jumps up whenever Search's
                // keyboard opens, and if the tab changes while the keyboard is
                // up the inset can be left behind, stranding the player
                // mid-screen on Home (keyboard height + 60pt up).
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Reserves bottom content margin equal to the mini player's height so
/// list/scroll content scrolls clear of it. Observes a narrow visibility
/// flag rather than the full `AudioPlayer` — without this distinction
/// the inset modifier re-evaluated every 0.1s on `currentTime` ticks,
/// causing list scrolling to stutter while music played.
private struct MiniPlayerScrollInset: ViewModifier {
    @EnvironmentObject var visibility: PlayerVisibilityState

    @ObservedObject private var connectivity = ConnectivityStore.shared

    func body(content: Content) -> some View {
        // Apply the inset unconditionally and vary only the VALUE. An
        // `if/else` here produces two structurally distinct view trees, so
        // when `isVisible` flips (first track starts) SwiftUI rebuilds the
        // wrapped NavigationStack from scratch and the nav path pops to root
        // — kicking the user out of any pushed detail view. A branchless
        // modifier keeps the stack's identity stable.
        let inset: CGFloat = (visibility.isVisible ? 80 : 0)
            + (connectivity.showsOfflineNotice || connectivity.downloadsOnly ? 44 : 0)
        content
            .contentMargins(.bottom, inset, for: .scrollContent)
            .contentMargins(.bottom, inset, for: .scrollIndicators)
    }
}

/// App-wide offline notice: a compact pill floating above the tab bar and
/// mini player, so it never covers navigation or toolbar buttons.
private struct OfflinePill: View {
    @EnvironmentObject var visibility: PlayerVisibilityState
    @Environment(\.horizontalSizeClass) private var hSize
    let text: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                Text(text).lineLimit(1)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.9), in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text.replacingOccurrences(of: " · ", with: ". "))
        // Clear of the tab bar, plus the mini player when it's showing.
        .padding(.bottom, (hSize == .compact ? 60 : 8) + (visibility.isVisible ? 76 : 0) + 8)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}
