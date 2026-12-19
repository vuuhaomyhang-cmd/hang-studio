import Foundation
import AVFoundation
import CoreAudio
import AppKit
import ScreenCaptureKit

struct DeviceInfo: Identifiable, Hashable {
    var id: String
    var name: String
    var isBluetooth: Bool = false
    var isBuiltIn: Bool = false
}

struct DisplayInfo: Identifiable, Hashable {
    var id: UInt32
    var name: String
    var size: CGSize      // điểm
    var menuBar: CGFloat  // chiều cao thanh menu (điểm)
}

enum Devices {
    static func cameras() -> [DeviceInfo] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        types.append(.continuityCamera)
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return s.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func microphones() -> [DeviceInfo] {
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return s.devices.map { d in
            let t = UInt32(bitPattern: d.transportType)
            return DeviceInfo(id: d.uniqueID, name: d.localizedName,
                              isBluetooth: t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE,
                              isBuiltIn: t == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    static func displays() -> [DisplayInfo] {
        NSScreen.screens.compactMap { sc in
            guard let n = sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let menu = max(0, sc.frame.maxY - sc.visibleFrame.maxY)
            return DisplayInfo(id: n.uint32Value, name: sc.localizedName, size: sc.frame.size, menuBar: menu)
        }
    }

    /// Đổi UID (uniqueID của AVCaptureDevice) sang AudioDeviceID của CoreAudio
    static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var cfUID: CFString = uid as CFString
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = withUnsafePointer(to: &cfUID) { p -> OSStatus in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), p, &size, &devID)
        }
        return (st == noErr && devID != 0) ? devID : nil
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return st == noErr && id != 0 ? id : nil
    }
}
