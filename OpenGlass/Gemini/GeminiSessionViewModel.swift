import Foundation
import SwiftUI

enum StreamingMode {
    case iPhone
    case glasses
}

@MainActor
class GeminiSessionViewModel: ObservableObject {
    @Published var isGeminiActive: Bool = false
    @Published var connectionState: GeminiConnectionState = .disconnected
    @Published var isModelSpeaking: Bool = false
    @Published var errorMessage: String?
    @Published var userTranscript: String = ""
    @Published var aiTranscript: String = ""
    @Published var toolCallStatus: ToolCallStatus = .idle
    @Published var openClawConnectionState: OpenClawConnectionState = .notConfigured
    @Published var detectedQRCodes: [QRContent] = []
    @Published var reconnecting: Bool = false
    @Published var latestFrame: UIImage?

    let modeRouter = ModeRouter()
    private let geminiService = GeminiLiveService()
    private let hermesService = HermesService()
    let openClawBridge = OpenClawBridge()
    private var toolCallRouter: ToolCallRouter?
    private let audioManager = AudioManager()
    private let frameThrottler = FrameThrottler()
    private let qrDetector = QRDetector()
    private var stateObservation: Task<Void, Never>?

    var streamingMode: StreamingMode = .glasses

    // Camera sources
    let iPhoneCamera = IPhoneCameraManager()
    let glassesCamera = GlassesCameraManager()

    init() {
        // Wire mode changes to session reconnect
        modeRouter.onModeChanged = { [weak self] mode in
            guard let self else { return }
            Task { @MainActor in
                if self.isGeminiActive {
                    NSLog("[Session] Mode changed to %@, reconnecting...", mode.id)
                    self.stopSession()
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await self.startSession()
                }
            }
        }
    }

    func startSession() async {
        guard !isGeminiActive else { return }

        // Route to Hermes if configured
        if OpenGlassConfig.aiBackend == .hermes {
            await startHermesSession()
            return
        }

        guard OpenGlassConfig.isConfigured else {
            errorMessage = "Gemini API key not configured. See Secrets.example.swift."
            return
        }

        isGeminiActive = true

        let currentMode = modeRouter.currentMode

        // Configure Gemini with current mode's instructions and tools
        geminiService.configure(
            systemInstruction: currentMode.systemInstruction,
            toolDeclarations: currentMode.toolDeclarations
        )

        // Wire audio
        audioManager.onAudioCaptured = { [weak self] data in
            guard let self else { return }
            Task { @MainActor in
                if self.streamingMode == .iPhone && self.geminiService.isModelSpeaking { return }
                self.geminiService.sendAudio(data: data)
            }
        }

        geminiService.onAudioReceived = { [weak self] data in
            self?.audioManager.playAudio(data: data)
        }

        geminiService.onInterrupted = { [weak self] in
            self?.audioManager.stopPlayback()
        }

        geminiService.onTurnComplete = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.userTranscript = ""
            }
        }

        geminiService.onInputTranscription = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                self.userTranscript += text
                self.aiTranscript = ""
                // Check for auto mode switching on transcript
                self.modeRouter.checkAutoSwitch(transcript: self.userTranscript, frame: nil)
            }
        }

        geminiService.onOutputTranscription = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                self.aiTranscript += text
            }
        }

        geminiService.onDisconnected = { [weak self] reason in
            guard let self else { return }
            Task { @MainActor in
                guard self.isGeminiActive else { return }
                // Don't stop session — let reconnection logic handle it
                if !self.geminiService.reconnecting {
                    self.stopSession()
                    self.errorMessage = "Connection lost: \(reason ?? "Unknown error")"
                }
            }
        }

        geminiService.onReconnected = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                NSLog("[Session] Reconnected — re-sending setup for mode %@", self.modeRouter.currentMode.id)
                // Re-configure with current mode
                self.geminiService.configure(
                    systemInstruction: self.modeRouter.currentMode.systemInstruction,
                    toolDeclarations: self.modeRouter.currentMode.toolDeclarations
                )
                // Re-start audio capture
                do {
                    try self.audioManager.startCapture()
                } catch {
                    NSLog("[Session] Failed to restart audio after reconnect: %@", error.localizedDescription)
                }
                // Re-start camera
                let activeCamera: CameraSource = self.streamingMode == .iPhone ? self.iPhoneCamera : self.glassesCamera
                activeCamera.start()
            }
        }

        // OpenClaw
        await openClawBridge.checkConnection()
        openClawBridge.resetSession()

        toolCallRouter = ToolCallRouter(bridge: openClawBridge)

        geminiService.onToolCall = { [weak self] toolCall in
            guard let self else { return }
            Task { @MainActor in
                for call in toolCall.functionCalls {
                    self.toolCallRouter?.handleToolCall(call) { [weak self] response in
                        self?.geminiService.sendToolResponse(response)
                    }
                }
            }
        }

        geminiService.onToolCallCancellation = { [weak self] cancellation in
            guard let self else { return }
            Task { @MainActor in
                self.toolCallRouter?.cancelToolCalls(ids: cancellation.ids)
            }
        }

        // State observation
        stateObservation = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { break }
                self.connectionState = self.geminiService.connectionState
                self.isModelSpeaking = self.geminiService.isModelSpeaking
                self.reconnecting = self.geminiService.reconnecting
                self.toolCallStatus = self.openClawBridge.lastToolCallStatus
                self.openClawConnectionState = self.openClawBridge.connectionState
            }
        }

        // Wire frame throttler to Gemini
        frameThrottler.reset()
        frameThrottler.onThrottledFrame = { [weak self] image in
            guard let self else { return }
            self.geminiService.sendVideoFrame(image: image)

            // QR detection on throttled frames
            let codes = self.qrDetector.scan(image)
            Task { @MainActor in
                self.detectedQRCodes = codes
                // Check auto-switch with frame
                if !codes.isEmpty {
                    self.modeRouter.checkAutoSwitch(transcript: "", frame: image)
                }
            }
        }

        // Wire active camera to throttler — no fallback, respect the setting
        let activeCamera: CameraSource = streamingMode == .iPhone ? iPhoneCamera : glassesCamera
        activeCamera.onFrameCaptured = { [weak self] image in
            Task { @MainActor in
                self?.latestFrame = image
            }
            self?.frameThrottler.submit(image)
        }

        // Audio setup
        do {
            try audioManager.setupAudioSession(useIPhoneMode: streamingMode == .iPhone)
        } catch {
            errorMessage = "Audio setup failed: \(error.localizedDescription)"
            isGeminiActive = false
            return
        }

        // Connect
        let setupOk = await geminiService.connect()

        if !setupOk {
            let msg: String
            if case .error(let err) = geminiService.connectionState {
                msg = err
            } else {
                msg = "Failed to connect to Gemini"
            }
            errorMessage = msg
            geminiService.disconnect()
            stateObservation?.cancel()
            stateObservation = nil
            isGeminiActive = false
            connectionState = .disconnected
            return
        }

        // Start mic + camera
        do {
            try audioManager.startCapture()
        } catch {
            errorMessage = "Mic capture failed: \(error.localizedDescription)"
            geminiService.disconnect()
            stateObservation?.cancel()
            stateObservation = nil
            isGeminiActive = false
            connectionState = .disconnected
            return
        }

        activeCamera.start()
    }

    // MARK: - Hermes Session

    func startHermesSession() async {
        guard OpenGlassConfig.isHermesConfigured else {
            errorMessage = "Hermes host not configured. Set hermesHost in Secrets.swift."
            return
        }

        isGeminiActive = true

        // Wire Hermes callbacks
        hermesService.onOutputTranscription = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                self.aiTranscript = text
            }
        }

        hermesService.onTurnComplete = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.isModelSpeaking = false
            }
        }

        hermesService.onDisconnected = { [weak self] reason in
            guard let self else { return }
            Task { @MainActor in
                self.stopHermesSession()
                if let reason {
                    self.errorMessage = "Hermes: \(reason)"
                }
            }
        }

        // State observation
        stateObservation = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { break }
                self.connectionState = self.hermesService.connectionState
                self.isModelSpeaking = self.hermesService.isModelSpeaking
                self.reconnecting = self.hermesService.reconnecting
            }
        }

        // Wire frame throttler to Hermes vision
        frameThrottler.reset()
        frameThrottler.onThrottledFrame = { [weak self] image in
            guard let self else { return }
            self.hermesService.sendVideoFrame(image: image)

            // QR detection
            let codes = self.qrDetector.scan(image)
            Task { @MainActor in
                self.detectedQRCodes = codes
            }
        }

        // Wire active camera
        let activeCamera: CameraSource = streamingMode == .iPhone ? iPhoneCamera : glassesCamera
        activeCamera.onFrameCaptured = { [weak self] image in
            Task { @MainActor in
                self?.latestFrame = image
            }
            self?.frameThrottler.submit(image)
        }

        // Connect to Hermes
        let connected = await hermesService.connect()
        if !connected {
            errorMessage = "Cannot reach Hermes at \(OpenGlassConfig.hermesHost)"
            hermesService.disconnect()
            stateObservation?.cancel()
            stateObservation = nil
            isGeminiActive = false
            connectionState = .disconnected
            return
        }

        // Start camera (audio not needed for vision-only MVP)
        activeCamera.start()
    }

    func stopHermesSession() {
        hermesService.disconnect()
        iPhoneCamera.stop()
        glassesCamera.stop()
        stateObservation?.cancel()
        stateObservation = nil
        isGeminiActive = false
        connectionState = .disconnected
        isModelSpeaking = false
        userTranscript = ""
        aiTranscript = ""
        toolCallStatus = .idle
        latestFrame = nil
        detectedQRCodes = []
    }

    func stopSession() {
        if OpenGlassConfig.aiBackend == .hermes {
            stopHermesSession()
            return
        }

        toolCallRouter?.cancelAll()
        toolCallRouter = nil
        audioManager.stopCapture()
        geminiService.disconnect()
        iPhoneCamera.stop()
        glassesCamera.stop()
        stateObservation?.cancel()
        stateObservation = nil
        isGeminiActive = false
        connectionState = .disconnected
        isModelSpeaking = false
        userTranscript = ""
        aiTranscript = ""
        toolCallStatus = .idle
        latestFrame = nil
        detectedQRCodes = []
    }
}
