import Foundation
import UIKit
import UserNotifications

struct ScheduleSettings: Codable, Equatable {
    var armed = false
    var startAt = Date().addingTimeInterval(30 * 60)
    var record = true
    var stream = false
    /// Turn the cameras off and black out the screen until warm-up (saves battery and heat).
    var standby = true
    /// Cameras come back on this long before the start, so focus and exposure settle.
    var warmUpMinutes: Double = 3
    /// Stop recording/streaming automatically after this many hours (0 = never).
    var stopAfterHours: Double = 0
    /// The game's title on YouTube (when signed in with Google).
    var title = ""
    /// The YouTube broadcast for this start, if any: one made in YouTube Studio, or one the app created.
    var broadcastID: String?
    /// The app created `broadcastID`: cancelling deletes it. One made in YouTube Studio is never deleted.
    var ownsBroadcast = false

    init() {}

    /// Tolerant decoding, so a new field doesn't drop an armed schedule.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        let d = ScheduleSettings()
        armed = value(.armed, d.armed)
        startAt = value(.startAt, d.startAt)
        record = value(.record, d.record)
        stream = value(.stream, d.stream)
        standby = value(.standby, d.standby)
        warmUpMinutes = value(.warmUpMinutes, d.warmUpMinutes)
        stopAfterHours = value(.stopAfterHours, d.stopAfterHours)
        title = value(.title, d.title)
        broadcastID = (try? c.decodeIfPresent(String.self, forKey: .broadcastID)) ?? nil
        ownsBroadcast = value(.ownsBroadcast, d.ownsBroadcast)
    }
}

/// Starts recording and/or streaming at a set time.
///
/// iOS only allows the camera while the app is on screen, so the phone waits on the tripod
/// with the app open: in standby (cameras off, screen black and dim) until a few minutes before
/// the start, then cameras on, then at the start time recording/streaming begin.
/// If the app isn't open at that moment (phone got locked), a notification asks you to open it;
/// it then starts right away if you're less than 15 minutes late.
final class GameScheduler: ObservableObject {
    enum Phase: Equatable {
        case idle
        case standby      // waiting, cameras off
        case warmingUp    // cameras on, waiting for the start time
        case running      // started; auto-stop pending (if set)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var autoStopAt: Date?

    private weak var model: AppModel?
    private var wokenEarly = false
    private var savedBrightness: CGFloat?
    private static let missedWindow: TimeInterval = 15 * 60
    private static let notificationIDs = ["baseballcam.warmup", "baseballcam.start"]

    init(model: AppModel) {
        self.model = model
    }

    var settings: ScheduleSettings { model?.settings.schedule ?? ScheduleSettings() }

    // MARK: - Arming

    /// A problem that stops this schedule from being armed, or nil.
    func check(_ schedule: ScheduleSettings) -> String? {
        guard let model else { return nil }
        guard schedule.record || schedule.stream else { return "Choose record, stream or both." }
        guard schedule.startAt > Date().addingTimeInterval(10) else { return "Pick a time in the future." }
        if schedule.stream && model.settings.stream.streamKey.isEmpty && !model.youtube.isSignedIn {
            return "Sign in with Google or add a stream key in Settings › YouTube live first."
        }
        return nil
    }

    /// Returns a problem to show the user, or nil when armed.
    /// A YouTube broadcast in `schedule.broadcastID` is the caller's; one this replaces is deleted.
    func arm(_ schedule: ScheduleSettings) -> String? {
        guard let model else { return nil }
        if let problem = check(schedule) { return problem }
        let previous = model.settings.schedule
        if let old = previous.broadcastID, old != schedule.broadcastID, previous.ownsBroadcast {
            Task { await model.youtube.delete(old) }
        }

        var s = schedule
        s.armed = true
        if s.stream { s.record = true } // a stream is always recorded too
        model.settings.schedule = s
        wokenEarly = false
        scheduleNotifications(s)
        UIApplication.shared.isIdleTimerDisabled = true // the phone must not auto-lock while waiting
        tick()
        return nil
    }

    func cancel() {
        if let s = model?.settings.schedule, let id = s.broadcastID, s.ownsBroadcast, let youtube = model?.youtube {
            Task { await youtube.delete(id) }
        }
        model?.settings.schedule.broadcastID = nil
        model?.settings.schedule.armed = false
        autoStopAt = nil
        cancelNotifications()
        exitStandby()
        phase = .idle
        model?.updateIdleTimer()
    }

    /// "Wake now" from standby: cameras on early (to frame the shot), schedule stays armed.
    func wakeEarly() {
        wokenEarly = true
        tick()
    }

    /// Warnings shown before arming.
    func warnings(for schedule: ScheduleSettings) -> [String] {
        guard let model else { return [] }
        var out: [String] = []
        UIDevice.current.isBatteryMonitoringEnabled = true
        let battery = UIDevice.current.batteryLevel
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        if !charging && battery >= 0 && battery < 0.8 {
            out.append(String(format: "Battery at %.0f%% and not charging: plug in power for a full game.", battery * 100))
        }
        if schedule.record || schedule.stream {
            let hours = schedule.stopAfterHours > 0 ? schedule.stopAfterHours : 3
            let needed = model.estimatedGBPerHour * hours
            if needed > model.freeSpaceGB {
                out.append(String(format: "%.0f h of recording needs ≈%.0f GB, only %.0f GB free.", hours, needed, model.freeSpaceGB))
            }
        }
        out.append("Keep BaseballCam open on screen: iOS stops the camera if you switch apps or lock the phone.")
        return out
    }

    // MARK: - Clock (called every 0.5 s by AppModel)

    func tick() {
        guard let model else { return }
        let now = Date()

        if let stop = autoStopAt, now >= stop {
            autoStopAt = nil
            if model.isStreaming { model.stopStreaming() }
            if model.isRecording { model.stopRecording() }
            model.lastMessage = "Scheduled stop: done."
            phase = .idle
        }

        let s = model.settings.schedule
        guard s.armed else {
            if phase == .standby || phase == .warmingUp { exitStandby(); phase = .idle }
            return
        }

        if now >= s.startAt {
            if now.timeIntervalSince(s.startAt) > Self.missedWindow {
                cancel()
                model.lastMessage = "Missed the scheduled start (the app wasn't open). Start manually."
                return
            }
            fire(s, model: model)
            return
        }

        let warmUpAt = s.startAt.addingTimeInterval(-s.warmUpMinutes * 60)
        if !s.standby || wokenEarly || now >= warmUpAt {
            if phase != .warmingUp {
                exitStandby()
                phase = .warmingUp
            }
        } else if phase != .standby {
            enterStandby(model: model)
        } else if model.camera.session.isRunning && !model.isRecording && !model.isStreaming {
            model.camera.stop() // e.g. the app relaunched mid-wait and started its cameras
        }
    }

    var countdown: TimeInterval? {
        guard settings.armed else { return nil }
        return max(0, settings.startAt.timeIntervalSinceNow)
    }

    // MARK: - Private

    private func fire(_ s: ScheduleSettings, model: AppModel) {
        exitStandby()
        // The cameras need a moment after standby; try again on the next tick until configured.
        guard model.configuration != nil else { return }

        var problems: [String] = []
        if (s.record || s.stream) && !model.isRecording { // a stream is always recorded too
            model.startRecording()
            if !model.isRecording { problems.append("recording") }
        }
        if s.stream && !model.isStreaming {
            model.startStreaming(broadcastID: s.broadcastID, owned: s.ownsBroadcast)
        } else if let id = s.broadcastID, id != model.currentBroadcastID, s.ownsBroadcast {
            Task { await model.youtube.delete(id) } // already live some other way
        }
        model.settings.schedule.broadcastID = nil
        model.settings.schedule.armed = false
        cancelNotifications()
        if s.stopAfterHours > 0 { autoStopAt = Date().addingTimeInterval(s.stopAfterHours * 3600) }
        phase = autoStopAt == nil ? .idle : .running
        model.lastMessage = problems.isEmpty ? "Scheduled start: recording\(s.stream ? " + streaming" : "")"
                                             : "Scheduled start: couldn't start \(problems.joined(separator: ", "))"
    }

    private func enterStandby(model: AppModel) {
        phase = .standby
        if model.isRecording || model.isStreaming { return } // never cut a running recording
        model.camera.stop()
        if savedBrightness == nil { savedBrightness = UIScreen.main.brightness }
        UIScreen.main.brightness = 0.05
    }

    private func exitStandby() {
        guard let model else { return }
        if let b = savedBrightness {
            UIScreen.main.brightness = b
            savedBrightness = nil
        }
        // If the cameras are still being configured (first launch), that finishes on its own.
        if model.configuration != nil && !model.camera.session.isRunning { model.camera.start() }
    }

    private func scheduleNotifications(_ s: ScheduleSettings) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            self.cancelNotifications()
            let what = [s.record ? "recording" : nil, s.stream ? "streaming" : nil].compactMap { $0 }.joined(separator: " and ")
            let items: [(String, Date, String)] = [
                (Self.notificationIDs[0], s.startAt.addingTimeInterval(-s.warmUpMinutes * 60),
                 "Game starts in \(Int(s.warmUpMinutes)) min. Open BaseballCam so \(what) can start."),
                (Self.notificationIDs[1], s.startAt,
                 "Open BaseballCam now: scheduled \(what) can't start while the app is closed."),
            ]
            for (id, date, body) in items where date > Date() {
                let content = UNMutableNotificationContent()
                content.title = "BaseballCam"
                content.body = body
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            }
        }
    }

    private func cancelNotifications() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: Self.notificationIDs)
    }
}
