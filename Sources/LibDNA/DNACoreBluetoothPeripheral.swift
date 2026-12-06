@preconcurrency import CoreBluetooth
import Foundation
import os

/// `DNAPeripheralIO` backed by a real `CBPeripheral`.
///
/// Created on the main actor without touching the peripheral; every method and
/// every delegate callback runs on the central manager's callback queue, so all
/// `CBPeripheral`, `CBService` and `CBCharacteristic` access stays on that queue.
final class DNACoreBluetoothPeripheral: NSObject, CBPeripheralDelegate, DNAPeripheralIO,
    @unchecked Sendable
{
    private let peripheral: CBPeripheral
    private let logger = Logger(subsystem: "ai.divehub.libdna", category: "BLE")
    weak var driver: DNAPeripheralDriver?
    /// The session that installed this object as delegate.
    private(set) var ownerID: UUID?

    init(peripheral: CBPeripheral) {
        self.peripheral = peripheral
        super.init()
    }

    // MARK: - DNAPeripheralIO

    func installDelegate(ownerID: UUID) -> DNASensorAttachError? {
        let delegateOwner: DNADelegateOwner
        switch peripheral.delegate {
        case nil:
            delegateOwner = .none
        case let previous as DNACoreBluetoothPeripheral:
            delegateOwner = previous.ownerID.map { .session($0) } ?? .other
        default:
            delegateOwner = .other
        }
        if let refusal = DNAPeripheralDriver.attachRefusal(
            isConnected: peripheral.state == .connected,
            delegateOwner: delegateOwner,
            ownerID: ownerID
        ) {
            return refusal
        }

        logger.info("Attaching DNA session to \(self.peripheral.name ?? "Unknown") (\(self.peripheral.identifier))")
        self.ownerID = ownerID
        peripheral.delegate = self
        return nil
    }

    func removeDelegate() {
        if peripheral.delegate === self {
            peripheral.delegate = nil
        }
    }

    func disableNotifications(for characteristic: DNACharacteristicID) {
        guard DNAPeripheralDriver.shouldDisableNotifications(
            isConnected: peripheral.state == .connected,
            isOurDelegate: peripheral.delegate === self
        ), let characteristic = self.characteristic(characteristic) else { return }
        // Not gated on `isNotifying`: an enable may still be pending, and
        // CoreBluetooth runs this disable after it, so it cannot stay on.
        peripheral.setNotifyValue(false, for: characteristic)
    }

    func discoverServices(_ serviceUUIDs: [CBUUID]) {
        peripheral.discoverServices(serviceUUIDs)
    }

    func discoverCharacteristics(_ characteristicUUIDs: [CBUUID]?, forService service: CBUUID) -> Bool {
        guard let service = self.service(service) else { return false }
        peripheral.discoverCharacteristics(characteristicUUIDs, for: service)
        return true
    }

    func enableNotifications(for characteristic: DNACharacteristicID) -> Bool {
        guard let characteristic = self.characteristic(characteristic) else { return false }
        peripheral.setNotifyValue(true, for: characteristic)
        return true
    }

    func readValue(for characteristic: DNACharacteristicID) -> Bool {
        guard let characteristic = self.characteristic(characteristic) else { return false }
        peripheral.readValue(for: characteristic)
        return true
    }

    private func service(_ uuid: CBUUID) -> CBService? {
        peripheral.services?.first { $0.uuid == uuid }
    }

    private func characteristic(_ id: DNACharacteristicID) -> CBCharacteristic? {
        service(id.service)?.characteristics?.first { $0.uuid == id.characteristic }
    }

    private static func id(for characteristic: CBCharacteristic) -> DNACharacteristicID? {
        guard let service = characteristic.service else { return nil }
        return DNACharacteristicID(service: service.uuid, characteristic: characteristic.uuid)
    }

    // MARK: - CBPeripheralDelegate (callback queue)

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard peripheral === self.peripheral else { return }
        let services = (peripheral.services ?? []).map(\.uuid)
        driver?.didDiscoverServices(services, error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        guard peripheral === self.peripheral else { return }
        let descriptors = (service.characteristics ?? []).map {
            DNACharacteristicDescriptor(
                id: DNACharacteristicID(service: service.uuid, characteristic: $0.uuid),
                properties: $0.properties
            )
        }
        driver?.didDiscoverCharacteristics(forService: service.uuid, descriptors, error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard peripheral === self.peripheral, let id = Self.id(for: characteristic) else { return }
        driver?.didUpdateNotificationState(
            for: id,
            isNotifying: characteristic.isNotifying,
            error: error
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard peripheral === self.peripheral, let id = Self.id(for: characteristic) else { return }
        driver?.didUpdateValue(for: id, data: characteristic.value, error: error)
    }
}
