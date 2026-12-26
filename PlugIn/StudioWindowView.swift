import AppKit
import SwiftUI

/// Native SwiftUI Studio window presented inside Final Cut Pro via `FxRemoteWindowAPI`
/// when the editor clicks "Open Studio & Cloud Setup..." in the Inspector.
public struct StudioWindowView: View {
    public let currentPlateID: String
    public let onSelectPlate: (ExpandedPlateRecord) -> Void
    public let onRequestExpand: (OutpaintBackend, String) -> Void

    @State private var selectedTab: Int = 0
    @State private var records: [ExpandedPlateRecord] = []
    @State private var localHealthText: String = "Checking local worker..."
    @State private var localHealthy: Bool = false

    @State private var settings: SceneExpandSettings = SharedSettingsStore.shared.load()
    @State private var falAPIKey: String = SharedKeychain.load(account: "fal_api_key") ?? ""
    @State private var geminiAPIKey: String = SharedKeychain.load(account: "gemini_api_key") ?? ""
    @State private var customToken: String = SharedKeychain.load(account: "custom_api_key") ?? ""
    @State private var saveBanner: String?

    public init(
        currentPlateID: String,
        onSelectPlate: @escaping (ExpandedPlateRecord) -> Void,
        onRequestExpand: @escaping (OutpaintBackend, String) -> Void
    ) {
        self.currentPlateID = currentPlateID
        self.onSelectPlate = onSelectPlate
        self.onRequestExpand = onRequestExpand
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            Picker("", selection: $selectedTab) {
                Text("Variations").tag(0)
                Text("Local Engine").tag(1)
                Text("Cloud Models").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(12)

            Group {
                switch selectedTab {
                case 0: variationsTab
                case 1: localEngineTab
                default: cloudModelsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 540, height: 480)
        .onAppear {
            refreshState()
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("SceneExpand Studio")
                    .font(.headline)
                Text("Local Apple Silicon + Cloud Outpainting for Final Cut Pro")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(localHealthy ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(localHealthy ? "Local Online" : "Local Offline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var variationsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            if records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.expand.vertical")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("No Expanded Plates Yet")
                        .font(.headline)
                    Text("Click \"Expand Scene\" in the Final Cut Pro Inspector to generate your first 9:16 scene extension.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12)], spacing: 12) {
                        ForEach(records) { record in
                            VariationCard(
                                record: record,
                                isSelected: record.id == currentPlateID,
                                onSelect: { onSelectPlate(record) },
                                onDelete: {
                                    PlateCache.shared.delete(id: record.id)
                                    MetalRenderer.shared.invalidatePlateTexture(id: record.id)
                                    records = PlateCache.shared.listRecords()
                                }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var localEngineTab: some View {
        Form {
            Section("Local Apple Silicon Worker") {
                LabeledContent("Status") {
                    Text(localHealthText)
                        .foregroundStyle(localHealthy ? .green : .orange)
                }
                TextField("Worker URL", text: $settings.localServerURL)
                TextField("Hugging Face Inpaint Model", text: $settings.localModelID)
                Stepper("Inference Steps: \(settings.defaultInferenceSteps)", value: $settings.defaultInferenceSteps, in: 8...50)
                HStack {
                    Text("Guidance Scale: \(settings.defaultGuidanceScale, specifier: "%.1f")")
                    Slider(value: $settings.defaultGuidanceScale, in: 1.0...12.0, step: 0.5)
                }
            }
            HStack {
                Button("Check Connection") { refreshHealth() }
                Spacer()
                Button("Save Local Settings") { saveAllSettings() }
                    .buttonStyle(.borderedProminent)
            }
            if let banner = saveBanner {
                Text(banner).font(.caption).foregroundStyle(.green)
            }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 8)
    }

    private var cloudModelsTab: some View {
        Form {
            Section("fal.ai (Bria Expand & FLUX Fill Pro)") {
                SecureField("fal.ai API Key", text: $falAPIKey)
                Text("Fast 1-frame high-res outpainting (~2s per clip). Stored securely in macOS Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Google Gemini (gemini-2.5-flash-image)") {
                SecureField("Gemini API Key", text: $geminiAPIKey)
            }
            Section("Custom Endpoint (ComfyUI / Self-Hosted GPU)") {
                TextField("Endpoint URL", text: $settings.customEndpointURL)
                SecureField("Optional Bearer Token", text: $customToken)
            }
            HStack {
                Spacer()
                Button("Save Credentials & Endpoints") { saveAllSettings() }
                    .buttonStyle(.borderedProminent)
            }
            if let banner = saveBanner {
                Text(banner).font(.caption).foregroundStyle(.green)
            }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 8)
    }

    private func refreshState() {
        records = PlateCache.shared.listRecords()
        refreshHealth()
    }

    private func refreshHealth() {
        Task {
            let result = await OutpaintRouter.checkLocalWorkerHealth()
            await MainActor.run {
                localHealthy = result.healthy
                localHealthText = result.detail
            }
        }
    }

    private func saveAllSettings() {
        SharedSettingsStore.shared.save(settings)
        _ = SharedKeychain.save(secret: falAPIKey, account: "fal_api_key")
        _ = SharedKeychain.save(secret: geminiAPIKey, account: "gemini_api_key")
        _ = SharedKeychain.save(secret: customToken, account: "custom_api_key")
        saveBanner = "Saved to shared settings & Keychain."
        refreshHealth()
    }
}

private struct VariationCard: View {
    let record: ExpandedPlateRecord
    let isSelected: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                if let cg = PlateCache.shared.loadImage(for: record.id) {
                    Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(height: 150)
                        .clipped()
                        .cornerRadius(6)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 150)
                }
                Button(action: onDelete) {
                    Image(systemName: "trash.circle.fill")
                        .foregroundStyle(.white, .black.opacity(0.65))
                }
                .buttonStyle(.plain)
                .padding(6)
            }

            Text(record.backend.displayName)
                .font(.caption2)
                .fontWeight(.semibold)
                .lineLimit(1)
            Text("Seed \(record.seed)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}
