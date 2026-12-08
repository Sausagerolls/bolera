import SwiftUI
import BoleraCore

@main
struct BoleraMacApp: App {
    @StateObject private var auth = AuthManager.shared
    @StateObject private var player = AudioPlayer.shared
    @StateObject private var library = LibraryStore()
    @StateObject private var sleepTimer = SleepTimer.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var lastFm = LastFmService.shared
    @StateObject private var pro = ProEntitlementStore.shared
    @StateObject private var libVisibility = LibraryVisibilityStore.shared
    @StateObject private var ignoredTracks = IgnoredTracksStore.shared
    @StateObject private var daily = DailyPlaylistStore.shared
    @StateObject private var pinned = PinnedItemsStore.shared
    @StateObject private var nav = MacNavCoordinator()

    @State private var showPaywall = false
    @AppStorage(MacA11y.scaleKey) private var uiScale = 1.0
    @Environment(\.openWindow) private var openWindow

    init() {
        LegacyMigration.runIfNeeded()
        StreamQuality.prepare()
        AudioPlayer.shared.authManager = AuthManager.shared
        AudioPlayer.shared.configureAudioSession()
        // Resume last session's queue, paused (nothing streams until play).
        AudioPlayer.shared.restorePlaybackState()
        // Replay any favourites queued while offline (also retries on reconnect).
        FavoritesSync.shared.flushNow()
        // iPhone sharing (Pro): serve downloads while the app is open.
        ShareServer.shared.startAutomatically()
        // Download new releases by artists the user keeps up to date.
        ArtistWatchStore.shared.start()
    }

    var body: some Scene {
        WindowGroup("Bolera", id: "main") {
            RootView_Mac()
                .boleraColourVision()
                .frame(minWidth: nav.microPlayer ? 200 : 960,
                       minHeight: nav.microPlayer ? 200 : 600)
                .environmentObject(auth)
                .environmentObject(player)
                .environmentObject(library)
                .environmentObject(sleepTimer)
                .environmentObject(downloads)
                .environmentObject(lastFm)
                .environmentObject(pro)
                .environmentObject(libVisibility)
                .environmentObject(ignoredTracks)
                .environmentObject(daily)
                .environmentObject(pinned)
                .environmentObject(nav)
                .preferredColorScheme(.dark)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Bolera") { showPaywall = false /* placeholder */ }
            }
            CommandMenu("Playback") {
                Button("Play / Pause") { player.togglePlayPause() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("Next") { player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous") { player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Divider()
                Button("Shuffle") { player.toggleShuffle() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Cycle Repeat") { player.cycleRepeatMode() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
                Button("Volume Up") {
                    player.isMuted = false
                    player.volume = min(1, player.volume + 0.1)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                Button("Volume Down") { player.volume = max(0, player.volume - 0.1) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                Button(player.isMuted ? "Unmute" : "Mute") { player.isMuted.toggle() }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            // Interface size for the player controls (Settings > General >
            // Accessibility holds the same setting).
            CommandGroup(after: .toolbar) {
                Divider()
                // "=" is the unshifted +/= key, so ⌘ plus that key works
                // without Shift (the same key Safari's zoom listens for).
                Button("Make Controls Larger") { uiScale = MacA11y.step(uiScale, by: 1) }
                    .keyboardShortcut("=", modifiers: .command)
                    .disabled(uiScale >= MacA11y.scales.last! - 0.01)
                Button("Make Controls Smaller") { uiScale = MacA11y.step(uiScale, by: -1) }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(uiScale <= MacA11y.scales.first! + 0.01)
                Button("Default Control Size") { uiScale = 1.0 }
                    .keyboardShortcut("0", modifiers: .command)
            }
            CommandGroup(after: .windowArrangement) {
                Divider()
                Button("Open Now Playing") {
                    openWindow(id: "now-playing")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Open Equalizer") {
                    openWindow(id: "eq")
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsWindow_Mac()
                .boleraColourVision()
                .environmentObject(auth)
                .environmentObject(player)
                .environmentObject(pro)
                .environmentObject(libVisibility)
                .environmentObject(ignoredTracks)
                .environmentObject(lastFm)
        }

        WindowGroup("Equalizer", id: "eq") {
            EQWindow_Mac()
                .boleraColourVision()
                .environmentObject(pro)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 720, height: 480)
        .windowResizability(.contentMinSize)

        WindowGroup("Now Playing", id: "now-playing") {
            NowPlayingPane_Mac()
                .boleraColourVision()
                .frame(minWidth: 420, minHeight: 600)
                .environmentObject(auth)
                .environmentObject(player)
                .environmentObject(pro)
                .environmentObject(ignoredTracks)
                .environmentObject(daily)
                .environmentObject(pinned)
                .environmentObject(nav)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 540, height: 760)
        .windowResizability(.contentMinSize)

        MenuBarExtra("Bolera", systemImage: menuBarIcon) {
            MenuBarPlayer_Mac()
                .boleraColourVision()
                .environmentObject(player)
                .environmentObject(auth)
                .frame(width: 320)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarIcon: String {
        player.isPlaying ? "speaker.wave.2.fill" : "music.note"
    }
}

struct RootView_Mac: View {
    @EnvironmentObject var auth: AuthManager
    @ObservedObject private var connectivity = ConnectivityStore.shared
    @EnvironmentObject var lastFm: LastFmService
    @AppStorage("bolera.onboarding.lastfmSeen") private var lastFmOnboardingSeen = false
    @AppStorage("bolera.onboarding.prefetchDone") private var prefetchDone = false

    var body: some View {
        Group {
            if !auth.isAuthenticated {
                // Signed out but browsing downloads: the normal window in its
                // offline state, with a banner to go and sign in.
                if connectivity.downloadsOnly {
                    MainWindow_Mac()
                } else {
                    ServerConnectionView_Mac()
                }
            } else if !lastFmOnboardingSeen && !lastFm.isAuthenticated {
                LastFmOnboardingView_Mac { lastFmOnboardingSeen = true }
            } else if !prefetchDone {
                LibraryPrefetchView_Mac { prefetchDone = true }
            } else {
                MainWindow_Mac()
            }
        }
        .animation(.easeInOut, value: auth.isAuthenticated)
        .animation(.easeInOut, value: connectivity.downloadsOnly)
        .animation(.easeInOut, value: lastFmOnboardingSeen)
        .animation(.easeInOut, value: prefetchDone)
    }
}

/// macOS onboarding step: caches the whole library + artwork with a progress
/// bar so browsing is instant. Skippable; runs once (gated by an AppStorage
/// flag, reset on logout). Mirrors the iOS LibraryPrefetchView.
struct LibraryPrefetchView_Mac: View {
    @EnvironmentObject var auth: AuthManager
    @ObservedObject private var prefetcher = LibraryPrefetcher.shared
    let onFinish: () -> Void
    @State private var started = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.06, green: 0.06, blue: 0.10),
                                    Color(red: 0.18, green: 0.05, blue: 0.22)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 22) {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                Text("Preparing your library").font(.title.bold())
                Text(prefetcher.phase.isEmpty
                     ? "Caching artists, albums and artwork so browsing is instant — even offline."
                     : prefetcher.phase)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
                ProgressView(value: prefetcher.progress)
                    .tint(MacA11y.accent).frame(maxWidth: 360)
                Text("\(Int(prefetcher.progress * 100))%")
                    .font(.caption).foregroundStyle(.secondary)
                Button(prefetcher.progress >= 1 ? "Continue" : "Skip for now") { onFinish() }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            .padding(40)
        }
        .task {
            guard !started else { return }
            started = true
            guard let url = auth.serverURL else { onFinish(); return }
            await prefetcher.run(client: JellyfinClient(baseURL: url, auth: auth), auth: auth)
            onFinish()
        }
    }
}
