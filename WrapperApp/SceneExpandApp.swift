import SwiftUI

/// Host wrapper macOS application required by PlugInKit to register the embedded
/// `SceneExpandPlugIn.pluginkit` extension with Final Cut Pro and Apple Motion.
@main
struct SceneExpandApp: App {
    var body: some Scene {
        WindowGroup("SceneExpand for Final Cut Pro") {
            WrapperContentView()
        }
        .windowResizability(.contentSize)
    }
}
