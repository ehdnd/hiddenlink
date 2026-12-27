import SwiftUI

@main
struct HiddenLinkApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var lab = LabModel()

    var body: some Scene {
        WindowGroup {
            if CommandLine.arguments.contains("-lab") {  // 시험할 때만
                NavigationStack { LabView(model: lab) }
            } else {
                ContentView(model: model)
            }
        }
    }
}
