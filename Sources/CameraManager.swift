import Foundation
import AVFoundation
import Vision
import CoreML
import SwiftUI
import CoreImage
import Metal
import MWDATCore
import MWDATCamera

class CameraManager: NSObject, ObservableObject {
    static var configurationError: String?
    
    @Published var detectedObjects: [VNRecognizedObjectObservation] = []
    @Published var connectionStatus: String = "Ready to connect"
    @Published var isUsingGlasses: Bool = false
    @Published var isConnecting: Bool = false
    @Published var currentFrame: CGImage?
    
    var yoloRequest: VNCoreMLRequest?
    var sceneClassifierRequest: VNClassifyImageRequest?
    var activePixelBuffer: CVPixelBuffer?
    
    /// Starts true (fail-safe indoor default) so YOLOv8-World never fires before outdoor confirmation.
    var isIndoorGated: Bool = true
    
    private var deviceSession: DeviceSession?
    private var cameraStream: MWDATCamera.Stream?
    private var listenerBag = ListenerTokenBag()
    private var connectionTask: Task<Void, Never>?
    
    private let ciContext: CIContext = {
        if let metalDevice = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: metalDevice, options: [.priorityRequestLow: false, .cacheIntermediates: false])
        }
        return CIContext(options: [.useSoftwareRenderer: false])
    }()
    
    private let displayQueue = DispatchQueue(label: "com.bvinav.displayQueue", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.bvinav.visionQueue", qos: .userInitiated)
    
    private var lastDisplayTime: Date = Date.distantPast
    private var lastVisionTime: Date = Date.distantPast
    private var lastSceneCheckTime: Date = Date.distantPast
    private var lastReceivedFrameTime: Date = Date.distantPast
    private var hasReceivedFirstFrame: Bool = false
    
    private var isRenderingDisplay = false
    private var isProcessingVision = false
    private var watchdogTimer: Timer?
    
    override init() {
        super.init()
        if let err = CameraManager.configurationError {
            self.connectionStatus = "Config Error: \(err)"
        }
        startWatchdog()
    }
    
    deinit {
        watchdogTimer?.invalidate()
        connectionTask?.cancel()
    }
    
    private func startWatchdog() {
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isUsingGlasses, !self.isConnecting else { return }
            
            if self.hasReceivedFirstFrame && self.lastReceivedFrameTime != Date.distantPast {
                let silenceDuration = Date().timeIntervalSince(self.lastReceivedFrameTime)
                if silenceDuration > 2.5 {
                    Task { @MainActor in
                        self.stop(reason: "Glasses removed — stream ended")
                    }
                }
            }
        }
    }
    
    func start() {
        if let err = CameraManager.configurationError {
            self.connectionStatus = "Config Error: \(err)"
            return
        }
        guard !isConnecting && !isUsingGlasses else { return }
        connectionTask?.cancel()
        connectionTask = Task {
            await initiateConnection()
        }
    }
    
    @MainActor
    func stop(reason: String = "Disconnected") {
        // Immediately update UI flags before SDK teardown
        self.isConnecting = false
        self.isUsingGlasses = false
        self.hasReceivedFirstFrame = false
        self.connectionStatus = reason
        self.currentFrame = nil
        self.lastReceivedFrameTime = Date.distantPast
        self.lastSceneCheckTime = Date.distantPast
        
        connectionTask?.cancel()
        connectionTask = nil
        
        let streamToStop = cameraStream
        let sessionToStop = deviceSession
        cameraStream = nil
        deviceSession = nil
        listenerBag = ListenerTokenBag()
        
        streamToStop?.stop()
        sessionToStop?.stop()
    }
    
    @MainActor
    func onRegistrationOrPermissionGranted() async {
        self.connectionStatus = "Permission confirmed. Linking glasses..."
        connectionTask?.cancel()
        connectionTask = Task {
            await initiateConnection()
        }
    }
    
    @MainActor
    private func initiateConnection() async {
        self.isConnecting = true
        self.connectionStatus = "Initializing Wearables link..."
        
        let wearables = Wearables.shared
        
        if wearables.registrationState != .registered {
            self.connectionStatus = "Opening Meta View for registration..."
            do {
                try await wearables.startRegistration()
            } catch {
                self.connectionStatus = "Registration Error: \(error.localizedDescription)"
                self.isConnecting = false
            }
            return
        }
        
        guard self.isConnecting, !Task.isCancelled else { return }
        
        do {
            let cameraStatus = try await wearables.checkPermissionStatus(.camera)
            if cameraStatus != .granted {
                self.connectionStatus = "Requesting Camera Permission..."
                let requestResult = try await wearables.requestPermission(.camera)
                guard requestResult == .granted else {
                    self.connectionStatus = "Camera permission denied in Meta View."
                    self.isConnecting = false
                    return
                }
            }
        } catch {
            self.connectionStatus = "Permission check error: \(error.localizedDescription)"
            self.isConnecting = false
            return
        }
        
        guard self.isConnecting, !Task.isCancelled else { return }
        await startStreamingSession()
    }
    
    @MainActor
    private func startStreamingSession() async {
        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        
        var establishedSession: DeviceSession? = nil
        
        for attempt in 1...10 {
            guard self.isConnecting, !Task.isCancelled else { return }
            self.connectionStatus = "Searching for glasses (\(attempt)/10)..."
            
            do {
                let session = try wearables.createSession(deviceSelector: selector)
                establishedSession = session
                break
            } catch {
                if attempt < 10 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    self.connectionStatus = "No device found.\nEnsure glasses are ON FACE and awake."
                    self.isConnecting = false
                    return
                }
            }
        }
        
        guard self.isConnecting, !Task.isCancelled, let session = establishedSession else { return }
        self.deviceSession = session
        
        do {
            self.connectionStatus = "Connecting session..."
            try session.start()
            
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard self.isConnecting, !Task.isCancelled else { return }
            await attachCameraAndStream()
        } catch {
            self.connectionStatus = "Session error: \(error.localizedDescription)"
            self.isConnecting = false
        }
    }
    
    @MainActor
    private func attachCameraAndStream() async {
        guard self.isConnecting, !Task.isCancelled, let session = self.deviceSession else { return }
        
        var targetCamera: Camera? = nil
        for attempt in 1...15 {
            guard self.isConnecting, !Task.isCancelled else { return }
            self.connectionStatus = "Attaching camera (\(attempt)/15)..."
            
            let config = StreamConfiguration()
            if let cam = try? session.addCamera(config: config) {
                targetCamera = cam
                break
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        
        guard self.isConnecting, !Task.isCancelled else { return }
        guard let camera = targetCamera else {
            self.connectionStatus = "Camera unavailable. Check battery & power cycle."
            self.isConnecting = false
            return
        }
        
        let stream = camera.stream
        self.cameraStream = stream
        self.listenerBag = ListenerTokenBag()
        
        stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
            self?.handleIncomingStreamFrame(frame.sampleBuffer)
        }.store(in: self.listenerBag)
        
        self.connectionStatus = "Activating camera stream..."
        try? await Task.sleep(nanoseconds: 400_000_000)
        
        guard self.isConnecting, !Task.isCancelled else {
            stream.stop()
            return
        }
        
        stream.start()
        
        self.hasReceivedFirstFrame = false
        self.isUsingGlasses = true
        self.isConnecting = false
        self.lastReceivedFrameTime = Date()
        self.connectionStatus = "Streaming from Ray-Ban Meta"
    }
    
    private func handleIncomingStreamFrame(_ sampleBuffer: CMSampleBuffer) {
        let now = Date()
        self.lastReceivedFrameTime = now
        self.hasReceivedFirstFrame = true
        
        // Pipeline 1: Display Preview (30 FPS)
        if now.timeIntervalSince(lastDisplayTime) >= 0.033 && !isRenderingDisplay {
            isRenderingDisplay = true
            lastDisplayTime = now
            
            displayQueue.async { [weak self, sampleBuffer] in
                guard let self = self else { return }
                defer { self.isRenderingDisplay = false }
                
                autoreleasepool {
                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                    if let cgImage = self.ciContext.createCGImage(ciImage, from: ciImage.extent) {
                        DispatchQueue.main.async {
                            if self.isUsingGlasses {
                                self.currentFrame = cgImage
                            }
                        }
                    }
                }
            }
        }
        
        // Pipeline 2: Vision Scene Gating + YOLO Inference (~7-8 FPS)
        if now.timeIntervalSince(lastVisionTime) >= 0.13 && !isProcessingVision {
            isProcessingVision = true
            lastVisionTime = now
            
            visionQueue.async { [weak self, sampleBuffer] in
                guard let self = self else { return }
                defer { self.isProcessingVision = false }
                
                autoreleasepool {
                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                    self.activePixelBuffer = pixelBuffer
                    
                    var requestsToRun: [VNRequest] = []
                    
                    // Run scene classifier every 1.0s to gate indoor vs. outdoor
                    if now.timeIntervalSince(self.lastSceneCheckTime) > 1.0, let sceneReq = self.sceneClassifierRequest {
                        requestsToRun.append(sceneReq)
                        self.lastSceneCheckTime = now
                    }
                    
                    // Only run YOLOv8-World when NOT gated indoors
                    if !self.isIndoorGated, let yolo = self.yoloRequest {
                        requestsToRun.append(yolo)
                    }
                    
                    guard !requestsToRun.isEmpty else { return }
                    
                    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
                    do {
                        try handler.perform(requestsToRun)
                    } catch {
                        print("Vision handler error: \(error)")
                    }
                }
            }
        }
    }
}
