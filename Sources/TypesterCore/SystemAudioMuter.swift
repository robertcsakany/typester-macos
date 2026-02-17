import CoreAudio
import Foundation

class SystemAudioMuter {
    static let shared = SystemAudioMuter()

    private var isMuted = false
    private var mutedDeviceID: AudioDeviceID = 0
    private var previousVolume: Float32 = 0
    private var usedMuteProperty = false

    private struct CrashRecoveryState: Codable {
        let deviceID: UInt32
        let previousVolume: Float
        let usedMuteProperty: Bool
    }

    private let crashRecoveryKey = "systemAudioMuter.savedState"

    private init() {
        restoreIfNeeded()
    }

    // MARK: - Public API

    func mute() {
        guard !isMuted else { return }

        guard let deviceID = getDefaultOutputDevice() else {
            Debug.log("SystemAudioMuter: no default output device")
            return
        }

        mutedDeviceID = deviceID
        usedMuteProperty = false

        // Save current volume (try master channel, then channel 1)
        let savedVolume: Float32
        if let vol = getVolume(deviceID: deviceID, channel: 0) {
            savedVolume = vol
        } else if let vol = getVolume(deviceID: deviceID, channel: 1) {
            savedVolume = vol
        } else {
            savedVolume = 0.5
        }
        previousVolume = savedVolume

        // Set volume to 0 on all available channels — most reliable method
        setVolume(0.0, deviceID: deviceID, channel: 0)
        setVolume(0.0, deviceID: deviceID, channel: 1)
        setVolume(0.0, deviceID: deviceID, channel: 2)

        // Also set mute property if available (belt and suspenders)
        if hasMuteProperty(deviceID: deviceID, channel: 0) {
            if setMute(true, deviceID: deviceID, channel: 0) {
                usedMuteProperty = true
            }
        }
        if hasMuteProperty(deviceID: deviceID, channel: 1) {
            setMute(true, deviceID: deviceID, channel: 1)
            setMute(true, deviceID: deviceID, channel: 2)
        }

        isMuted = true
        saveCrashRecoveryState()
        Debug.log("SystemAudioMuter: muted (volume was \(savedVolume), muteProperty=\(usedMuteProperty))")
    }

    func unmute() {
        guard isMuted else { return }

        // Clear mute property first
        if usedMuteProperty {
            setMute(false, deviceID: mutedDeviceID, channel: 0)
            setMute(false, deviceID: mutedDeviceID, channel: 1)
            setMute(false, deviceID: mutedDeviceID, channel: 2)
        }

        // Restore volume on all channels
        setVolume(previousVolume, deviceID: mutedDeviceID, channel: 0)
        setVolume(previousVolume, deviceID: mutedDeviceID, channel: 1)
        setVolume(previousVolume, deviceID: mutedDeviceID, channel: 2)

        Debug.log("SystemAudioMuter: unmuted, restored volume to \(previousVolume)")

        isMuted = false
        usedMuteProperty = false
        clearCrashRecoveryState()
    }

    // MARK: - CoreAudio helpers

    private func getDefaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private func hasMuteProperty(deviceID: AudioDeviceID, channel: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: channel
        )
        return AudioObjectHasProperty(deviceID, &address)
    }

    @discardableResult
    private func setMute(_ muted: Bool, deviceID: AudioDeviceID, channel: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: channel
        )

        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }

        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(
            deviceID, &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value
        )
        return status == noErr
    }

    private func getVolume(deviceID: AudioDeviceID, channel: UInt32) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: channel
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }

        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        guard status == noErr else { return nil }
        return volume
    }

    @discardableResult
    private func setVolume(_ volume: Float32, deviceID: AudioDeviceID, channel: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: channel
        )

        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }

        var vol = volume
        let status = AudioObjectSetPropertyData(
            deviceID, &address, 0, nil,
            UInt32(MemoryLayout<Float32>.size), &vol
        )
        return status == noErr
    }

    // MARK: - Crash recovery

    private func saveCrashRecoveryState() {
        let state = CrashRecoveryState(
            deviceID: mutedDeviceID,
            previousVolume: previousVolume,
            usedMuteProperty: usedMuteProperty
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: crashRecoveryKey)
        }
    }

    private func clearCrashRecoveryState() {
        UserDefaults.standard.removeObject(forKey: crashRecoveryKey)
    }

    private func restoreIfNeeded() {
        guard let data = UserDefaults.standard.data(forKey: crashRecoveryKey),
              let state = try? JSONDecoder().decode(CrashRecoveryState.self, from: data) else {
            return
        }

        Debug.log("SystemAudioMuter: crash recovery — restoring audio for device \(state.deviceID)")

        if state.usedMuteProperty {
            setMute(false, deviceID: state.deviceID, channel: 0)
            setMute(false, deviceID: state.deviceID, channel: 1)
            setMute(false, deviceID: state.deviceID, channel: 2)
        }

        setVolume(state.previousVolume, deviceID: state.deviceID, channel: 0)
        setVolume(state.previousVolume, deviceID: state.deviceID, channel: 1)
        setVolume(state.previousVolume, deviceID: state.deviceID, channel: 2)

        clearCrashRecoveryState()
    }
}
