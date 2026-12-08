import MapKit
import SwiftUI

/// Seconds per mile, used for the plan screen's time estimate until a run is saved.
let defaultPace = 522.0  // 8:42
let lastPaceKey = "lastPaceSecondsPerMile"

/// A quick look at the run once it ends. Only its pace is saved, for the next estimate; Strava keeps the record.
struct RunSummaryView: View {
    let tracker: RunTracker
    var onDone: () -> Void

    var body: some View {
        let seconds = tracker.elapsed(at: .now)
        let miles = tracker.traveledMeters / metersPerMile
        VStack(alignment: .leading, spacing: 24) {
            ScreenTitle(tracker.route.name.isEmpty ? "Your run" : tracker.route.name)

            Map {
                MapPolyline(coordinates: tracker.track.map(\.location.coordinate))
                    .stroke(Color.ink, style: StrokeStyle(lineWidth: 5, lineJoin: .round))
            }
            .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
            .frame(maxHeight: .infinity)
            .clipShape(.rect(cornerRadius: 20))
            .allowsHitTesting(false)

            StatsRow(stats: [
                Stat(label: "Distance", value: miles.formatted(.number.precision(.fractionLength(2))), unit: "mi"),
                Stat(label: "Time", value: clock(seconds), unit: "elapsed"),
                Stat(label: "Avg pace", value: clock(miles > 0.05 ? seconds / miles : nil), unit: "min / mi"),
            ])

            Button(action: onDone) {
                Text("Done")
                    .font(.title3.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .foregroundStyle(Color.paper)
                    .background(Color.ink, in: .rect(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 24)
        .onAppear {
            // Skip runs too short or too odd to say anything about your pace (ended by accident, GPS trouble).
            let pace = seconds / miles
            if miles >= 0.25, (180...1200).contains(pace) { UserDefaults.standard.set(pace, forKey: lastPaceKey) }
        }
    }
}
