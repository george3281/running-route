import CoreLocation
import Foundation

/// Every call to the Go server goes through here.
@MainActor
enum API {
    // Your Mac's name on the local network, so your phone can reach `go run .` on the same Wi-Fi.
    // Switch to the Cloud Run https URL once the server is deployed.
    static let baseURL = URL(string: "http://MacBook-Pro-2.local:8080")!
    static let apiKey = "dev-key"  // TODO(backend): matches the server's API key check

    /// Feature flag for the climb: true asks your Go server's POST /elevation (needs it running),
    /// false has the app ask Open-Meteo itself, so it works anywhere with no server.
    static let elevationFromServer = false

    /// The total climb along a path. This one is real, not a placeholder.
    static func elevation(of path: [PathPoint]) async throws -> ElevationResult {
        guard elevationFromServer else { return try await elevationFromOpenMeteo(path) }
        // Short timeout: the plan screen's stats wait for this, so don't hang if the server is off.
        return try await send("POST", "/elevation", body: ["path": path.map { LatLng(lat: $0.lat, lng: $0.lng) }], timeout: 4)
    }

    struct ElevationResult: Codable {
        var gainFt: Double
    }

    /// The same steps as the Go server's /elevation: thin the path to a point every 30 m, get their
    /// heights from Open-Meteo 100 at a time, then add up the climbs.
    private static func elevationFromOpenMeteo(_ path: [PathPoint]) async throws -> ElevationResult {
        guard !path.isEmpty else { throw URLError(.badURL) }  // like the server's 400: shows "–"
        var points: [PathPoint] = []
        for (i, p) in path.enumerated() {
            // Keep the first and last points, and any point at least 30 m from the last one kept.
            if let last = points.last, i < path.count - 1,
               CLLocation(latitude: last.lat, longitude: last.lng).distance(from: CLLocation(latitude: p.lat, longitude: p.lng)) < 30 {
                continue
            }
            points.append(p)
        }
        var meters: [Double] = []
        for start in stride(from: 0, to: points.count, by: 100) {
            let chunk = points[start..<min(start + 100, points.count)]
            var url = URLComponents(string: "https://api.open-meteo.com/v1/elevation")!
            url.queryItems = [
                URLQueryItem(name: "latitude", value: chunk.map { String(format: "%.5f", $0.lat) }.joined(separator: ",")),
                URLQueryItem(name: "longitude", value: chunk.map { String(format: "%.5f", $0.lng) }.joined(separator: ",")),
            ]
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url.url!, timeoutInterval: 4))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let heights = try JSONDecoder().decode(OpenMeteoResponse.self, from: data).elevation
            guard heights.count == chunk.count else { throw URLError(.badServerResponse) }
            meters += heights
        }
        return ElevationResult(gainFt: elevationGain(meters.map { $0 * feetPerMeter }))
    }

    private struct OpenMeteoResponse: Decodable {
        var elevation: [Double]  // meters, one per point
    }

    // MARK: - Request helper

    private static func send<Response: Decodable>(
        _ method: String, _ path: String, body: (any Encodable)? = nil, timeout: TimeInterval = 60
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try decoder.decode(Response.self, from: data)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
