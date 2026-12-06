@preconcurrency import CoreBluetooth
import Foundation
import os

@MainActor
@Observable
public final class DNASensorSession {
    // MARK: - Published Properties

    /// Whether the DNA protocol session is attached to a peripheral.
    public private(set) var isAttached: Bool = false

    /// The latest reading received from the sensor.
    public private(set) var latestReading: DNASensorReading?

    /// Latest cached device status read from the peripheral.
    public private(set) var deviceStatus = DNADeviceStatus.empty

    // MARK: - Async Streams

    /// Async stream of readings for modern concurrency consumption.
    public var readings: AsyncStream<DNASensorReading> {
        let (stream, continuation) = AsyncStream<DNASensorReading>.makeStream()

        let id = UUID()
        readingContinuations[id] = continuation

        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.readingContinuations.removeValue(forKey: id)
            }
        }

        return stream
    }

    /// Async stream of session lifecycle and device status updates.
    public var events: AsyncStream<DNASensorEvent> {
        let (stream, continuation) = AsyncStream<DNASensorEvent>.makeStream()

        let id = UUID()
        eventContinuations[id] = continuation

        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.eventContinuations.removeValue(forKey: id)
            }
        }

        return stream
    }

    private var readingContinuations: [UUID: AsyncStream<DNASensorReading>.Continuation] = [:]
    private var eventContinuations: [UUID: AsyncStream<DNASensorEvent>.Continuation] = [:]
    // Written only on the main actor; `nonisolated(unsafe)` so `deinit`, which
    // runs once no other reference exists, can stop it.
    @ObservationIgnored private nonisolated(unsafe) var driver: DNAPeripheralDriver?
    private var attachedPeripheralID: UUID?
    private var activeSessionID: UUID?
    private var attachTask: Task<Void, Never>?
    private var lastDetachedPeripheralID: UUID?
    private let samePeripheralReattachDelay: Duration
    private let operationTimeout: Duration
    /// Marks delegates this session installs, so a reattach can reclaim its own.
    let ownerID = UUID()

    // MARK: - Initialization

    public convenience init() {
        self.init(
            samePeripheralReattachDelay: .milliseconds(500),
            operationTimeout: .seconds(3)
        )
    }

    init(samePeripheralReattachDelay: Duration, operationTimeout: Duration) {
        self.samePeripheralReattachDelay = samePeripheralReattachDelay
        self.operationTimeout = operationTimeout
    }

    /// Releases the peripheral if the session goes away while attached:
    /// notifications off and the delegate cleared, on the callback queue.
    /// A pending reattach delay ends on its own, since it holds `self` weakly.
    deinit {
        driver?.stop()
    }

    // MARK: - Public API

    /// Attaches the DNA protocol session to an already-connected peripheral.
    ///
    /// - Parameters:
    ///   - peripheral: A peripheral the app's `CBCentralManager` has connected.
    ///   - callbackQueue: The serial queue that central manager was created
    ///     with, which is where CoreBluetooth delivers this peripheral's
    ///     delegate callbacks. Pass `.main` for a central created with a `nil`
    ///     queue. Every `CBPeripheral`, `CBService` and `CBCharacteristic`
    ///     call and property read the session makes happens on this queue.
    ///     Always pass the same queue for the same peripheral: it must be the
    ///     one CoreBluetooth calls back on, and nothing detects a mismatch in
    ///     release builds.
    ///
    /// The session becomes the peripheral's delegate until `detach()` or the
    /// next `attach`. Device information and battery level are read once after
    /// discovery; readings stream from DNA characteristic notifications.
    ///
    /// `isAttached` turns `true` at once. The attach then fails, emitting
    /// `.attachFailed` followed by `.attachmentChanged(isAttached: false)`, if
    /// on the callback queue the peripheral is not `.connected`, its delegate
    /// belongs to someone else (left untouched), or enabling notifications on
    /// the DNA reading characteristic fails or times out. Missing device
    /// information or battery level does not fail the attach.
    public func attach(to peripheral: CBPeripheral, callbackQueue: DispatchQueue) {
        // `identifier` is the peripheral's fixed identity, set when CoreBluetooth
        // creates the object; it is the only peripheral property read here.
        attach(
            io: DNACoreBluetoothPeripheral(peripheral: peripheral),
            peripheralID: peripheral.identifier,
            callbackQueue: callbackQueue
        )
    }

    /// Detaches the protocol session from the current peripheral.
    ///
    /// The app-level central manager remains responsible for cancelling the BLE
    /// link. Session state is cleared immediately. On the callback queue the
    /// session then turns off the notifications it enabled (if the link is
    /// still up) and clears the delegate if it is still the session's.
    /// Callbacks already in flight are ignored.
    public func detach() {
        attachTask?.cancel()
        attachTask = nil

        if let driver {
            driver.stop()
            lastDetachedPeripheralID = attachedPeripheralID
        }
        driver = nil
        attachedPeripheralID = nil
        activeSessionID = nil
        setAttachmentState(isAttached: false)
        latestReading = nil
        clearCachedMetadata()
    }

    // MARK: - Internal seam

    /// Attaches through any `DNAPeripheralIO`. Tests use this with a fake peripheral.
    func attach(io: any DNAPeripheralIO, peripheralID: UUID, callbackQueue: DispatchQueue) {
        attachTask?.cancel()
        attachTask = nil

        if let driver {
            // Releases the old peripheral's delegate on its callback queue.
            driver.stop()
            lastDetachedPeripheralID = attachedPeripheralID
        }

        latestReading = nil
        clearCachedMetadata()

        let sessionID = UUID()
        let newDriver = DNAPeripheralDriver(
            io: io,
            queue: callbackQueue,
            ownerID: ownerID,
            operationTimeout: operationTimeout,
            deliver: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.receive(event, sessionID: sessionID)
                    }
                }
            }
        )
        activeSessionID = sessionID
        driver = newDriver
        attachedPeripheralID = peripheralID
        setAttachmentState(isAttached: true)

        if lastDetachedPeripheralID == peripheralID {
            // Give the sensor time to settle before talking to it again.
            attachTask = Task { @MainActor [weak self, samePeripheralReattachDelay] in
                try? await Task.sleep(for: samePeripheralReattachDelay)
                guard let self, !Task.isCancelled,
                      self.activeSessionID == sessionID else { return }
                self.attachTask = nil
                self.lastDetachedPeripheralID = nil
                newDriver.start()
            }
        } else {
            lastDetachedPeripheralID = nil
            newDriver.start()
        }
    }

    /// Applies a driver event if it belongs to the current attachment.
    func receive(_ event: DNAPeripheralDriverEvent, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        switch event {
        case let .value(value):
            applyCharacteristicValue(value)
        case let .failed(error):
            attachDidFail(error)
        }
    }

    /// The driver has already released the peripheral; mirror `detach()`.
    private func attachDidFail(_ error: DNASensorAttachError) {
        attachTask?.cancel()
        attachTask = nil
        if driver != nil {
            lastDetachedPeripheralID = attachedPeripheralID
        }
        driver = nil
        attachedPeripheralID = nil
        activeSessionID = nil
        emitEvent(.attachFailed(error))
        setAttachmentState(isAttached: false)
        latestReading = nil
        clearCachedMetadata()
    }
}

private extension DNASensorSession {
    func applyCharacteristicValue(_ value: DNACharacteristicValue) {
        let data = value.data
        let stringValue = String(data: data, encoding: .utf8)

        switch value.characteristic {
        case DNAUUIDs.manufacturerNameString:
            updateDeviceInfo { $0.manufacturerName = stringValue }

        case DNAUUIDs.modelNumberString:
            updateDeviceInfo { $0.modelNumber = stringValue }

        case DNAUUIDs.serialNumberString:
            updateDeviceInfo { $0.serialNumber = stringValue }

        case DNAUUIDs.hardwareRevisionString:
            updateDeviceInfo { $0.hardwareRevision = stringValue }

        case DNAUUIDs.firmwareRevisionString:
            updateDeviceInfo { $0.firmwareRevision = stringValue }

        case DNAUUIDs.batteryLevel:
            if let level = data.first {
                setDeviceStatus(DNADeviceStatus(
                    deviceInfo: deviceStatus.deviceInfo,
                    batteryLevel: Int(level)
                ))
            }

        default:
            if value.isDNAService, let reading = DNASensorReading(data: data) {
                latestReading = reading
                for continuation in readingContinuations.values {
                    continuation.yield(reading)
                }
            }
        }
    }
}

private extension DNASensorSession {
    func setAttachmentState(isAttached newIsAttached: Bool) {
        guard isAttached != newIsAttached else { return }
        isAttached = newIsAttached
        emitEvent(.attachmentChanged(isAttached: newIsAttached))
    }

    func updateDeviceInfo(_ update: (inout DNADeviceInfo) -> Void) {
        var deviceInfo = deviceStatus.deviceInfo
        update(&deviceInfo)
        setDeviceStatus(DNADeviceStatus(
            deviceInfo: deviceInfo,
            batteryLevel: deviceStatus.batteryLevel
        ))
    }

    func setDeviceStatus(_ newValue: DNADeviceStatus) {
        guard deviceStatus != newValue else { return }
        deviceStatus = newValue
        emitDeviceStatus()
    }

    func emitDeviceStatus() {
        emitEvent(.deviceStatusChanged(deviceStatus))
    }

    func clearCachedMetadata() {
        setDeviceStatus(.empty)
    }

    func emitEvent(_ event: DNASensorEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }
}
