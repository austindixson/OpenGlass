import Foundation
import UIKit

/// HTTP-based service that talks to Hermes Agent's bridge instead of Gemini Live WebSocket.
/// Mirrors the same interface as GeminiLiveService so it's a drop-in replacement.
@MainActor
class HermesService: ObservableObject {
    @Published var connectionState: GeminiConnectionState = .disconnected
    @Published var isModelSpeaking: Bool = false
    @Published var reconnecting: Bool = false

    var onAudioReceived: ((Data) -> Void)?
    var onTurnComplete: (() -> Void)?
    var onInterrupted: (() -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onInputTranscription: ((String) -> Void)?
    var onOutputTranscription: ((String) -> Void)?
    var onToolCall: ((GeminiToolCall) -> Void)?
    var onToolCallCancellation: ((GeminiToolCallCancellation) -> Void)?
    var onReconnected: (() -> Void)?

    private var isConnected = false
    private let session = URLSession.shared
    private var visionTask: Task<Void, Never>?

    /// Same interface as GeminiLiveService — Hermes doesn't need system instructions since
    /// the model is configured server-side, but we accept them for compatibility.
    func configure(systemInstruction: String, toolDeclarations: [[String: Any]]) {
        // Hermes system prompt is configured in Orca Coder settings — no-op here
    }

    func connect() async -> Bool {
        guard OpenGlassConfig.isHermesConfigured else {
            connectionState = .error("Hermes host not configured")
            return false
        }

        connectionState = .connecting

        // Health check
        guard let healthURL = URL(string: "\(OpenGlassConfig.hermesHost)/health") else {
            connectionState = .error("Invalid Hermes URL")
            return false
        }

        do {
            let (data, response) = try await session.data(from: healthURL)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["status"] as? String == "ok" else {
                connectionState = .error("Hermes bridge not healthy")
                return false
            }
        } catch {
            connectionState = .error("Cannot reach Hermes: \(error.localizedDescription)")
            return false
        }

        isConnected = true
        connectionState = .ready
        NSLog("[Hermes] Connected — bridge healthy")
        return true
    }

    func disconnect() {
        visionTask?.cancel()
        visionTask = nil
        isConnected = false
        connectionState = .disconnected
        isModelSpeaking = false
        onToolCall = nil
        onToolCallCancellation = nil
        onReconnected = nil
        NSLog("[Hermes] Disconnected")
    }

    /// Send a video frame to Hermes /api/vision for analysis
    func sendVideoFrame(image: UIImage) {
        guard connectionState == .ready else { return }
        guard let jpegData = image.jpegData(compressionQuality: OpenGlassConfig.videoJPEGQuality) else { return }

        // Don't stack multiple vision requests
        if visionTask != nil { return }

        let base64 = jpegData.base64EncodedString()

        visionTask = Task { [weak self] in
            guard let self else { return }

            do {
                let result = try await self.postVision(base64: base64)
                await MainActor.run {
                    self.handleVisionResponse(result)
                }
            } catch {
                if !Task.isCancelled {
                    NSLog("[Hermes] Vision request failed: \(error.localizedDescription)")
                }
            }

            await MainActor.run {
                self.visionTask = nil
            }
        }
    }

    /// Send audio to Hermes. For now, transcribe locally and send as text dispatch.
    /// Future: add audio endpoint to Hermes bridge.
    func sendAudio(data: Data) {
        // Audio not yet supported — skip for MVP
        // In future: POST audio to Hermes /api/transcribe, get text back
    }

    /// Send a tool response back to Hermes
    func sendToolResponse(_ response: [String: Any]) {
        guard connectionState == .ready else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.postDispatch(json: response)
                await MainActor.run {
                    self.onOutputTranscription?(result)
                    self.isModelSpeaking = false
                    self.onTurnComplete?()
                }
            } catch {
                NSLog("[Hermes] Tool response failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Private HTTP calls

    private func postVision(base64: String) async throws -> [String: Any] {
        guard let url = URL(string: "\(OpenGlassConfig.hermesHost)\(OpenGlassConfig.hermesVisionEndpoint)") else {
            throw NSError(domain: "Hermes", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid vision URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "content-type")
        request.timeoutInterval = 60

        let body: [String: Any] = [
            "image_base64": base64,
            "prompt": "Describe what you see in this image. Be concise and helpful. If you see code, text, or UI, describe it accurately."
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "Hermes", code: (response as? HTTPURLResponse)?.statusCode ?? 500,
                          userInfo: [NSLocalizedDescriptionKey: "Vision request failed: \(body.prefix(200))"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Hermes", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
        }

        return json
    }

    private func postDispatch(json: [String: Any]) async throws -> String {
        guard let url = URL(string: "\(OpenGlassConfig.hermesHost)\(OpenGlassConfig.hermesDispatchEndpoint)") else {
            throw NSError(domain: "Hermes", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid dispatch URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "content-type")
        request.timeoutInterval = 120

        request.httpBody = try JSONSerialization.data(withJSONObject: json)

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "Hermes", code: 4, userInfo: [NSLocalizedDescriptionKey: "Dispatch failed"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = json["status"] as? String, status == "dispatched" else {
            throw NSError(domain: "Hermes", code: 5, userInfo: [NSLocalizedDescriptionKey: "Dispatch not accepted"])
        }

        return "Dispatched to Hermes orchestrator"
    }

    private func handleVisionResponse(_ json: [String: Any]) {
        if let error = json["error"] as? String, !error.isEmpty {
            NSLog("[Hermes] Vision error: \(error)")
            onOutputTranscription?("Vision error: \(error)")
            return
        }

        if let description = json["description"] as? String, !description.isEmpty {
            isModelSpeaking = true
            onOutputTranscription?(description)
            isModelSpeaking = false
            onTurnComplete?()
        }
    }
}
