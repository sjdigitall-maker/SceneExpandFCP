import SwiftUI

struct WrapperContentView: View {
    @State private var settings: SceneExpandSettings = SharedSettingsStore.shared.load()
    @State private var falKey: String = SharedKeychain.load(account: "fal_api_key") ?? ""
    @State private var geminiKey: String = SharedKeychain.load(account: "gemini_api_key") ?? ""
    @State private var customToken: String = SharedKeychain.load(account: "custom_api_key") ?? ""

    @State private var localHealthy: Bool = false
    @State private var localStatus: String = "Checking..."
    @State private var plateCount: Int = 0
    @State private var cacheBytes: UInt64 = 0
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.expand.vertical")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SceneExpand for Final Cut Pro")
                        .font(.title2.bold())
                    Text("Plugin registered via PlugInKit — find it under Effects → AI Tools → SceneExpand.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Form {
                Section("Local Apple Silicon Engine") {
                    LabeledContent("Worker Status") {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(localHealthy ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(localStatus)
                        }
                    }
                    TextField("Local Worker URL", text: $settings.localServerURL)
                    TextField("Local Model ID", text: $settings.localModelID)
                    Stepper("Steps: \(settings.defaultInferenceSteps)", value: $settings.defaultInferenceSteps, in: 8...50)
                }

                Section("Cloud Models (Optional — Stored in macOS Keychain)") {
                    SecureField("fal.ai API Key (Bria Expand / FLUX Fill Pro)", text: $falKey)
                    SecureField("Gemini API Key (gemini-2.5-flash-image)", text: $geminiKey)
                    TextField("Custom Outpaint Endpoint URL", text: $settings.customEndpointURL)
                    SecureField("Custom Endpoint Bearer Token", text: $customToken)
                }

                Section("Expanded Plate Cache") {
                    LabeledContent("Cached Plates") {
                        Text("\(plateCount) plates (\(ByteCountFormatter.string(fromByteCount: Int64(cacheBytes), countStyle: .file)))")
                    }
                    HStack {
                        Button("Reveal Cache in Finder") {
                            NSWorkspace.shared.open(PlateCache.shared.cacheDirectory)
                        }
                        Spacer()
                        Button("Clear Cache", role: .destructive) {
                            PlateCache.shared.clearAll()
                            refreshStats()
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Refresh Status") { refreshAll() }
                Spacer()
                if let feedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button("Save Settings") { save() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 580, height: 560)
        .onAppear { refreshAll() }
    }

    private func refreshAll() {
        refreshStats()
        Task {
            let res = await OutpaintRouter.checkLocalWorkerHealth()
            await MainActor.run {
                localHealthy = res.healthy
                localStatus = res.detail
            }
        }
    }

    private func refreshStats() {
        plateCount = PlateCache.shared.listRecords().count
        cacheBytes = PlateCache.shared.totalDiskUsageBytes()
    }

    private func save() {
        SharedSettingsStore.shared.save(settings)
        _ = SharedKeychain.save(secret: falKey, account: "fal_api_key")
        _ = SharedKeychain.save(secret: geminiKey, account: "gemini_api_key")
        _ = SharedKeychain.save(secret: customToken, account: "custom_api_key")
        feedback = "Saved!"
        refreshAll()
    }
}
