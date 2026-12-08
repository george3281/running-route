import SwiftUI

@main
struct RunningRouteApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack { PlanRouteView() }
        }
    }
}
