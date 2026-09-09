import CoreAudio
import Foundation

/// Compensates for output attenuation without changing the device's volume or mute state.
enum CopySoundLevel {
    // Fixed target relative to this device's full-scale output, not acoustic SPL.
    static let targetDecibels: Float = -30
    static let fallbackVolume: Float = 0.45

    static func gain(outputDecibels: Float?) -> Float {
        guard let outputDecibels, outputDecibels.isFinite else { return fallbackVolume }
        // NSSound cannot amplify beyond unity. Very quiet output remains quieter.
        return pow(10, min(0, targetDecibels - outputDecibels) / 20)
    }

    static func currentVolume() -> Float {
        var device = AudioDeviceID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject),
                   selector: kAudioHardwarePropertyDefaultOutputDevice,
                   scope: kAudioObjectPropertyScopeGlobal, value: &device),
              device != kAudioObjectUnknown else { return fallbackVolume }

        if let level = decibels(device, element: kAudioObjectPropertyElementMain) {
            return gain(outputDecibels: level)
        }

        // Some devices expose only channel controls. Use the louder channel so
        // compensation preserves balance and does not overdrive the other side.
        var channels: (UInt32, UInt32) = (1, 2)
        guard read(device, selector: kAudioDevicePropertyPreferredChannelsForStereo,
                   value: &channels),
              let left = decibels(device, element: channels.0),
              let right = decibels(device, element: channels.1) else { return fallbackVolume }
        return gain(outputDecibels: max(left, right))
    }

    private static func decibels(_ device: AudioDeviceID,
                                 element: AudioObjectPropertyElement) -> Float? {
        var value: Float32 = 0
        guard read(device, selector: kAudioDevicePropertyVolumeDecibels,
                   element: element, value: &value), value.isFinite else { return nil }
        return value
    }

    private static func read<T>(_ object: AudioObjectID,
                                selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                                value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(object, &address) else { return false }
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr
                && size == MemoryLayout<T>.size
        }
    }
}
