import Foundation
import Security

/// Shared identifiers and configuration accessible to both the Wrapper App
/// and the FxPlug 4 XPC extension (.pluginkit).
public enum SceneExpandConstants {
    /// Update this to match your Apple Developer Team / App Group in Signing & Capabilities.
    public static let appGroupID = "group.com.sceneexpand.fcp"
    public static let keychainService = "com.sceneexpand.fcp.credentials"
    public static let pluginBundleID = "com.sceneexpand.fcp.app.pluginkit"
    public static let defaultLocalEndpoint = "http://127.0.0.1:48912"
    public static let cacheFolderName = "ExpandedPlates"
}

/// Available outpainting backends selectable directly in FCP's Inspector.
public enum OutpaintBackend: Int, CaseIterable, Codable, Sendable {
    case localAppleSilicon = 0
    case falBriaExpand = 1
    case falFluxFillPro = 2
    case geminiImage = 3
    case customEndpoint = 4

    public var displayName: String {
        switch self {
        case .localAppleSilicon: return "Local (Apple Silicon)"
        case .falBriaExpand: return "Cloud: Bria Expand (fal.ai)"
        case .falFluxFillPro: return "Cloud: FLUX Fill Pro (fal.ai)"
        case .geminiImage: return "Cloud: Gemini Outpaint"
        case .customEndpoint: return "Custom Endpoint (Local/Cloud)"
        }
    }

    public var requiresCloudAPIKey: Bool {
        switch self {
        case .localAppleSilicon, .customEndpoint: return false
        case .falBriaExpand, .falFluxFillPro, .geminiImage: return true
        }
    }

    public var keychainAccount: String? {
        switch self {
        case .falBriaExpand, .falFluxFillPro: return "fal_api_key"
        case .geminiImage: return "gemini_api_key"
        case .customEndpoint: return "custom_api_key"
        case .localAppleSilicon: return nil
        }
    }
}

/// Persistent user settings shared across the Wrapper App and FxPlug extension.
public struct SceneExpandSettings: Codable, Sendable {
    public var localServerURL: String
    public var customEndpointURL: String
    public var localModelID: String
    public var defaultInferenceSteps: Int
    public var defaultGuidanceScale: Double

    public static let `default` = SceneExpandSettings(
        localServerURL: SceneExpandConstants.defaultLocalEndpoint,
        customEndpointURL: "http://127.0.0.1:8188/outpaint",
        localModelID: "diffusers/stable-diffusion-xl-1.0-inpainting-0.1",
        defaultInferenceSteps: 25,
        defaultGuidanceScale: 7.5
    )
}

/// Thread-safe shared settings store backed by App Group UserDefaults (with standard fallback).
public final class SharedSettingsStore: @unchecked Sendable {
    public static let shared = SharedSettingsStore()

    private let defaults: UserDefaults
    private let settingsKey = "SceneExpandSettings.v1"

    private init() {
        self.defaults = UserDefaults(suiteName: SceneExpandConstants.appGroupID) ?? .standard
    }

    public func load() -> SceneExpandSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(SceneExpandSettings.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save(_ settings: SceneExpandSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
    }
}

/// Minimal macOS Keychain wrapper for storing Cloud API keys securely.
public enum SharedKeychain {
    public static func save(secret: String, account: String) -> Bool {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return false }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SceneExpandConstants.keychainService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        if trimmed.isEmpty { return true }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SceneExpandConstants.keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SceneExpandConstants.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            return nil
        }
        return str
    }
}
