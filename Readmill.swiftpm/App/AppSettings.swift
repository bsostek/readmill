import Foundation
import Observation

/// User-tunable settings, saved to UserDefaults on every change.
@Observable
final class AppSettings {
    struct Values: Codable, Equatable {
        /// Fraction of measured head bounce to cancel. Below 1 is usually better, because the
        /// eyes' own vestibulo-ocular reflex already cancels part of it.
        var verticalGain = 0.8
        var horizontalGain = 0.5
        /// Extra prediction beyond the moment the next frame is shown. The capture timestamp and
        /// the display link's target time already cover the known delays, so this starts at 0.
        var lookAheadMS = 0.0
        var smoothing = 0.4
        /// Size of the page relative to the screen; the rest is room to move.
        var pageScale = 0.78
        var fontSize = 26.0
        var invertVertical = false
        var invertHorizontal = false
        var rhythmPrediction = true
        var showHUD = true
    }

    var values: Values {
        didSet { save() }
    }

    private static let key = "settings.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Values.self, from: data) {
            values = saved
        } else {
            values = Values()
        }
    }

    func reset() { values = Values() }

    private func save() {
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

// Decoding field by field means a settings file saved by an older version (missing a newer
// field) keeps everything it does have, instead of failing and falling back to all defaults.
// It lives in an extension so the struct keeps its synthesized `init()`.
extension AppSettings.Values {
    enum CodingKeys: String, CodingKey {
        case verticalGain, horizontalGain, lookAheadMS, smoothing, pageScale, fontSize
        case invertVertical, invertHorizontal, rhythmPrediction, showHUD
    }

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, into value: inout T) {
            if let v = try? c.decodeIfPresent(T.self, forKey: key) { value = v }
        }
        read(.verticalGain, into: &verticalGain)
        read(.horizontalGain, into: &horizontalGain)
        read(.lookAheadMS, into: &lookAheadMS)
        read(.smoothing, into: &smoothing)
        read(.pageScale, into: &pageScale)
        read(.fontSize, into: &fontSize)
        read(.invertVertical, into: &invertVertical)
        read(.invertHorizontal, into: &invertHorizontal)
        read(.rhythmPrediction, into: &rhythmPrediction)
        read(.showHUD, into: &showHUD)
    }
}
