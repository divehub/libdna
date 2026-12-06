import Foundation

public struct DNADeviceStatus: Sendable, Equatable {
    public static let empty = DNADeviceStatus(
        deviceInfo: DNADeviceInfo(),
        batteryLevel: nil
    )

    public let deviceInfo: DNADeviceInfo
    public let batteryLevel: Int?

    public init(deviceInfo: DNADeviceInfo, batteryLevel: Int?) {
        self.deviceInfo = deviceInfo
        self.batteryLevel = batteryLevel
    }
}

/// Why `DNASensorSession.attach(to:callbackQueue:)` did not take hold.
public enum DNASensorAttachError: Error, Sendable, Equatable {
    /// The peripheral was not `.connected` when the session tried to claim it.
    case peripheralNotConnected
    /// The peripheral already had a delegate that is not this session's.
    /// The session left that delegate in place.
    case peripheralDelegateInUse
    /// Discovery did not find the DNA service or a notifying reading
    /// characteristic in it: discovery failed, timed out, or it is absent.
    case readingCharacteristicNotFound
    /// The DNA reading characteristic did not confirm notifications in time.
    case notificationSetupTimedOut
    /// Enabling notifications on the DNA reading characteristic failed.
    case notificationSetupFailed(String)
}

public enum DNASensorEvent: Sendable, Equatable {
    case attachmentChanged(isAttached: Bool)
    case deviceStatusChanged(DNADeviceStatus)
    /// The current attachment failed and the session released the peripheral.
    ///
    /// Emitted before `.attachmentChanged(isAttached: false)`. The BLE link is
    /// still the app's: cancel or retry it as needed.
    case attachFailed(DNASensorAttachError)
}
