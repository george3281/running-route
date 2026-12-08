import SwiftUI

/// The app's colors, in one place. Black and white like the logo, plus a light grey for
/// secondary surfaces. Change a color here and every screen follows.
extension Color {
    /// Route lines, markers, primary buttons, icons.
    static let ink = Color.black
    /// Text and symbols on ink, and the app's background.
    static let paper = Color.white
    /// Light grey for fields and panels (search field, "Up next").
    static let surface = Color(.systemGray6)
}
