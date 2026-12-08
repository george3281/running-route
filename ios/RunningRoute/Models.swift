import CoreLocation
import Foundation

struct LatLng: Codable, Hashable {
    var lat: Double
    var lng: Double
}

struct PathPoint: Codable, Hashable {
    var lat: Double
    var lng: Double
    var eleFt: Double?
}

struct Waypoint: Codable, Hashable {
    var label: String?  // nil = start
    var title: String
    var subtitle: String
    var lat: Double
    var lng: Double
}

enum Turn: String, Codable, Hashable {
    case left, right, straight, uturn, arrive  // arrive: back at the start, the end of the route

    var symbol: String {
        switch self {
        case .left: "arrow.turn.up.left"
        case .right: "arrow.turn.up.right"
        case .straight: "arrow.up"
        case .uturn: "arrow.uturn.down"
        case .arrive: "flag.checkered"
        }
    }

    var instruction: String {
        switch self {
        case .left: "Turn left"
        case .right: "Turn right"
        case .straight: "Continue straight"
        case .uturn: "Turn around"
        case .arrive: "Finish"
        }
    }
}

/// A maneuver at (lat, lng). distanceFt is how far it is from the previous maneuver.
struct Step: Codable, Hashable {
    var turn: Turn
    var road: String
    var distanceFt: Double
    var lat: Double
    var lng: Double
}

struct Route: Codable, Hashable {
    var name: String
    var distanceMi: Double
    var elevationGainFt: Double?
    var path: [PathPoint]
    var waypoints: [Waypoint]
    var steps: [Step]
}

struct TrackPoint: Codable, Hashable {
    var lat: Double
    var lng: Double
    var eleFt: Double
    var t: Date
}

// MARK: - Geometry and formatting

let metersPerMile = 1609.344
let feetPerMeter = 3.28084

extension PathPoint { var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) } }
extension Waypoint { var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) } }
extension Step { var location: CLLocation { CLLocation(latitude: lat, longitude: lng) } }
extension LatLng { init(_ c: CLLocationCoordinate2D) { self.init(lat: c.latitude, lng: c.longitude) } }

extension TrackPoint {
    var location: CLLocation {
        CLLocation(coordinate: .init(latitude: lat, longitude: lng), altitude: eleFt / feetPerMeter,
                   horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: t)
    }
}

extension [TrackPoint] {
    var meters: Double {
        zip(self, dropFirst()).reduce(0) { $0 + $1.0.location.distance(from: $1.1.location) }
    }
}

/// Sums climbs, ignoring wiggles under `threshold` ft so GPS altitude noise doesn't inflate it.
func elevationGain(_ feet: [Double], threshold: Double = 6) -> Double {
    guard var low = feet.first else { return 0 }
    var gain = 0.0
    for x in feet {
        if x - low >= threshold {
            gain += x - low
            low = x
        } else if x < low {
            low = x
        }
    }
    return gain
}

/// "8:42", "1:02:03", or "--:--" when there's nothing to show.
func clock(_ seconds: Double?) -> String {
    guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--" }
    let s = Int(seconds.rounded())
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

func feet(_ ft: Double) -> String {
    ft.formatted(.number.precision(.fractionLength(0))) + " ft"
}
