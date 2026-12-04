import Foundation
import Combine
import UIKit
import CoreBluetooth
import AIBuds
import AIBudsFoundation
import ABMate

/// FrameSource backed by TOPSTEP SMART's "AIBuds" platform (the generic BLE smart-glasses
/// SDK used by the "AIBuds" App Store app and many white-label AI glasses, including
/// non-Meta ones). Pulls raw JPEG frames off the device's own camera over BLE using the
/// device's `LiveStreamingAPI.startJPEGImageLiveStreaming` call — no WiFi hotspot, no RTSP.
@MainActor
class AIBudsManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .aiBuds

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var isScanning: Bool = false

    private var device: (any DeviceConvertible)?
    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    /// AIBudsSDK.initialize(_:) must be called exactly once before scanning/connecting.
    private static var didInitializeSDK = false

    override init() {
        super.init()
        AIBudsManager.initializeSDKIfNeeded()
    }

    private static func initializeSDKIfNeeded() {
        guard !didInitializeSDK else { return }
        didInitializeSDK = true
        let success = AIBudsSDK.initialize([ABMateSDK.shared])
        print("[AIBuds] SDK initialize: \(success)")
    }

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Scanning & Connection

    /// Scans for a paired/advertising AIBuds device and connects to the first one found.
    /// Call this from Settings ("Connect Glasses") — separate from `start()` so the user
    /// can pair once and then just toggle the camera source afterward.
    func scanAndConnect() {
        guard device == nil else {
            print("[AIBuds] Already have a device, skipping scan")
            return
        }

        connectionStatus = .connecting
        isScanning = true
        glassesName = "Scanning..."

        AIBudsSDK.startScanning(15, deviceFoundHandler: { [weak self] found, isExisting in
            Task { @MainActor [weak self] in
                guard let self, self.device == nil else { return }
                print("[AIBuds] Found device (existing: \(isExisting)): \(found.peripheral.name ?? "unknown")")
                AIBudsSDK.stopScanning()
                self.isScanning = false
                self.connect(to: found)
            }
        }, completion: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanning = false
                if self.device == nil {
                    self.glassesName = "Not Found"
                    self.connectionStatus = .error("No AI Buds device found. Make sure it's powered on and nearby.")
                }
            }
        })
    }

    private func connect(to found: any FoundDeviceConvertible) {
        guard let storable = AIBudsSDK.makeStorableDeviceFromDiscovered(found) else {
            connectionStatus = .error("Could not recognize this device")
            return
        }
        storable.delegate = self
        self.device = storable
        glassesName = storable.name
        storable.connect(ConnectParams())
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        guard let device, device.isConnectedAndReady else {
            connectionStatus = .error("Tap 'Connect Glasses' in Settings first")
            if self.device == nil { scanAndConnect() }
            return
        }

        startJPEGStreaming(on: device)
    }

    private func startJPEGStreaming(on device: any DeviceConvertible) {
        guard let liveStreaming = device as? LiveStreamingAPI else {
            connectionStatus = .error("This device doesn't support camera streaming")
            return
        }
        guard liveStreaming.supportsJPEGImageLiveStreaming else {
            connectionStatus = .error("This device doesn't support JPEG camera streaming")
            return
        }

        connectionStatus = .connecting
        print("[AIBuds] Starting JPEG live streaming...")

        liveStreaming.startJPEGImageLiveStreaming(withSessionStartCompletionHandler: { [weak self] success, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if success {
                    self.isRunning = true
                    self.connectionStatus = .connected
                    print("[AIBuds] JPEG streaming started")
                } else {
                    self.isRunning = false
                    let msg = error?.localizedDescription ?? "Failed to start streaming"
                    self.connectionStatus = .error(msg)
                    print("[AIBuds] Failed to start JPEG streaming: \(msg)")
                }
            }
        }, jpegDataReceivedHandler: { [weak self] jpegData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.frameCount += 1
                self.latestImage = UIImage(data: jpegData)

                let now = Date()
                if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                    self.lastCaptureTime = now
                    self.latestFrame = jpegData
                    print("[AIBuds] Captured JPEG frame (\(jpegData.count) bytes)")
                }
            }
        }, opusDataReceivedHandler: nil, sessionFinishHandler: { [weak self] isUserInitiatedStop, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRunning = false
                if isUserInitiatedStop {
                    self.connectionStatus = .disconnected
                } else {
                    let msg = error?.localizedDescription ?? "Streaming session ended"
                    self.connectionStatus = .error(msg)
                }
            }
        })
    }

    func stop() {
        if let liveStreaming = device as? LiveStreamingAPI {
            liveStreaming.stopLiveStreaming()
        }
        isRunning = false
        connectionStatus = device?.isConnectedAndReady == true ? .disconnected : connectionStatus
        latestFrame = nil
        latestImage = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func disconnectDevice() {
        stop()
        device?.disconnect()
        device = nil
        hasActiveDevice = false
        glassesName = "Not Connected"
        connectionStatus = .disconnected
    }

    func cleanup() {
        disconnectDevice()
    }
}

// MARK: - AIBudsDeviceDelegate

extension AIBudsManager: DeviceDelegate {
    // These arrive from the SDK's internal BLE queue, not necessarily the main
    // thread, so each is `nonisolated` and hops to the main actor explicitly
    // (same defensive pattern RayBanManager uses for its SDK callbacks).

    nonisolated func didConnectedToDevice(_ device: any DeviceConvertible) {
        print("[AIBuds] Connected to \(device.name)")
    }

    nonisolated func didFailToConnectDevice(_ device: (any DeviceConvertible)?, error: NSError?) {
        Task { @MainActor [weak self] in
            print("[AIBuds] Failed to connect: \(error?.localizedDescription ?? "unknown error")")
            self?.connectionStatus = .error(error?.localizedDescription ?? "Failed to connect")
            self?.hasActiveDevice = false
        }
    }

    nonisolated func device(_ device: (any DeviceConvertible)?, didDisconnectWithError error: NSError?) {
        Task { @MainActor [weak self] in
            print("[AIBuds] Disconnected: \(error?.localizedDescription ?? "normal disconnect")")
            self?.isRunning = false
            self?.hasActiveDevice = false
            self?.connectionStatus = .disconnected
        }
    }

    nonisolated func deviceDidReady(_ device: any DeviceConvertible) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            print("[AIBuds] Device ready: \(device.name)")
            self.glassesName = device.name
            self.hasActiveDevice = true
            self.connectionStatus = .connected
            // Auto-start the camera stream once the device finishes its connect handshake.
            self.startJPEGStreaming(on: device)
        }
    }
}
