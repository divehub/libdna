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

/// What the driver reports to the main actor.
enum DNAPeripheralDriverEvent: Sendable, Equatable {
    case value(DNACharacteristicValue)
    case failed(DNASensorAttachError)
}

/// Who currently holds a peripheral's delegate, as seen when attaching.
enum DNADelegateOwner: Equatable {
    case none
    case session(UUID)
    case other
}

/// The peripheral operations the protocol driver needs.
///
/// Every requirement is called on the driver's callback queue, and an
/// implementation must report results back to `driver` on that same queue,
/// never synchronously from inside one of these calls.
protocol DNAPeripheralIO: AnyObject {
    /// Weak back-reference set by the driver; implementations store it weakly.
    var driver: DNAPeripheralDriver? { get set }

    /// Checks the attach guards and, if they pass, makes this object the
    /// peripheral's delegate. Returns the refusal instead, leaving the
    /// delegate untouched.
    func installDelegate(ownerID: UUID) -> DNASensorAttachError?
    /// Clears the delegate only if it is still this object.
    func removeDelegate()
    /// Turns off notifications this driver requested, during teardown, if the
    /// link is still up and this object is still the delegate (see
    /// `DNAPeripheralDriver.shouldDisableNotifications`). Called before
    /// `removeDelegate()`.
    func disableNotifications(for characteristic: DNACharacteristicID)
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
/// one completes (its delegate callback arrives) or times out. A metadata read
/// or discovery that times out is skipped, and a late answer is still applied.
/// Finding the DNA reading characteristic and enabling its notifications is
/// required: if the DNA service or a notifying characteristic in it is not
/// found (error, timeout or absent), or enabling notifications fails or times
/// out, the driver tears down and reports `.failed`.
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
    private let ownerID: UUID
    private let operationTimeout: DispatchTimeInterval
    private let deliver: @Sendable (DNAPeripheralDriverEvent) -> Void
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
        ownerID: UUID,
        operationTimeout: Duration,
        deliver: @escaping @Sendable (DNAPeripheralDriverEvent) -> Void
    ) {
        self.io = io
        self.queue = queue
        self.ownerID = ownerID
        self.operationTimeout = operationTimeout.dispatchTimeInterval
        self.deliver = deliver
        io.driver = self
    }

    // MARK: - Lifecycle (any thread)

    /// Claims the peripheral and starts service discovery on the callback queue.
    ///
    /// The claim is refused, and reported as `.failed`, if the peripheral is
    /// not connected or another owner holds its delegate.
    func start() {
        queue.async { [self] in
            assertOnQueue()
            guard !isStarted, !isStopped else { return }
            isStarted = true
            if let refusal = io.installDelegate(ownerID: ownerID) {
                // Nothing was claimed, so there is nothing to tear down.
                isStopped = true
                logger.error("DNA attach refused: \(String(describing: refusal))")
                deliver(.failed(refusal))
                return
            }
            operations.append(.discoverServices)
            pump()
        }
    }

    /// Turns off notifications this driver enabled, releases the delegate and
    /// drops all pending work, on the callback queue. Callbacks that arrive
    /// afterwards are ignored.
    func stop() {
        queue.async { [self] in
            tearDown()
        }
    }

    private func tearDown() {
        assertOnQueue()
        guard !isStopped else { return }
        isStopped = true
        for characteristic in notifying {
            io.disableNotifications(for: characteristic)
        }
        operations.removeAll()
        inFlight = nil
        awaitingServices = false
        awaitingCharacteristics.removeAll()
        pendingReads.removeAll()
        notifying.removeAll()
        io.removeDelegate()
    }

    private func fail(_ error: DNASensorAttachError) {
        guard !isStopped else { return }
        logger.error("DNA attach failed: \(String(describing: error))")
        tearDown()
        deliver(.failed(error))
    }

    // MARK: - Peripheral callbacks (callback queue)

    func didDiscoverServices(_ services: [CBUUID], error: (any Error)?) {
        assertOnQueue()
        guard !isStopped, awaitingServices else { return }
        awaitingServices = false

        if let error {
            logger.error("DNA service discovery failed: \(error.localizedDescription)")
            fail(.readingCharacteristicNotFound)
            return
        }
        guard services.contains(DNAUUIDs.dnaSensorService) else {
            fail(.readingCharacteristicNotFound)
            return
        }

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

        complete { $0 == .discoverServices }
    }

    func didDiscoverCharacteristics(
        forService service: CBUUID,
        _ characteristics: [DNACharacteristicDescriptor],
        error: (any Error)?
    ) {
        assertOnQueue()
        guard !isStopped, awaitingCharacteristics.remove(service) != nil else { return }

        if service == DNAUUIDs.dnaSensorService,
           error != nil || !characteristics.contains(where: { $0.properties.contains(.notify) }) {
            if let error {
                logger.error("DNA characteristic discovery failed: \(error.localizedDescription)")
            }
            fail(.readingCharacteristicNotFound)
            return
        }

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
        isNotifying: Bool,
        error: (any Error)?
    ) {
        assertOnQueue()
        guard !isStopped, notifying.contains(characteristic) else { return }

        if let error {
            // Readings are the point of the session: without them the attach failed.
            notifying.remove(characteristic)
            fail(.notificationSetupFailed(error.localizedDescription))
            return
        }

        // An error-free "off" state is not a confirmation of our enable: it can
        // only be the answer to an earlier disable. Keep waiting; the request
        // still times out if the enable is never confirmed.
        guard isNotifying else { return }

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
            deliver(.value(DNACharacteristicValue(
                characteristic: characteristic.characteristic,
                isDNAService: characteristic.service == DNAUUIDs.dnaSensorService,
                data: data
            )))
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
            if !issued {
                awaitingCharacteristics.remove(service)
                if service == DNAUUIDs.dnaSensorService {
                    inFlight = nil
                    fail(.readingCharacteristicNotFound)
                    return
                }
            }

        case let .enableNotifications(characteristic):
            notifying.insert(characteristic)
            issued = io.enableNotifications(for: characteristic)
            if !issued {
                notifying.remove(characteristic)
                inFlight = nil
                fail(.readingCharacteristicNotFound)
                return
            }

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
        switch inFlight.operation {
        case .enableNotifications:
            fail(.notificationSetupTimedOut)
            return
        case .discoverServices:
            fail(.readingCharacteristicNotFound)
            return
        case let .discoverCharacteristics(service, _) where service == DNAUUIDs.dnaSensorService:
            fail(.readingCharacteristicNotFound)
            return
        default:
            break
        }
        // Optional discovery and metadata reads: skip and keep going.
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

extension DNAPeripheralDriver {
    /// The attach guards, checked on the callback queue before claiming.
    ///
    /// A delegate left by this same session (a reattach whose teardown has not
    /// run yet) does not block the claim; any other delegate does.
    static func attachRefusal(
        isConnected: Bool,
        delegateOwner: DNADelegateOwner,
        ownerID: UUID
    ) -> DNASensorAttachError? {
        guard isConnected else { return .peripheralNotConnected }
        switch delegateOwner {
        case .none:
            return nil
        case let .session(owner) where owner == ownerID:
            return nil
        case .session, .other:
            return .peripheralDelegateInUse
        }
    }
}

extension DNAPeripheralDriver {
    /// Whether teardown may turn off a notification this driver requested.
    ///
    /// Deliberately ignores `isNotifying`: an enable still in flight would
    /// otherwise land after teardown and leave notifications on. A delegate
    /// that is no longer ours means another owner took the peripheral over and
    /// may rely on those notifications, so they are left alone.
    static func shouldDisableNotifications(isConnected: Bool, isOurDelegate: Bool) -> Bool {
        isConnected && isOurDelegate
    }
}

extension Duration {
    var dispatchTimeInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        let nanoseconds = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        return .nanoseconds(Int(clamping: nanoseconds))
    }
}
