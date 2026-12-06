@preconcurrency import CoreBluetooth
import XCTest

@testable import LibDNA

@MainActor
final class DNASensorSessionTests: XCTestCase {
    private var queue: DispatchQueue!

    override func setUp() async throws {
        queue = DispatchQueue(label: "ai.divehub.libdna.tests.central")
    }

    private func makeSession(
        reattachDelay: Duration = .milliseconds(200),
        operationTimeout: Duration = .seconds(2)
    ) -> DNASensorSession {
        DNASensorSession(
            samePeripheralReattachDelay: reattachDelay,
            operationTimeout: operationTimeout
        )
    }

    // MARK: - Protocol flow

    func testAttachRunsAllPeripheralWorkOnCallbackQueueOneRequestAtATime() async throws {
        let session = makeSession()
        let fake = FakePeripheral(queue: queue)

        session.attach(io: fake, peripheralID: UUID(), callbackQueue: queue)
        XCTAssertTrue(session.isAttached)

        let ready = await waitUntil {
            session.deviceStatus.batteryLevel == 77
                && session.deviceStatus.deviceInfo.firmwareRevision == "2.0"
                && fake.calls.contains(.enableNotifications(FakePeripheral.measurement))
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(session.deviceStatus.deviceInfo, FakePeripheral.expectedDeviceInfo)

        // Metadata is read once after discovery, not polled.
        try await Task.sleep(for: .milliseconds(100))
        let calls = fake.calls
        XCTAssertEqual(calls.first, .installDelegate)
        XCTAssertEqual(calls.filter { $0 == .discoverServices }.count, 1)
        XCTAssertEqual(calls.filter { $0 == .enableNotifications(FakePeripheral.measurement) }.count, 1)
        for characteristic in FakePeripheral.deviceInfoCharacteristics + [DNAUUIDs.batteryLevel] {
            XCTAssertEqual(calls.filter { $0 == .read(characteristic) }.count, 1, "\(characteristic)")
        }
        XCTAssertEqual(fake.offQueueCalls, 0, "peripheral used off the callback queue")
        XCTAssertEqual(fake.maxOutstanding, 1, "more than one BLE request in flight")

        fake.push(FakePeripheral.measurementID, data: FakePeripheral.readingData)
        let gotReading = await waitUntil { session.latestReading != nil }
        XCTAssertTrue(gotReading)
        XCTAssertEqual(session.latestReading?.ambientPressure ?? 0, 1008.4, accuracy: 0.1)
    }

    func testTimedOutRequestDoesNotBlockLaterRequests() async {
        let session = makeSession(operationTimeout: .milliseconds(50))
        let fake = FakePeripheral(queue: queue)
        fake.silentCharacteristicDiscovery = [DNAUUIDs.deviceInformationService]

        session.attach(io: fake, peripheralID: UUID(), callbackQueue: queue)

        let gotBattery = await waitUntil { session.deviceStatus.batteryLevel == 77 }
        XCTAssertTrue(gotBattery)
        XCTAssertEqual(session.deviceStatus.deviceInfo, DNADeviceInfo())
    }

    // MARK: - Lifecycle

    func testDetachClearsStateImmediatelyAndLaterCallbacksCannotReviveIt() async throws {
        let session = makeSession()
        let fake = FakePeripheral(queue: queue)
        session.attach(io: fake, peripheralID: UUID(), callbackQueue: queue)

        let ready = await waitUntil {
            session.deviceStatus.batteryLevel == 77
                && fake.calls.contains(.enableNotifications(FakePeripheral.measurement))
        }
        XCTAssertTrue(ready)
        fake.push(FakePeripheral.measurementID, data: FakePeripheral.readingData)
        let gotReading = await waitUntil { session.latestReading != nil }
        XCTAssertTrue(gotReading)
        let recorder = EventRecorder(session.events)

        session.detach()

        XCTAssertFalse(session.isAttached)
        XCTAssertNil(session.latestReading)
        XCTAssertEqual(session.deviceStatus, .empty)
        let delegateCleared = await waitUntil { !fake.isDelegateInstalled }
        XCTAssertTrue(delegateCleared)

        fake.push(FakePeripheral.measurementID, data: FakePeripheral.readingData)
        fake.push(FakePeripheral.batteryID, data: Data([12]))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(session.isAttached)
        XCTAssertNil(session.latestReading)
        XCTAssertEqual(session.deviceStatus, .empty)
        XCTAssertEqual(recorder.events, [
            .attachmentChanged(isAttached: false),
            .deviceStatusChanged(.empty),
        ])
    }

    func testValueDeliveredForOlderAttachmentIsRejectedBySessionToken() async throws {
        let session = makeSession()
        let first = FakePeripheral(queue: queue)
        session.attach(io: first, peripheralID: UUID(), callbackQueue: queue)
        let ready = await waitUntil {
            first.calls.contains(.enableNotifications(FakePeripheral.measurement))
                && session.deviceStatus.batteryLevel == 77
        }
        XCTAssertTrue(ready)

        // The old driver accepts this value and posts it to the main actor
        // before the session moves on, so only the session token can drop it.
        queue.sync {
            first.driver?.didUpdateValue(
                for: FakePeripheral.measurementID,
                data: FakePeripheral.readingData,
                error: nil
            )
        }
        let second = FakePeripheral(queue: queue)
        second.respondsAutomatically = false
        session.attach(io: second, peripheralID: UUID(), callbackQueue: queue)

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(session.isAttached)
        XCTAssertNil(session.latestReading)
        XCTAssertEqual(session.deviceStatus, .empty)

        session.receive(
            DNACharacteristicValue(
                characteristic: DNAUUIDs.batteryLevel,
                isDNAService: false,
                data: Data([5])
            ),
            sessionID: UUID()
        )
        XCTAssertEqual(session.deviceStatus, .empty)
    }

    func testReattachToDifferentPeripheralStartsImmediatelyAndClearsOldDelegate() async {
        let session = makeSession(reattachDelay: .seconds(5))
        let first = FakePeripheral(queue: queue)
        session.attach(io: first, peripheralID: UUID(), callbackQueue: queue)
        let firstInstalled = await waitUntil { first.isDelegateInstalled }
        XCTAssertTrue(firstInstalled)

        let second = FakePeripheral(queue: queue)
        session.attach(io: second, peripheralID: UUID(), callbackQueue: queue)

        let switched = await waitUntil(timeout: .seconds(1)) {
            !first.isDelegateInstalled && second.isDelegateInstalled
        }
        XCTAssertTrue(switched)
        XCTAssertEqual(first.calls.last, .removeDelegate)

        // Callbacks for the old peripheral no longer reach the session.
        let secondReady = await waitUntil { session.deviceStatus.batteryLevel == 77 }
        XCTAssertTrue(secondReady)
        first.push(FakePeripheral.batteryID, data: Data([1]))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(session.deviceStatus.batteryLevel, 77)
    }

    func testSamePeripheralReattachAfterDetachWaitsForDelay() async throws {
        try await assertSamePeripheralReattachWaits(detachFirst: true)
    }

    func testSamePeripheralReattachWithoutDetachWaitsForDelay() async throws {
        try await assertSamePeripheralReattachWaits(detachFirst: false)
    }

    private func assertSamePeripheralReattachWaits(detachFirst: Bool) async throws {
        let session = makeSession(reattachDelay: .milliseconds(300))
        let peripheralID = UUID()
        let first = FakePeripheral(queue: queue)
        session.attach(io: first, peripheralID: peripheralID, callbackQueue: queue)
        let firstInstalled = await waitUntil { first.isDelegateInstalled }
        XCTAssertTrue(firstInstalled)

        if detachFirst { session.detach() }
        let reattachedAt = ContinuousClock.now
        let second = FakePeripheral(queue: queue)
        session.attach(io: second, peripheralID: peripheralID, callbackQueue: queue)
        XCTAssertTrue(session.isAttached)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(first.isDelegateInstalled)
        XCTAssertEqual(second.calls, [], "reattach did not wait for the delay")

        let secondInstalled = await waitUntil { second.isDelegateInstalled }
        XCTAssertTrue(secondInstalled)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - reattachedAt, .milliseconds(300))
        let ready = await waitUntil { session.deviceStatus.batteryLevel == 77 }
        XCTAssertTrue(ready)
    }

    func testSamePeripheralReattachDelayIsCancelledByDetach() async throws {
        let session = makeSession(reattachDelay: .milliseconds(100))
        let peripheralID = UUID()
        let first = FakePeripheral(queue: queue)
        session.attach(io: first, peripheralID: peripheralID, callbackQueue: queue)
        session.detach()

        let second = FakePeripheral(queue: queue)
        session.attach(io: second, peripheralID: peripheralID, callbackQueue: queue)
        session.detach()

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(second.calls.filter { $0 != .removeDelegate }, [])
        XCTAssertFalse(second.isDelegateInstalled)
        XCTAssertFalse(session.isAttached)
    }

    func testSamePeripheralReattachDelayIsCancelledByAttachingAnotherPeripheral() async throws {
        let session = makeSession(reattachDelay: .milliseconds(100))
        let peripheralID = UUID()
        let first = FakePeripheral(queue: queue)
        session.attach(io: first, peripheralID: peripheralID, callbackQueue: queue)
        session.detach()

        let second = FakePeripheral(queue: queue)
        session.attach(io: second, peripheralID: peripheralID, callbackQueue: queue)
        let third = FakePeripheral(queue: queue)
        session.attach(io: third, peripheralID: UUID(), callbackQueue: queue)

        let thirdInstalled = await waitUntil { third.isDelegateInstalled }
        XCTAssertTrue(thirdInstalled)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(second.isDelegateInstalled)
        XCTAssertFalse(second.calls.contains(.installDelegate))
        XCTAssertTrue(third.isDelegateInstalled)
    }
}

// MARK: - Fake peripheral

/// A `DNAPeripheralIO` that answers like a DNA sensor, asynchronously on the
/// callback queue, and records how it was used.
final class FakePeripheral: DNAPeripheralIO, @unchecked Sendable {
    enum Call: Equatable {
        case installDelegate
        case removeDelegate
        case discoverServices
        case discoverCharacteristics(CBUUID)
        case enableNotifications(CBUUID)
        case read(CBUUID)
    }

    static var measurement: CBUUID { CBUUID(string: "0bcb0002-0be0-4c5a-8f2b-ccb9e8cdbb1f") }
    static var measurementID: DNACharacteristicID {
        DNACharacteristicID(service: DNAUUIDs.dnaSensorService, characteristic: measurement)
    }
    static var batteryID: DNACharacteristicID {
        DNACharacteristicID(service: DNAUUIDs.batteryService, characteristic: DNAUUIDs.batteryLevel)
    }
    static var deviceInfoCharacteristics: [CBUUID] { [
        DNAUUIDs.manufacturerNameString,
        DNAUUIDs.modelNumberString,
        DNAUUIDs.serialNumberString,
        DNAUUIDs.hardwareRevisionString,
        DNAUUIDs.firmwareRevisionString,
    ] }
    static let expectedDeviceInfo: DNADeviceInfo = {
        var info = DNADeviceInfo()
        info.manufacturerName = "DiveHub"
        info.modelNumber = "DNA"
        info.serialNumber = "SN-1"
        info.hardwareRevision = "1.0"
        info.firmwareRevision = "2.0"
        return info
    }()
    static let readingData = Data([0x04, 0x01, 0x12, 0x00, 0x34, 0x00, 0x64, 0x27])

    private static var gatt: [(service: CBUUID, characteristics: [DNACharacteristicDescriptor])] { [
        (DNAUUIDs.dnaSensorService, [
            DNACharacteristicDescriptor(id: measurementID, properties: [.notify]),
        ]),
        (DNAUUIDs.deviceInformationService, deviceInfoCharacteristics.map {
            DNACharacteristicDescriptor(
                id: DNACharacteristicID(service: DNAUUIDs.deviceInformationService, characteristic: $0),
                properties: [.read]
            )
        }),
        (DNAUUIDs.batteryService, [
            DNACharacteristicDescriptor(id: batteryID, properties: [.read, .notify]),
        ]),
    ] }

    private static var values: [CBUUID: Data] { [
        DNAUUIDs.manufacturerNameString: Data("DiveHub".utf8),
        DNAUUIDs.modelNumberString: Data("DNA".utf8),
        DNAUUIDs.serialNumberString: Data("SN-1".utf8),
        DNAUUIDs.hardwareRevisionString: Data("1.0".utf8),
        DNAUUIDs.firmwareRevisionString: Data("2.0".utf8),
        DNAUUIDs.batteryLevel: Data([77]),
    ] }

    let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<ObjectIdentifier>()
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _offQueueCalls = 0
    private var _outstanding = 0
    private var _maxOutstanding = 0
    private var _isDelegateInstalled = false

    weak var driver: DNAPeripheralDriver?
    var respondsAutomatically = true
    var silentCharacteristicDiscovery: Set<CBUUID> = []

    init(queue: DispatchQueue) {
        self.queue = queue
        queue.setSpecific(key: queueKey, value: ObjectIdentifier(queue))
    }

    var calls: [Call] { lock.withLock { _calls } }
    var offQueueCalls: Int { lock.withLock { _offQueueCalls } }
    var maxOutstanding: Int { lock.withLock { _maxOutstanding } }
    var isDelegateInstalled: Bool { lock.withLock { _isDelegateInstalled } }

    /// Delivers a value callback as if CoreBluetooth had already queued it.
    func push(_ characteristic: DNACharacteristicID, data: Data) {
        queue.async { [self] in
            driver?.didUpdateValue(for: characteristic, data: data, error: nil)
        }
    }

    // MARK: DNAPeripheralIO

    func installDelegate() {
        record(.installDelegate) { $0._isDelegateInstalled = true }
    }

    func removeDelegate() {
        record(.removeDelegate) { $0._isDelegateInstalled = false }
    }

    func discoverServices(_ serviceUUIDs: [CBUUID]) {
        record(.discoverServices, request: true)
        respond { driver in
            let found = Self.gatt.map(\.service).filter(serviceUUIDs.contains)
            driver.didDiscoverServices(found, error: nil)
        }
    }

    func discoverCharacteristics(_ characteristicUUIDs: [CBUUID]?, forService service: CBUUID) -> Bool {
        record(.discoverCharacteristics(service), request: true)
        guard !silentCharacteristicDiscovery.contains(service) else { return true }
        respond { driver in
            let characteristics = (Self.gatt.first { $0.service == service }?.characteristics ?? [])
                .filter { characteristicUUIDs?.contains($0.id.characteristic) ?? true }
            driver.didDiscoverCharacteristics(forService: service, characteristics, error: nil)
        }
        return true
    }

    func enableNotifications(for characteristic: DNACharacteristicID) -> Bool {
        record(.enableNotifications(characteristic.characteristic), request: true)
        respond { $0.didUpdateNotificationState(for: characteristic, error: nil) }
        return true
    }

    func readValue(for characteristic: DNACharacteristicID) -> Bool {
        record(.read(characteristic.characteristic), request: true)
        respond { driver in
            driver.didUpdateValue(
                for: characteristic,
                data: Self.values[characteristic.characteristic],
                error: nil
            )
        }
        return true
    }

    private func record(
        _ call: Call,
        request: Bool = false,
        update: (FakePeripheral) -> Void = { _ in }
    ) {
        let onQueue = DispatchQueue.getSpecific(key: queueKey) == ObjectIdentifier(queue)
        lock.withLock {
            _calls.append(call)
            if !onQueue { _offQueueCalls += 1 }
            if request {
                _outstanding += 1
                _maxOutstanding = max(_maxOutstanding, _outstanding)
            }
            update(self)
        }
    }

    /// Answers a request a little later on the callback queue, like CoreBluetooth.
    private func respond(_ answer: @escaping @Sendable (DNAPeripheralDriver) -> Void) {
        guard respondsAutomatically else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(2)) { [self] in
            lock.withLock { _outstanding -= 1 }
            guard isDelegateInstalled, let driver else { return }
            answer(driver)
        }
    }
}

// MARK: - Helpers

@MainActor
private final class EventRecorder {
    private(set) var events: [DNASensorEvent] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<DNASensorEvent>) {
        task = Task { @MainActor [weak self] in
            for await event in stream {
                self?.events.append(event)
            }
        }
    }

    deinit {
        task?.cancel()
    }
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}
