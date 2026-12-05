import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    // As of SDK 0.9.0, streaming is reached through DeviceSession -> Camera -> Stream
    // (the old direct StreamSession type was removed; see SDK CHANGELOG 0.9.0 "Removed").
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var stream: Stream?
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: (any AnyListenerToken)?
    private var frameToken: (any AnyListenerToken)?
    private var errorToken: (any AnyListenerToken)?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .available:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .available:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .unavailable:
            registrationState = "unregistered"
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .available {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                if device != nil {
                    self.glassesName = "Ray-Ban Meta"
                    print("[RayBan] Device active")
                } else {
                    self.glassesName = "No Device"
                    print("[RayBan] No active device")
                }
            }
        }

        do {
            let session = try wearables.createSession(deviceSelector: selector)
            self.deviceSession = session
            try session.start()

            // Stream at 30fps, high resolution (720x1280)
            let streamConfig = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
            guard let camera = try session.addCamera(config: streamConfig) else {
                connectionStatus = .error("Camera capability unavailable on this device")
                return
            }
            self.camera = camera
            let stream = camera.stream
            self.stream = stream

            // State changes
            stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] State: \(state)")
                    switch state {
                    case .streaming:
                        self.isRunning = true
                        self.connectionStatus = .connected
                    case .stopped:
                        self.isRunning = false
                        self.connectionStatus = .disconnected
                    case .waitingForDevice, .starting, .stopping, .paused:
                        self.connectionStatus = .connecting
                    }
                }
            }

            // Video frames
            frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
                Task { @MainActor [weak self] in
                    guard let self else { return }

                    guard let uiImage = videoFrame.makeUIImage() else { return }

                    // Always update preview
                    self.latestImage = uiImage
                    self.frameCount += 1

                    // Throttle JPEG for Claude
                    let now = Date()
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpegData
                            print("[RayBan] Captured JPEG frame (\(jpegData.count) bytes)")
                        }
                    }
                }
            }

            // Errors
            errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let msg = self.formatError(error)
                    print("[RayBan] Error: \(msg)")
                    self.connectionStatus = .error(msg)
                }
            }

            // Request camera permission THEN start streaming
            Task {
                do {
                    print("[RayBan] Checking camera permission...")
                    let status = try await wearables.checkPermissionStatus(.camera)
                    print("[RayBan] Camera permission status: \(status)")
                    if status == .granted {
                        print("[RayBan] Camera permission already granted — starting stream")
                        stream.start()
                        return
                    }

                    print("[RayBan] Requesting camera permission (will open Meta AI)...")
                    let result = try await wearables.requestPermission(.camera)
                    print("[RayBan] Permission result: \(result)")
                    if result == .granted {
                        print("[RayBan] Camera permission granted — starting stream")
                        stream.start()
                    } else {
                        print("[RayBan] Camera permission denied by user")
                        self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                    }
                } catch {
                    print("[RayBan] Permission error: \(error)")
                    // Try starting anyway — Developer Mode may bypass permissions
                    print("[RayBan] Attempting stream start despite permission error...")
                    stream.start()
                }
            }
        } catch {
            print("[RayBan] Failed to start session/camera: \(error)")
            connectionStatus = .error("Failed to start: \(error.localizedDescription)")
        }
    }

    func stop() {
        stream?.stop()
        camera?.stop()
        deviceSession?.stop()
        stateToken = nil
        frameToken = nil
        errorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        stream = nil
        camera = nil
        deviceSession = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalCritical, .thermalEmergency: return "Glasses overheating. Streaming paused."
        case .peakPowerShutdown: return "Glasses hit their power limit. Streaming paused."
        case .batteryCritical: return "Glasses battery critical. Streaming paused."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .photoCaptureFailed: return "Photo capture failed."
        case .internalError: return "Internal SDK error. Restart app."
        default: return "Unknown glasses error."
        }
    }
}
