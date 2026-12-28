import CheerioKit
import CoreAudio
import Foundation

/// Reads which call apps are using audio, from Core Audio's list of the processes
/// connected to it. It sees that a process has a stream running, never what's in it,
/// and needs no permission.
///
/// Read on a timer rather than through property listeners, which are reported not to
/// fire for the two running-input and running-output properties this depends on
/// (developer.apple.com/forums/thread/770348).
enum CallAudioMonitor {
    /// Nil when Core Audio won't say, which is not evidence that a call ended.
    static func currentActivity() -> CallAudioActivity? {
        guard let processes = processObjects() else { return nil }
        var activity = CallAudioActivity(isUsingMicrophone: false, isPlayingAudio: false)
        for process in processes {
            // Skipped rather than unknown when there's no bundle ID: plenty of system
            // processes have none, and one of them would otherwise hide every call.
            guard let identifier = bundleID(of: process), CallApps.contains(bundleID: identifier) else { continue }
            // Also what a process that just exited does. The next read won't list it.
            guard let input = isRunning(kAudioProcessPropertyIsRunningInput, process),
                let output = isRunning(kAudioProcessPropertyIsRunningOutput, process)
            else { return nil }
            if input { activity.isUsingMicrophone = true }
            if output { activity.isPlayingAudio = true }
        }
        return activity
    }

    private static func globalAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func processObjects() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = globalAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        var processes = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
        // The list can shrink between the two calls.
        return Array(processes.prefix(Int(size) / stride))
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = globalAddress(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func isRunning(_ selector: AudioObjectPropertySelector, _ process: AudioObjectID) -> Bool? {
        var address = globalAddress(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }
}
