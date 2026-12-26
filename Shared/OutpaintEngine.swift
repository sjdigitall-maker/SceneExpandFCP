import CoreGraphics
import Foundation

public struct OutpaintRequest: Sendable {
    public let sourceImage: CGImage
    public let maskImage: CGImage
    public let activeRect: ExpandedPlateRecord.NormalizedRect
    public let prompt: String
    public let seed: UInt64
    public let steps: Int
    public let guidanceScale: Double

    public init(
        sourceImage: CGImage,
        maskImage: CGImage,
        activeRect: ExpandedPlateRecord.NormalizedRect,
        prompt: String,
        seed: UInt64,
        steps: Int = 25,
        guidanceScale: Double = 7.5
    ) {
        self.sourceImage = sourceImage
        self.maskImage = maskImage
        self.activeRect = activeRect
        self.prompt = prompt
        self.seed = seed
        self.steps = steps
        self.guidanceScale = guidanceScale
    }
}

public enum OutpaintError: LocalizedError {
    case encodingFailed
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case serverError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Could not encode source frame or mask to PNG."
        case .missingAPIKey(let provider):
            return "Missing \(provider) API key. Open SceneExpand Studio to add your key."
        case .invalidEndpoint(let url):
            return "Invalid endpoint URL: \(url)"
        case .serverError(let code, let body):
            return "Outpaint service returned HTTP \(code): \(body)"
        case .invalidResponse(let msg):
            return "Invalid outpaint response: \(msg)"
        }
    }
}

public protocol OutpaintEngine: Sendable {
    func expand(_ request: OutpaintRequest) async throws -> CGImage
}

/// Routes expansion requests to whichever engine the user selected in FCP's Inspector.
public enum OutpaintRouter {
    public static func engine(for backend: OutpaintBackend) throws -> any OutpaintEngine {
        let settings = SharedSettingsStore.shared.load()
        switch backend {
        case .localAppleSilicon:
            return LocalHTTPOutpaintEngine(
                endpointString: "\(settings.localServerURL)/v1/outpaint",
                bearerToken: nil,
                modelID: settings.localModelID
            )
        case .falBriaExpand:
            guard let key = SharedKeychain.load(account: "fal_api_key") else {
                throw OutpaintError.missingAPIKey("fal.ai")
            }
            return FalOutpaintEngine(apiKey: key, mode: .briaExpand)
        case .falFluxFillPro:
            guard let key = SharedKeychain.load(account: "fal_api_key") else {
                throw OutpaintError.missingAPIKey("fal.ai")
            }
            return FalOutpaintEngine(apiKey: key, mode: .fluxFillPro)
        case .geminiImage:
            guard let key = SharedKeychain.load(account: "gemini_api_key") else {
                throw OutpaintError.missingAPIKey("Gemini")
            }
            return GeminiOutpaintEngine(apiKey: key)
        case .customEndpoint:
            let token = SharedKeychain.load(account: "custom_api_key")
            return LocalHTTPOutpaintEngine(
                endpointString: settings.customEndpointURL,
                bearerToken: token,
                modelID: settings.localModelID
            )
        }
    }

    /// Checks whether the local Apple Silicon outpaint worker is reachable.
    public static func checkLocalWorkerHealth() async -> (healthy: Bool, detail: String) {
        let settings = SharedSettingsStore.shared.load()
        guard let url = URL(string: "\(settings.localServerURL)/health") else {
            return (false, "Invalid local URL")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return (false, "Local worker not responding")
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let device = json["device"] as? String,
               let model = json["model_id"] as? String {
                return (true, "Online (\(device)) — \(model)")
            }
            return (true, "Online")
        } catch {
            return (false, "Offline (start LocalWorker/start_local_worker.sh)")
        }
    }
}

// MARK: - 1. Local Apple Silicon Worker (and Custom HTTP Endpoint)

public struct LocalHTTPOutpaintEngine: OutpaintEngine {
    public let endpointString: String
    public let bearerToken: String?
    public let modelID: String

    private struct Payload: Encodable {
        let image_base64: String
        let mask_base64: String
        let prompt: String
        let negative_prompt: String
        let seed: UInt64
        let steps: Int
        let guidance_scale: Double
        let width: Int
        let height: Int
        let model_id: String
    }

    private struct ResponseBody: Decodable {
        let image_base64: String
    }

    public func expand(_ request: OutpaintRequest) async throws -> CGImage {
        guard let url = URL(string: endpointString) else {
            throw OutpaintError.invalidEndpoint(endpointString)
        }
        guard let imgData = FrameUtilities.pngData(from: request.sourceImage),
              let maskData = FrameUtilities.pngData(from: request.maskImage) else {
            throw OutpaintError.encodingFailed
        }

        let effectivePrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "seamless natural continuation of the surrounding room, lighting, camera lens depth of field, photorealistic film still, matching texture and grain"
            : request.prompt

        let payload = Payload(
            image_base64: imgData.base64EncodedString(),
            mask_base64: maskData.base64EncodedString(),
            prompt: effectivePrompt,
            negative_prompt: "black bars, letterbox, border, frame, watermark, text, logo, distorted anatomy, blurry seam",
            seed: request.seed,
            steps: request.steps,
            guidance_scale: request.guidanceScale,
            width: request.sourceImage.width,
            height: request.sourceImage.height,
            model_id: modelID
        )

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 300
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = bearerToken, !token.isEmpty {
            urlReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        urlReq.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: urlReq)
        guard let http = response as? HTTPURLResponse else {
            throw OutpaintError.invalidResponse("Non-HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw OutpaintError.serverError(http.statusCode, msg)
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        guard let outData = Data(base64Encoded: decoded.image_base64),
              let outImage = FrameUtilities.cgImage(from: outData) else {
            throw OutpaintError.invalidResponse("Could not decode output PNG from local worker.")
        }

        return FrameUtilities.resize(
            outImage,
            width: request.sourceImage.width,
            height: request.sourceImage.height
        ) ?? outImage
    }
}

// MARK: - 2. Cloud: fal.ai (Bria Expand & FLUX Fill Pro)

public struct FalOutpaintEngine: OutpaintEngine {
    public enum Mode: Sendable {
        case briaExpand
        case fluxFillPro

        var endpoint: String {
            switch self {
            case .briaExpand: return "https://fal.run/fal-ai/bria/expand"
            case .fluxFillPro: return "https://fal.run/fal-ai/flux-pro/v1/fill"
            }
        }
    }

    public let apiKey: String
    public let mode: Mode

    public func expand(_ request: OutpaintRequest) async throws -> CGImage {
        guard let url = URL(string: mode.endpoint) else {
            throw OutpaintError.invalidEndpoint(mode.endpoint)
        }
        guard let imgData = FrameUtilities.pngData(from: request.sourceImage),
              let maskData = FrameUtilities.pngData(from: request.maskImage) else {
            throw OutpaintError.encodingFailed
        }

        let imageDataURI = "data:image/png;base64,\(imgData.base64EncodedString())"
        let maskDataURI = "data:image/png;base64,\(maskData.base64EncodedString())"

        let effectivePrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Seamless photographic continuation of the scene, matching camera lens perspective, lighting, and studio environment"
            : request.prompt

        let bodyDict: [String: Any]
        switch mode {
        case .briaExpand:
            let origW = Int(round(Float(request.sourceImage.width) * (request.activeRect.maxX - request.activeRect.minX)))
            let origH = Int(round(Float(request.sourceImage.height) * (request.activeRect.maxY - request.activeRect.minY)))
            let origX = Int(round(Float(request.sourceImage.width) * request.activeRect.minX))
            let origY = Int(round(Float(request.sourceImage.height) * request.activeRect.minY))
            bodyDict = [
                "image_url": imageDataURI,
                "canvas_size": [request.sourceImage.width, request.sourceImage.height],
                "original_image_size": [max(16, origW), max(16, origH)],
                "original_image_location": [origX, origY],
                "prompt": effectivePrompt,
                "seed": Int(request.seed % UInt64(Int32.max))
            ]
        case .fluxFillPro:
            bodyDict = [
                "image_url": imageDataURI,
                "mask_url": maskDataURI,
                "prompt": effectivePrompt,
                "seed": Int(request.seed % UInt64(Int32.max)),
                "output_format": "png",
                "safety_tolerance": "5"
            ]
        }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 180
        urlReq.setValue("Key \(apiKey)", forHTTPHeaderField: "Authorization")
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: bodyDict)

        let (data, response) = try await URLSession.shared.data(for: urlReq)
        guard let http = response as? HTTPURLResponse else {
            throw OutpaintError.invalidResponse("Non-HTTP response from fal.ai.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OutpaintError.serverError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        // fal.ai returns either {"image": {"url": ...}} or {"images": [{"url": ...}]}
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OutpaintError.invalidResponse("Unexpected JSON structure from fal.ai.")
        }
        let imageURLString: String?
        if let single = json["image"] as? [String: Any], let u = single["url"] as? String {
            imageURLString = u
        } else if let arr = json["images"] as? [[String: Any]], let u = arr.first?["url"] as? String {
            imageURLString = u
        } else {
            imageURLString = nil
        }

        guard let finalURLStr = imageURLString, let finalURL = URL(string: finalURLStr) else {
            throw OutpaintError.invalidResponse("No output image URL returned by fal.ai.")
        }

        let (imgBytes, _) = try await URLSession.shared.data(from: finalURL)
        guard let cgImage = FrameUtilities.cgImage(from: imgBytes) else {
            throw OutpaintError.invalidResponse("Could not decode image downloaded from fal.ai.")
        }
        return FrameUtilities.resize(
            cgImage,
            width: request.sourceImage.width,
            height: request.sourceImage.height
        ) ?? cgImage
    }
}

// MARK: - 3. Cloud: Google Gemini Image Outpaint

public struct GeminiOutpaintEngine: OutpaintEngine {
    public let apiKey: String
    public let model: String = "gemini-2.5-flash-image"

    public func expand(_ request: OutpaintRequest) async throws -> CGImage {
        let endpoint = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
        guard let url = URL(string: endpoint) else {
            throw OutpaintError.invalidEndpoint(endpoint)
        }
        guard let imgData = FrameUtilities.pngData(from: request.sourceImage) else {
            throw OutpaintError.encodingFailed
        }

        let userHint = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = """
        Outpaint and naturally extend this video frame to fill all black letterbox/pillarbox regions.
        Keep the original central video pixels untouched in position, lighting, color grading, and lens perspective.
        Remove all black bars completely so the scene fills the entire frame seamlessly.
        \(userHint.isEmpty ? "" : "Scene guidance: \(userHint)")
        """

        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": instruction],
                        [
                            "inline_data": [
                                "mime_type": "image/png",
                                "data": imgData.base64EncodedString()
                            ]
                        ]
                    ]
                ]
            ],
            "generationConfig": [
                "responseModalities": ["IMAGE"]
            ]
        ]

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 180
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: urlReq)
        guard let http = response as? HTTPURLResponse else {
            throw OutpaintError.invalidResponse("Non-HTTP response from Gemini.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OutpaintError.serverError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw OutpaintError.invalidResponse("Unexpected Gemini response format.")
        }

        for part in parts {
            let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any])
            if let b64 = inline?["data"] as? String,
               let bytes = Data(base64Encoded: b64),
               let cgImage = FrameUtilities.cgImage(from: bytes) {
                return FrameUtilities.resize(
                    cgImage,
                    width: request.sourceImage.width,
                    height: request.sourceImage.height
                ) ?? cgImage
            }
        }

        throw OutpaintError.invalidResponse("Gemini response contained no image bytes.")
    }
}
