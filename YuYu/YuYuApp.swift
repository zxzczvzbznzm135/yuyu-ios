import SwiftUI

@main
struct YuYuApp: App {
    @StateObject private var store = CourseStore()
    @StateObject private var presetStore = SchedulePresetStore()

    init() {
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(presetStore)
                .applyAppTheme()
                .autoUpdateCheck()
                .onAppear {
                    WidgetDataWriter.publish(from: store, presetStore: presetStore)
                }
        }
    }
}
