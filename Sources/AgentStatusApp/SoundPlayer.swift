import AgentStatusCore
import AppKit
import Foundation

enum AudioStyle: String, CaseIterable, Identifiable {
    case same
    case different

    var id: String { rawValue }

    var label: String {
        switch self {
        case .same: return "All the same ding"
        case .different: return "Different per status"
        }
    }
}

enum AudioVolume: Int, CaseIterable, Identifiable {
    case off = 0
    case low = 25
    case medium = 50
    case high = 75
    case max = 100

    var id: Int { rawValue }

    var label: String {
        self == .off ? "0% (Off)" : "\(rawValue)%"
    }

    var gain: Float {
        Float(rawValue) / 100.0
    }
}

@MainActor
final class SoundPlayer: NSObject, NSSoundDelegate {
    private var playingSounds: [NSSound] = []

    static func soundName(for status: LightStatus, style: AudioStyle) -> String {
        switch style {
        case .same:
            return "Glass"
        case .different:
            switch status {
            case .done: return "Glass"
            case .failed: return "Basso"
            case .question: return "Ping"
            case .approval: return "Submarine"
            }
        }
    }

    func play(for status: LightStatus, volume: AudioVolume, style: AudioStyle) {
        guard volume != .off else { return }
        let name = Self.soundName(for: status, style: style)
        play(soundName: name, gain: volume.gain)
    }

    func play(soundName: String, gain: Float) {
        guard gain > 0 else { return }
        let path = "/System/Library/Sounds/\(soundName).aiff"
        let sound: NSSound?
        if FileManager.default.fileExists(atPath: path) {
            sound = NSSound(contentsOfFile: path, byReference: true)
        } else {
            sound = NSSound(named: NSSound.Name(soundName))?.copy() as? NSSound
        }

        guard let s = sound else { return }
        s.volume = min(max(gain, 0.0), 1.0)
        s.delegate = self
        playingSounds.append(s)
        s.play()
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playingSounds.removeAll { $0 === sound }
        }
    }
}
