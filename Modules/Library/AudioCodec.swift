import AudioToolbox

nonisolated enum AudioCodec: String, CaseIterable, Sendable {
    case pcm = "PCM"
    case flac = "FLAC"
    case alac = "ALAC"
    case mp3 = "MP3"
    case mp2 = "MP2"
    case aac = "AAC"
    case ac3 = "AC-3"
    case enhancedAC3 = "E-AC-3"
    case opus = "Opus"
    case muLaw = "µ-law"
    case aLaw = "A-law"
    case unknown = "Audio"

    enum Compression {
        case lossless, lossy, unknown
    }

    static let pcmExtensions: Set<String> = ["aif", "aifc", "aiff", "au", "caf", "snd", "wav", "wave"]
    private static let byName = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue.lowercased(), $0) })

    init(formatID: AudioFormatID) {
        self = switch formatID {
        case kAudioFormatLinearPCM: .pcm
        case kAudioFormatFLAC: .flac
        case kAudioFormatAppleLossless: .alac
        case kAudioFormatMPEGLayer3: .mp3
        case kAudioFormatMPEGLayer2: .mp2
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: .aac
        case kAudioFormatAC3: .ac3
        case kAudioFormatEnhancedAC3: .enhancedAC3
        case kAudioFormatOpus: .opus
        case kAudioFormatULaw: .muLaw
        case kAudioFormatALaw: .aLaw
        default: .unknown
        }
    }

    init(storedName: String) {
        let name = storedName.lowercased()
        self = Self.pcmExtensions.contains(name) ? .pcm : Self.byName[name] ?? .unknown
    }

    func storedName(fileExtension: String) -> String {
        switch self {
        case .pcm where Self.pcmExtensions.contains(fileExtension.lowercased()):
            fileExtension.uppercased()
        case .unknown where !fileExtension.isEmpty && Self(storedName: fileExtension) == .unknown:
            fileExtension.uppercased()
        default:
            rawValue
        }
    }

    var compression: Compression {
        switch self {
        case .pcm, .flac, .alac: .lossless
        case .mp3, .mp2, .aac, .ac3, .enhancedAC3, .opus, .muLaw, .aLaw: .lossy
        case .unknown: .unknown
        }
    }

    var usesSharedPCM: Bool {
        compression == .lossless || self == .aac || self == .mp3
    }
}
