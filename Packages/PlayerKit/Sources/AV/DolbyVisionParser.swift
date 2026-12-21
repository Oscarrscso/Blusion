import Foundation

/// Reads the Dolby Vision decoder configuration record (the body of an MP4 dvcC/dvvC atom).
/// Parsing this record does not decode or tone-map Dolby Vision or identify Profile 7 FEL versus MEL.
public struct DolbyVisionConfiguration: Equatable, Sendable {
    public let profile: Int
    public let level: Int
    public let hasEnhancementLayer: Bool
    public let compatibilityID: Int

    /// Atoms always contain a 24-byte DOVIDecoderConfigurationRecord. Never read past truncated data.
    public init?(record: Data) {
        guard record.count >= 24 else { return nil }
        let bytes = Array(record.prefix(5))
        guard bytes[0] == 1 else { return nil }
        let profile = Int(bytes[2] >> 1)
        let level = Int((bytes[2] & 1) << 5 | bytes[3] >> 3)
        guard [5, 7, 8].contains(profile), level > 0 else { return nil }
        // Without a base layer there is no picture to play.
        guard bytes[3] & 1 != 0 else { return nil }
        self.profile = profile
        self.level = level
        self.hasEnhancementLayer = bytes[3] & 2 != 0
        self.compatibilityID = Int(bytes[4] >> 4)
    }

    /// The sample-description atom payload, without its eight-byte MP4 box header.
    public static func parse(atomPayloads: [String: Data]) -> Self? {
        for key in ["dvcC", "dvvC"] {
            if let payload = atomPayloads[key], let configuration = Self(record: payload) { return configuration }
        }
        return nil
    }

    public var label: String {
        var text = "Dolby Vision Profile \(profile) (level \(level))"
        if profile == 8 {
            if compatibilityID == 1 { text += " · 8.1" }
            if compatibilityID == 4 { text += " · 8.4" }
        }
        if profile == 7 && hasEnhancementLayer { text += " · dual layer" }
        return text
    }

    /// Do not present base-layer playback or enhanced rendering as verified by parsing alone.
    public var macPlaybackNote: String {
        switch profile {
        case 5:
            "Profile 5 has no HDR10/HLG fallback. macOS Dolby Vision playback requires a supported decoder and container."
        case 7:
            "Profile 7 carries an HDR10 base layer. AVPlayer does not reconstruct its enhancement layer; FEL versus MEL is not known from this record."
        default:
            switch compatibilityID {
            case 1: "Profile 8.1 carries an HDR10 base layer. Dolby Vision processing depends on the Mac and playback path."
            case 4: "Profile 8.4 carries an HLG base layer. Dolby Vision processing depends on the Mac and playback path."
            default: "Profile 8 compatibility is not identified as HDR10 or HLG by this record."
            }
        }
    }
}
