//
//  Pipeline.swift
//
//  Decides when to capture which apps, and keeps the capture alive across device changes,
//  apps coming and going, sleep and permission changes. Everything runs on one serial queue.
//

import AppKit
import CoreAudio
import OSLog
import SpatialCore

let log = Logger(subsystem: "io.github.spotifyspatialaudio", category: "audio")

enum Status: Equatable {
    case off
    /// On, but nothing that should be spatial is audible.
    case ready
    case active
    case needsPermission
    case failed(String)
}

struct Snapshot: Equatable {
    var status = Status.off
    var outputName = ""
    var outputKind = OutputDevice.Kind.headphones
    /// 0...1, or nil if the output has no volume control.
    var volume: Double?
    var personalized = false
    var headTracked = false
    var headTrackingDenied = false
    var apps: [AudioApp] = []
}

final class Pipeline {
    var onChange: ((Snapshot) -> Void)?

    private let queue = DispatchQueue(label: "io.github.spotifyspatialaudio.control", qos: .userInitiated)
    private let head: HeadTracker
    private var settings = Settings()
    private let scanner = AudioAppScanner()
    private var captured: [AudioObjectID] = []
    private var lastScan = Date.distantPast
    private var permission = CapturePermission.unknown
    private var session: CaptureSession?
    private var listeners: [HALListener] = []
    private var sessionListeners: [HALListener] = []
    private var volumeListener: HALListener?
    private var wakeObserver: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var pendingRebuild: DispatchWorkItem?
    private var snapshot = Snapshot()
    private var published: Snapshot?
    private var pose = HeadPose()
    private var bypass = false

    /// Set once captured sound has really arrived, which proves the permission is granted.
    private var trusted = false
    private var startedAt = Date.distantPast
    private var lastPlaying = Date.distantPast
    private var lastCalls: UInt64 = 0
    private var lastCallsChange = Date.distantPast
    private var retries = 0
    private var lastLevelLog = Date.distantPast

    init() { head = HeadTracker(queue: queue) }

    // MARK: Called from the main thread

    func start(_ settings: Settings) {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.scheduleRebuild("wake", after: 1) }
        }
        queue.async { [self] in
            self.settings = settings
            listeners = [
                HALListener(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, on: queue) { [weak self] in self?.checkOutput() },
                HALListener(HAL.system, kAudioHardwarePropertyProcessObjectList, on: queue) { [weak self] in self?.updateApps() },
            ]
            rebuild("launch")
        }
    }

    func apply(_ new: Settings) {
        queue.async { [self] in
            let old = settings
            settings = new
            if new.isOn != old.isOn || new.output != old.output { return rebuild("settings") }
            if new.apps != old.apps { updateApps() }
            if let session { ssa_engine_set_params(session.engine, settings.params) }
            updateNightMode()
            updateHeadTracking()
            publish(snapshot.status)
        }
    }

    func setBypass(_ on: Bool) {
        queue.async { [self] in
            bypass = on
            if let session { ssa_engine_set_bypass(session.engine, on) }
        }
    }

    func recenter() { queue.async { [self] in head.recenter() } }

    func readMeters(_ done: @escaping (ssa_meters?, HeadPose) -> Void) {
        queue.async { [self] in
            let meters = session.flatMap { $0.isRunning ? ssa_engine_read_meters($0.engine) : nil }
            let pose = pose
            DispatchQueue.main.async { done(meters, pose) }
        }
    }

    /// Hands playback back to the other apps before this one exits.
    func shutDown() {
        queue.sync {
            listeners = []
            volumeListener = nil
            teardown()
        }
    }

    // MARK: Events

    private func checkOutput() {
        guard let session else { return scheduleRebuild("output appeared", after: 0.3) }
        if OutputDevice.current() != session.output { scheduleRebuild("output changed", after: 0.3) }
    }

    private func updateNightMode() {
        if let session { ssa_engine_set_night(session.engine, settings.quiet(at: snapshot.volume)) }
    }

    /// Follows apps that start, quit, begin a call or get another rule.
    private func updateApps() {
        lastScan = Date()
        guard settings.isOn else { return }
        let output = session?.output.selected ?? OutputDevice.current()?.selected
        let result = scanner.scan(output: output, choices: settings.apps)
        snapshot.apps = result.apps
        captured = result.captured
        if let session, session.processes != captured {
            if captured.isEmpty {
                teardown()
                startTimer()
            } else {
                do {
                    try session.capture(captured)
                    log.notice("now capturing \(self.captured.count) processes")
                } catch {
                    log.notice("\(error.localizedDescription, privacy: .public); starting over")
                    return rebuild("apps changed")
                }
            }
        } else if session == nil && pendingRebuild == nil && !captured.isEmpty {
            return rebuild("app appeared")
        }
        publish(snapshot.status)
    }

    /// Devices announce one change in several steps, so wait for the last one.
    private func scheduleRebuild(_ reason: String, after delay: TimeInterval) {
        pendingRebuild?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingRebuild = nil
            self?.rebuild(reason)
        }
        pendingRebuild = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: Session

    private func teardown() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        timer?.cancel()
        timer = nil
        sessionListeners = []
        session?.close() // callers may still hold a reference
        session = nil
        head.stop()
        pose = HeadPose()
    }

    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.25, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func rebuild(_ reason: String) {
        teardown()
        guard settings.isOn else { return publish(.off) }
        guard let output = OutputDevice.current() else { return publish(.failed("No audio output found")) }
        let scan = scanner.scan(output: output.selected, choices: settings.apps)
        lastScan = Date()
        captured = scan.captured
        snapshot.apps = scan.apps

        let kind = settings.output.kind(for: output.kind)
        snapshot.outputName = output.name
        snapshot.outputKind = kind
        // Listen first, so that no change is missed in between.
        volumeListener = HALListener(output.id, OutputDevice.volumeProperty, kAudioObjectPropertyScopeOutput, on: queue) { [weak self] in
            guard let self else { return }
            snapshot.volume = output.volume
            updateNightMode()
            publish(snapshot.status)
        }
        snapshot.volume = output.volume
        if snapshot.status == .off { publish(.ready) } // the permission question can block the first start
        startTimer()
        guard !captured.isEmpty else { return }
        do {
            let session = try CaptureSession(processes: captured, output: output, kind: kind, trusted: trusted)
            self.session = session
            ssa_engine_set_params(session.engine, settings.params)
            updateNightMode()
            ssa_engine_set_bypass(session.engine, bypass)
            snapshot.personalized = ssa_engine_uses_personalized_hrtf(session.engine)
            if !ssa_engine_has_apple_tuning(session.engine) && kind == .headphones { log.notice("Apple's spatial tuning was not found") }
            log.notice("session (\(reason, privacy: .public)): \(output.sampleRate) Hz, \(kind.rawValue, privacy: .public), personalized \(self.snapshot.personalized), trusted \(self.trusted), \(self.captured.count) processes")
            sessionListeners = [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive].map {
                HALListener(output.id, $0, on: queue) { [weak self] in self?.checkOutput() }
            }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        log.error("\(error.localizedDescription, privacy: .public)")
        teardown()
        publish(.failed(error.localizedDescription))
        retries += 1
        scheduleRebuild("retry", after: min(30, pow(2, Double(retries))))
    }

    private func tick() {
        let now = Date()
        if now.timeIntervalSince(lastScan) > 1 {
            permission = .current
            updateApps()
        }
        // The scan may have replaced or removed the session.
        guard let session else {
            if settings.isOn && pendingRebuild == nil { publish(.ready) }
            return
        }

        if permission == .denied {
            // Without permission macOS delivers silence, so never replace an app's own sound with it.
            if session.isRunning || session.hasTakenOver {
                trusted = false
                return rebuild("permission removed")
            }
            return publish(.needsPermission)
        }

        // Many apps keep their output running in silence, so this only says that sound may come.
        let playing = session.processes.contains(where: HAL.isPlaying)
        if playing { lastPlaying = now }

        if playing && !session.isRunning {
            do {
                // Blocks while macOS shows the permission question, so read the clock again.
                try session.start()
                startedAt = Date()
                lastPlaying = startedAt
                lastCalls = ssa_engine_render_calls(session.engine)
                lastCallsChange = startedAt
                permission = .current
                log.notice("started")
                return
            } catch { return fail(error) }
        } else if !playing && session.isRunning && now.timeIntervalSince(lastPlaying) > 30 {
            // Releases the AirPods, so they can switch to another device.
            session.stop()
            log.notice("stopped, nothing has played for 30 s")
        }

        guard session.isRunning else {
            updateHeadTracking()
            return publish(.ready)
        }
        let calls = ssa_engine_render_calls(session.engine)
        if calls != lastCalls {
            lastCalls = calls
            lastCallsChange = now
        } else if now.timeIntervalSince(lastCallsChange) > 3 {
            return fail(HALError(action: "Playing on \(session.output.name)", code: kAudioHardwareNotRunningError))
        }
        if !session.hasTakenOver && ssa_engine_heard_signal(session.engine) {
            trusted = true
            do { try session.takeOver() } catch {
                log.error("\(error.localizedDescription, privacy: .public); starting over")
                return rebuild("take over")
            }
            log.notice("took over playback")
        }
        if session.hasTakenOver && now.timeIntervalSince(startedAt) > 5 { retries = 0 }

        let audible = session.hasTakenOver && ssa_engine_heard_signal(session.engine) && ssa_engine_silence(session.engine) < 1.5
        updateHeadTracking()
        // Only without the permission check: something plays, yet not a single sample arrives.
        let suspicious = permission == .unknown && playing && !session.hasTakenOver && ssa_engine_silence(session.engine) > 15
        publish(audible ? .active : suspicious ? .needsPermission : .ready)

        if audible && now.timeIntervalSince(lastLevelLog) > 10 {
            lastLevelLog = now
            let m = ssa_engine_read_meters(session.engine)
            log.info("in \(m.inputPeak) out \(m.outputPeak) match \(m.levelMatch) calls \(m.renderCalls) errors \(m.renderErrors) limiter \(m.limiter) headroom \(m.headroom) quiet \(self.settings.quiet(at: self.snapshot.volume)) yaw \(self.pose.yaw)")
        }
    }

    private func updateHeadTracking() {
        guard let session else { return }
        // The sensors use battery, so let them rest when it has been quiet for a while.
        let wanted = settings.headTracking && session.isRunning && session.hasTakenOver
            && snapshot.outputKind == .headphones && ssa_engine_silence(session.engine) < 30
        if wanted && !head.isOn {
            head.start { [weak self] pose in
                guard let self, let session = self.session else { return }
                self.pose = pose
                ssa_engine_set_head(session.engine, Float(pose.yaw), Float(pose.pitch), Float(pose.roll))
            }
        } else if !wanted && head.isOn {
            head.stop()
            pose = HeadPose()
            ssa_engine_set_head(session.engine, 0, 0, 0)
        }
    }

    private func publish(_ status: Status) {
        snapshot.status = status
        snapshot.headTracked = head.isOn && head.isDelivering
        snapshot.headTrackingDenied = head.isDenied
        guard snapshot != published else { return }
        if status != published?.status { log.notice("status: \(String(describing: status), privacy: .public)") }
        published = snapshot
        DispatchQueue.main.async { [onChange, snapshot] in onChange?(snapshot) }
    }
}
