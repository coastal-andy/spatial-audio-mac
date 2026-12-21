//
//  HeadTracker.swift
//
//  Head orientation from AirPods and Beats, relative to a slowly adapting "front".
//

import CoreMotion
import Foundation

/// Degrees. yaw + = right, pitch + = up, roll + = tilted right.
struct HeadPose: Equatable {
    var yaw = 0.0, pitch = 0.0, roll = 0.0
}

/// Turns absolute sensor angles into angles relative to where the listener usually faces.
struct HeadReference {
    /// Seconds the head must rest before the stage follows it, as when turning to a second screen.
    static let restBeforeFollowing = 4.0

    private var front: HeadPose?
    private var last: HeadPose?
    private var resting = 0.0

    mutating func recenter() { front = nil }

    mutating func update(_ now: HeadPose, dt: Double) -> HeadPose {
        guard var front, let last else {
            self.front = now
            self.last = now
            resting = 0
            return HeadPose()
        }
        let dt = min(max(dt, 0.001), 0.5)
        let speed = max(abs(Self.wrap(now.yaw - last.yaw)), abs(now.pitch - last.pitch)) / dt
        resting = speed < 10 ? resting + dt : 0
        let k = 1 - exp(-dt / (resting > Self.restBeforeFollowing ? 1.2 : 40))
        front.yaw = Self.wrap(front.yaw + k * Self.wrap(now.yaw - front.yaw))
        front.pitch += k * (now.pitch - front.pitch)
        front.roll = Self.wrap(front.roll + k * Self.wrap(now.roll - front.roll))
        self.front = front
        self.last = now
        return HeadPose(yaw: Self.wrap(now.yaw - front.yaw), pitch: now.pitch - front.pitch, roll: Self.wrap(now.roll - front.roll))
    }

    static func wrap(_ degrees: Double) -> Double {
        let r = degrees.remainder(dividingBy: 360)
        return r == -180 ? 180 : r
    }
}

final class HeadTracker {
    private let manager = CMHeadphoneMotionManager()
    private let queue: OperationQueue
    private var reference = HeadReference()
    private var lastTime: TimeInterval?
    private var onPose: ((HeadPose) -> Void)?
    private(set) var lastUpdate = Date.distantPast

    var isDenied: Bool {
        let s = CMHeadphoneMotionManager.authorizationStatus()
        return s == .denied || s == .restricted
    }
    var isDelivering: Bool { Date().timeIntervalSince(lastUpdate) < 2 }
    var isOn: Bool { onPose != nil }

    /// - Parameter queue: poses are delivered here; all methods must be called on it too.
    init(queue: DispatchQueue) {
        self.queue = OperationQueue()
        self.queue.underlyingQueue = queue
    }

    func start(_ onPose: @escaping (HeadPose) -> Void) {
        guard self.onPose == nil else { return }
        self.onPose = onPose
        reference.recenter()
        lastTime = nil
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion, let onPose = self.onPose else { return }
            let a = motion.attitude, degrees = 180 / Double.pi
            // Core Motion counts yaw counter-clockwise, the mixer clockwise.
            let raw = HeadPose(yaw: -a.yaw * degrees, pitch: a.pitch * degrees, roll: a.roll * degrees)
            let dt = self.lastTime.map { motion.timestamp - $0 } ?? 0.02
            self.lastTime = motion.timestamp
            self.lastUpdate = Date()
            onPose(self.reference.update(raw, dt: dt))
        }
    }

    func stop() {
        guard onPose != nil else { return }
        onPose = nil
        manager.stopDeviceMotionUpdates()
        lastUpdate = .distantPast
    }

    func recenter() { reference.recenter() }
}
