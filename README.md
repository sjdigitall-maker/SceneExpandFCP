# SceneExpand for Final Cut Pro (FxPlug 4 + Metal + Local/Cloud AI)

An Inspector-native Final Cut Pro effect that expands 16:9 footage inside 9:16 (or any aspect ratio) timelines using either a **local Apple Silicon outpainting model** or an optional **Cloud API model** (fal.ai Bria Expand / FLUX Fill Pro, Google Gemini, or a custom endpoint).

Once a background plate is generated, compositing runs at **60fps on Metal** with:
- Automatic letterbox/pillarbox black-bar detection
- Live border exposure & color temperature tracking (eliminates seams during auto-exposure / monitor flicker)
- Live animated camera sensor grain matched to the expanded area
- Smooth feathered seams & optional caption-safe edge blur
- Native SwiftUI **SceneExpand Studio** window (`FxRemoteWindowAPI`) for browsing variations and configuring Local/Cloud engines

---

## Project Structure

```text
SceneExpandFCP/
├── project.yml                         # XcodeGen spec (builds .xcodeproj in 1 command)
├── Shared/
│   ├── SharedConfig.swift              # App Group settings, backend enum, Keychain helper
│   ├── PlateCache.swift                # Disk + memory cache for expanded PNG plates & metadata
│   └── OutpaintEngine.swift            # Local HTTP + fal.ai (Bria/FLUX) + Gemini + Custom engines
├── PlugIn/
│   ├── main.swift                      # FxPlug 4 XPC entry point
│   ├── SceneExpandPlugIn.swift         # FxTileableEffect + Inspector parameters + async pipeline
│   ├── SceneExpandParameters.swift     # Stable FxPlug parameter IDs & render state
│   ├── StudioWindowView.swift          # SwiftUI Studio window inside FCP (FxRemoteWindowAPI)
│   ├── Info.plist                      # PlugInKit / ProPlug registration metadata
│   ├── SceneExpandPlugIn.entitlements
│   └── Rendering/
│       ├── SceneExpandShaders.metal    # Border stats compute kernel + 60fps Metal compositor
│       ├── MetalRenderer.swift         # Thread-safe GPU pipeline & plate texture cache
│       └── FrameUtilities.swift        # IOSurface -> CGImage, black-bar detection, mask builder
├── WrapperApp/
│   ├── SceneExpandApp.swift            # Host app required by macOS PlugInKit
│   ├── WrapperContentView.swift        # Settings, Keychain API keys, worker status, cache manager
│   ├── Info.plist
│   └── SceneExpand.entitlements
└── LocalWorker/
    ├── server.py                       # Apple Silicon MPS Diffusers outpainting server
    ├── requirements.txt
    └── start_local_worker.sh           # One-command venv + server launcher
```

---

## Build & Run on macOS

### 1. Prerequisites
- **macOS 14+** on Apple Silicon (M1/M2/M3/M4)
- **Xcode 16+**
- **Apple FxPlug 4 SDK** (download from Apple Developer Downloads; installs `FxPlug.framework` and `PluginManager.framework` into `/Library/Frameworks`)
- **XcodeGen** (`brew install xcodegen`) — or create an Xcode FxPlug 4 template project and drag the source folders in.

### 2. Generate & Build in Xcode
```bash
cd SceneExpandFCP
xcodegen generate
open SceneExpandFCP.xcodeproj
```
1. Select your **Development Team** under Signing & Capabilities for both `SceneExpand` and `SceneExpandPlugIn` (and make sure the App Group matches `SceneExpandConstants.appGroupID` in `Shared/SharedConfig.swift`).
2. Select the **SceneExpand** scheme and press **Run (`Cmd+R`)** once. Launching the Wrapper App registers `SceneExpandPlugIn.pluginkit` with macOS PlugInKit.
3. Open **Final Cut Pro** → **Effects Browser** → **AI Tools** → **SceneExpand**.

### 3. Start the Local Apple Silicon Engine (Optional if using Cloud)
```bash
cd LocalWorker
chmod +x start_local_worker.sh
./start_local_worker.sh
```
The first run downloads the SDXL Inpainting weights (`diffusers/stable-diffusion-xl-1.0-inpainting-0.1`) and serves on `http://127.0.0.1:48912`. You can also point `SCENE_EXPAND_MODEL` to any Hugging Face inpainting model (such as `black-forest-labs/FLUX.1-Fill-dev`).

### 4. Using Cloud Models
Click **Open Studio & Cloud Setup...** in FCP's Inspector (or open the `SceneExpand` wrapper app) and paste your API key for:
- **fal.ai** (`Bria Expand` or `FLUX Fill Pro`)
- **Google Gemini** (`gemini-2.5-flash-image`)
- **Custom Endpoint** (any local ComfyUI bridge or self-hosted server accepting the JSON schema in `LocalWorker/server.py`)

---

## Using Inside Final Cut Pro (16:9 → 9:16)

> **Important FCP Canvas Tip:** When you drop a 16:9 clip directly into a 9:16 timeline (`Spatial Conform: Fit`), FCP clips standard Video Effects to the 16:9 source clip bounds. To let SceneExpand paint into the full 9:16 black bars, either:
> 1. **Wrap the clip in a 9:16 Compound Clip (`Option+G`)** matching your vertical project resolution and drop **SceneExpand** onto the Compound Clip, **or**
> 2. Place **SceneExpand** on an **Adjustment Clip** above your 16:9 clip (or wrap the FxPlug in a Motion `.moef` Effect template).

Then in the Inspector:
1. Scrub to a clean frame of your clip.
2. Optionally tweak **Framing → Vertical Offset** to position your 16:9 frame.
3. Choose **Local (Apple Silicon)** or a **Cloud** engine, enter an optional prompt, and click **Expand Scene**.
4. Fine-tune **Seam Feather**, **Live Exposure Match**, **Live Color Match**, **Live Camera Grain**, and **Expanded Edge Blur**.
