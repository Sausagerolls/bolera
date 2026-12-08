#if os(iOS)
import ActivityKit
import BackgroundTasks
import Foundation
import UIKit

/// Live Activity for downloads: shared by the app (which starts and updates
/// it) and the widget extension (which draws it).
public struct DownloadActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// The track downloading now (or the last one finished).
        public var title: String
        /// Its artist.
        public var subtitle: String?
        /// Tracks finished in this batch.
        public var done: Int
        /// Tracks in this batch.
        public var total: Int
        /// The whole batch, 0…1.
        public var progress: Double
        public var paused: Bool
        public var finished: Bool

        public init(title: String, subtitle: String?, done: Int, total: Int,
                    progress: Double, paused: Bool, finished: Bool) {
            self.title = title; self.subtitle = subtitle; self.done = done; self.total = total
            self.progress = progress; self.paused = paused; self.finished = finished
        }
    }
    public init() {}
}

/// Shows download progress on the Lock Screen and in the Dynamic Island.
/// A Live Activity can only start while Bolera is open; it then follows the
/// batch until every track in it finishes. In the background it keeps
/// updating while Bolera is running (for example while music plays); when
/// iOS suspends Bolera the downloads carry on and the activity catches up
/// when Bolera is next woken.
@MainActor
public final class DownloadActivityController {
    public static let shared = DownloadActivityController()

    public static let enabledKey = "bolera.downloads.liveActivity"
    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            if !newValue { shared.endNow() }
        }
    }

    private var activity: Activity<DownloadActivityAttributes>?
    /// Tracks in the current batch (so finished ones still count).
    private var batch: Set<String> = []
    private var lastState: DownloadActivityAttributes.ContentState?
    private var lastPush = Date.distantPast
    private var lastTitle: (String, String?) = ("Downloads", nil)
    private var loop: Task<Void, Never>?
    /// The iOS 26 continued-processing task (typed loosely for iOS 18).
    private var continuedBox: AnyObject?

    /// iOS 26: ask iOS to keep Bolera running until the batch finishes.
    public static let keepRunningKey = "bolera.downloads.keepRunning"
    public static var keepRunning: Bool {
        get { UserDefaults.standard.object(forKey: keepRunningKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: keepRunningKey)
            if !newValue, #available(iOS 26.0, *) { shared.continued.end(success: false) }
        }
    }
    public static var canKeepRunning: Bool {
        if #available(iOS 26.0, *) { return true } else { return false }
    }

    @available(iOS 26.0, *)
    private var continued: DownloadContinuedTask {
        if let c = continuedBox as? DownloadContinuedTask { return c }
        let c = DownloadContinuedTask()
        continuedBox = c
        return c
    }

    private init() {}

    public func start() {
        guard loop == nil else { return }
        // Activities left from a previous run can't be followed reliably.
        for a in Activity<DownloadActivityAttributes>.activities {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Run a check now (the background session just woke the app).
    public func refresh() { tick() }

    private func tick() {
        let dl = DownloadManager.shared
        let pending = Set(dl.inProgress.keys)
        batch.formUnion(pending)
        // Drop tracks that were cancelled or deleted.
        batch = batch.filter { pending.contains($0) || dl.completed.contains($0) }

        if #available(iOS 26.0, *) { updateContinued(pending: pending) }

        guard let activity else {
            if pending.isEmpty { batch = []; return }
            guard Self.isEnabled, UIApplication.shared.applicationState == .active,
                  ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            let state = makeState()
            do {
                self.activity = try Activity.request(attributes: DownloadActivityAttributes(),
                                                     content: .init(state: state, staleDate: nil))
                lastState = state
                lastPush = Date()
            } catch {
                DebugLog.write("[LiveActivity] couldn't start: \(error.localizedDescription)")
            }
            return
        }

        if activity.activityState == .dismissed || activity.activityState == .ended {
            // Swiped away: don't bring it back until this batch is done.
            if pending.isEmpty { self.activity = nil; batch = [] }
            return
        }
        if batch.isEmpty { endNow(); return }

        let state = makeState()
        if state.finished {
            Task { await activity.end(.init(state: state, staleDate: nil),
                                      dismissalPolicy: .after(Date().addingTimeInterval(5 * 60))) }
            self.activity = nil
            batch = []
            lastState = nil
            return
        }
        // Small changes at most every few seconds; a new track or pause straight away.
        let big = state.title != lastState?.title || state.paused != lastState?.paused || state.done != lastState?.done
        guard state != lastState, big || Date().timeIntervalSince(lastPush) > 3 else { return }
        lastState = state
        lastPush = Date()
        Task { await activity.update(.init(state: state, staleDate: nil)) }
    }

    @available(iOS 26.0, *)
    private func updateContinued(pending: Set<String>) {
        let c = continued
        guard !batch.isEmpty else { c.end(success: true); return }
        let state = makeState()
        if !c.isActive, !state.finished, !pending.isEmpty, Self.keepRunning,
           UIApplication.shared.applicationState == .active {
            c.begin(state)
        }
        c.update(state)
    }

    func endNow() {
        guard let activity else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        self.activity = nil
        batch = []
        lastState = nil
    }

    private func makeState() -> DownloadActivityAttributes.ContentState {
        let dl = DownloadManager.shared
        let done = batch.filter { dl.completed.contains($0) }.count
        var partial = 0.0
        for id in batch where !dl.completed.contains(id) {
            partial += DownloadProgressState.shared.bytes[id]?.fraction ?? 0
        }
        let total = batch.count
        let remaining = total - done
        if let id = dl.activeDownloadIds.first, let item = dl.metadata[id] {
            lastTitle = (item.Name, item.primaryArtistName.isEmpty ? nil : item.primaryArtistName)
        }
        let paused = dl.pausedForStorage || OfflineMode.isOn
        return .init(title: lastTitle.0, subtitle: lastTitle.1, done: done, total: total,
                     progress: total > 0 ? min((Double(done) + partial) / Double(total), 1) : 0,
                     paused: paused, finished: remaining == 0)
    }
}

/// iOS 26 continued-processing task for a download batch. It keeps Bolera
/// running after the user leaves it, so progress, artwork and the Live
/// Activity stay up to date. iOS shows its own progress for the task, and
/// can stop it at any time (or the user can); the downloads themselves
/// carry on in the background session either way.
@available(iOS 26.0, *)
@MainActor
final class DownloadContinuedTask {
    static let prefix = "com.giantmushroom.bolera.downloads."
    private static let units: Int64 = 1000

    private var task: BGContinuedProcessingTask?
    private var submittedId: String?
    /// iOS refused or stopped the task: don't ask again until this batch ends.
    private var givenUp = false
    private var shownTitle: (String, String)?

    var isActive: Bool { submittedId != nil || givenUp }

    func begin(_ state: DownloadActivityAttributes.ContentState) {
        let id = Self.prefix + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let task = t as? BGContinuedProcessingTask, let self, self.submittedId == id else {
                    t.setTaskCompleted(success: false); return
                }
                self.attach(task)
            }
        }
        guard registered else {
            DebugLog.write("[ContinuedTask] couldn't register \(id)")
            givenUp = true
            return
        }
        let (title, subtitle) = Self.text(for: state)
        let req = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
        req.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(req)
            submittedId = id
            shownTitle = (title, subtitle)
            DebugLog.write("[ContinuedTask] submitted")
        } catch {
            DebugLog.write("[ContinuedTask] submit failed: \(error)")
            givenUp = true
        }
    }

    private func attach(_ t: BGContinuedProcessingTask) {
        task = t
        t.progress.totalUnitCount = Self.units
        t.expirationHandler = { [weak self] in
            Task { @MainActor in
                DebugLog.write("[ContinuedTask] expired")
                self?.task?.setTaskCompleted(success: false)
                self?.task = nil
                self?.givenUp = true
            }
        }
        DownloadActivityController.shared.refresh()
    }

    func update(_ state: DownloadActivityAttributes.ContentState) {
        guard let task else { return }
        if state.finished { end(success: true); return }
        task.progress.completedUnitCount = Int64(state.progress * Double(Self.units))
        let text = Self.text(for: state)
        if shownTitle?.0 != text.0 || shownTitle?.1 != text.1 {
            task.updateTitle(text.0, subtitle: text.1)
            shownTitle = text
        }
    }

    /// The batch finished or was cleared: stop the task and reset.
    func end(success: Bool) {
        if let task {
            task.progress.completedUnitCount = success ? Self.units : task.progress.completedUnitCount
            task.setTaskCompleted(success: success)
            DebugLog.write("[ContinuedTask] ended (success: \(success))")
        }
        task = nil
        submittedId = nil
        givenUp = false
        shownTitle = nil
    }

    private static func text(for s: DownloadActivityAttributes.ContentState) -> (String, String) {
        let title = s.paused ? "Downloads Paused" : "Downloading \(min(s.done + 1, s.total)) of \(s.total)"
        let subtitle = [s.title, s.subtitle].compactMap { $0 }.joined(separator: " · ")
        return (title, subtitle)
    }
}
#endif
