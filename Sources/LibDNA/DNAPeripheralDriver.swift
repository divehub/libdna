@preconcurrency import CoreBluetooth
import Foundation
import os

/// Identifies a characteristic by its service and characteristic UUIDs.
///
/// Plain value used instead of `CBCharacteristic` so protocol state never holds
/// CoreBluetooth objects and can be exercised without a real peripheral.
struct DNACharacteristicID: Hashable, @unchecked Sendable {
    let service: CBUUID
    let characteristic: CBUUID
}

/// A discovered characteristic, copied out of CoreBluetooth on the callback queue.
struct DNACharacteristicDescriptor: @unchecked Sendable {
    let id: DNACharacteristicID
    let properties: CBCharacteristicProperties
}

/// A characteristic value the driver expected and hands to the main actor.
struct DNACharacteristicValue: @unchecked Sendable, Equatable {
    let characteristic: CBUUID
    let isDNAService: Bool
    let data: Data
}

/// The peripheral operations the protocol driver needs.
///
/// Every requirement is called on the driver's callback queue, and an
/// implementation must report results back to `driver` on that same queue,
/// never synchronously from inside one of these calls.
protocol DNAPeripheralIO: AnyObject {
    /// Weak back-reference set by the driver; implementations store it weakly.
    var driver: DNAPeripheralDriver? { get set }

    func installDelegate()
    func removeDelegate()
    func discoverServices(_ serviceUUIDs: [CBUUID])
    /// Returns `false` when the service is not known to the peripheral.
    func discoverCharacteristics(_ characteristicUUIDs: [CBUUID]?, forService service: CBUUID) -> Bool
    /// Returns `false` when the characteristic is not known to the peripheral.
    func enableNotifications(for characteristic: DNACharacteristicID) -> Bool
    /// Returns `false` when the characteristic is not known to the peripheral.
    func readValue(for characteristic: DNACharacteristicID) -> Bool
}

/// Runs the DNA GATT protocol for one attachment.
///
/// All state is confined to `queue`, the queue CoreBluetooth delivers the
/// peripheral's delegate callbacks on (the central manager's queue). The main
/// actor only calls `start()` and `stop()`, which hop onto that queue.
///
/// Requests go out one at a time: the next one is issued when the previous
/// one completes (its delegate callback arrives) or times out. A response that
/// arrives after its timeout is still applied.
final class DNAPeripheralDriver: @unchecked Sendable {
    enum Operation: Equatable {
        case discoverServices
        case discoverCharacteristics(service: CBUUID, uuids: [CBUUID]?)
        case enableNotifications(DNACharacteristicID)
        case read(DNACharacteristicID)
    }

    static var serviceUUIDs: [CBUUID] {
        [
            DNAUUIDs.dnaSensorService,
            DNAUUIDs.deviceInformationService,
            DNAUUIDs.batteryService,
        ]
    }

    let queue: DispatchQueue
    private let io: any DNAPeripheralIO
    private let operationTimeout: DispatchTimeInterval
    private let deliver: @Sendable (DNACharacteristicValue) -> Void
    private let logger = Logger(subsystem: "ai.divehub.libdna", category: "BLE")

    // Queue-confined state.
    private var isStarted = false
    private var isStopped = false
    private var operations: [Operation] = []
    private var inFlight: (operation: Operation, generation: UInt64)?
    private var generation: UInt64 = 0
    private var awaitingServices = false
    private var awaitingCharacteristics: Set<CBUUID> = []
    private var pendingReads: Set<DNACharacteristicID> = []
    private var notifying: Set<DNACharacteristicID> = []

    init(
        io: any DNAPeripheralIO,
        queue: DispatchQueue,
        operationTimeout: Duration,
        deliver: @escaping @Sendable (DNACharacteristicValue) -> Void
    ) {
        self.io = io
        self.queue = queue
        self.operationTimeout = operationTimeout.dispatchTimeInterval
        self.deliver = deliver
        io.driver = self
    }

    // MARK: - Lifecycle (any thread)

    /// Installs the delegate and starts service discovery on the callback queue.
    func start() {
        queue.async { [self] in
            assertOnQueue()
            guard !isStarted, !isStopped else { return }
            isStarted = true
            io.installDelegate()
            operations.append(.discoverServices)
            pump()
        }
    }

    /// Drops all pending work and releases the delegate on the callback queue.
    /// Callbacks that arrive afterwards are ignored.
    func stop() {
        queue.async { [self] in
            assertOnQueue()
            guard !isStopped else { return }
            isStopped = true
            operations.removeAll()
            inFlight = nil
            awaitingServices = false
            awaitingCharacteristics.removeAll()
            pendingReads.removeAll()
            notifying.removeAll()
            io.removeDelegate()
        }
    }

    // MARK: - Peripheral callbacks (callback queue)

    func didDiscoverServices(_ services: [CBUUID], error: (any Error)?) {
        assertOnQueue()
        guard !isStopped, awaitingServices else { return }
        awaitingServices = false

        if let error {
            logger.error("DNA service discovery failed: \(error.localizedDescription)")
        } else {
            for service in services {
                switch service {
                case DNAUUIDs.dnaSensorService, DNAUUIDs.deviceInformationService:
                    operations.append(.discoverCharacteristics(service: service, uuids: nil))
                case DNAUUIDs.batteryService:
                    operations.append(.discoverCharacteristics(
                        service: service,
                        uuids: [DNAUUIDs.batteryLevel]
                    ))
                default:
                    break
                }
            }
        }

        complete { $0 == .discoverServices }
    }

    func didDiscoverCharacteristics(
        forService service: CBUUID,
        _ characteristics: [DNACharacteristicDescriptor],
        error: (any Error)?
    ) {
        assertOnQueue()
        guard !isStopped, awaitingCharacteristics.remove(service) != nil else { return }

        if let error {
            logger.error("DNA characteristic discovery failed for \(service.uuidString): \(error.localizedDescription)")
        } else {
            for characteristic in characteristics {
                operations.append(contentsOf: Self.operations(for: characteristic))
            }
        }

        complete {
            if case let .discoverCharacteristics(inFlightService, _) = $0 {
                return inFlightService == service
            }
            return false
        }
    }

    func didUpdateNotificationState(
        for characteristic: DNACharacteristicID,
        error: (any Error)?
    ) {
        assertOnQueue()
        guard !isStopped else { return }

        if let error {
            notifying.remove(characteristic)
            logger.error("Enabling DNA notifications failed: \(error.localizedDescription)")
        }

        complete { $0 == .enableNotifications(characteristic) }
    }

    func didUpdateValue(
        for characteristic: DNACharacteristicID,
        data: Data?,
        error: (any Error)?
    ) {
        assertOnQueue()
        guard !isStopped else { return }

        let wasRequested = pendingReads.remove(characteristic) != nil
        let isExpected = wasRequested || notifying.contains(characteristic)
        if isExpected, error == nil, let data {
            deliver(DNACharacteristicValue(
                characteristic: characteristic.characteristic,
                isDNAService: characteristic.service == DNAUUIDs.dnaSensorService,
                data: data
            ))
        }

        complete { $0 == .read(characteristic) }
    }

    // MARK: - Operation queue (callback queue)

    static func operations(for characteristic: DNACharacteristicDescriptor) -> [Operation] {
        let id = characteristic.id
        let properties = characteristic.properties
        var result: [Operation] = []

        if id.service == DNAUUIDs.dnaSensorService {
            if properties.contains(.notify) {
                result.append(.enableNotifications(id))
            } else if properties.contains(.read) {
                result.append(.read(id))
            }
        }

        if id.service == DNAUUIDs.deviceInformationService, properties.contains(.read) {
            result.append(.read(id))
        }

        if id.characteristic == DNAUUIDs.batteryLevel, properties.contains(.read) {
            result.append(.read(id))
        }

        return result
    }

    /// Finishes the in-flight request if it matches, then issues the next one.
    private func complete(where matches: (Operation) -> Bool) {
        if let inFlight, matches(inFlight.operation) {
            self.inFlight = nil
        }
        pump()
    }

    private func pump() {
        while !isStopped, inFlight == nil, !operations.isEmpty {
            let operation = operations.removeFirst()
            issue(operation)
        }
    }

    private func issue(_ operation: Operation) {
        generation &+= 1
        let generation = generation
        inFlight = (operation, generation)

        let issued: Bool
        switch operation {
        case .discoverServices:
            awaitingServices = true
            io.discoverServices(Self.serviceUUIDs)
            issued = true

        case let .discoverCharacteristics(service, uuids):
            awaitingCharacteristics.insert(service)
            issued = io.discoverCharacteristics(uuids, forService: service)
            if !issued { awaitingCharacteristics.remove(service) }

        case let .enableNotifications(characteristic):
            notifying.insert(characteristic)
            issued = io.enableNotifications(for: characteristic)
            if !issued { notifying.remove(characteristic) }

        case let .read(characteristic):
            pendingReads.insert(characteristic)
            issued = io.readValue(for: characteristic)
            if !issued { pendingReads.remove(characteristic) }
        }

        guard issued else {
            inFlight = nil
            return
        }

        queue.asyncAfter(deadline: .now() + operationTimeout) { [weak self] in
            self?.operationTimedOut(generation: generation)
        }
    }

    private func operationTimedOut(generation: UInt64) {
        assertOnQueue()
        guard !isStopped, let inFlight, inFlight.generation == generation else { return }
        logger.warning("DNA BLE request timed out: \(String(describing: inFlight.operation))")
        self.inFlight = nil
        pump()
    }

    private func assertOnQueue() {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
    }
}

extension Duration {
    var dispatchTimeInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        let nanoseconds = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        return .nanoseconds(Int(clamping: nanoseconds))
    }
}
