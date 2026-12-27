import SwiftUI
import UIKit

@main
struct DJILiveBridgeApp: App {
    @StateObject private var destinationStore = DestinationStore()
    @StateObject private var streamSession = StreamSession()

    init() {
        // Нужен UIDevice.batteryLevel для предупреждений о заряде (F-12).
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(destinationStore)
                .environmentObject(streamSession)
        }
    }
}
