# AGENTS.md

> **Note to AI Agents:** This file provides context, architectural decisions, and development guidelines for working on `LibDNA`. Read this before making changes.

## Project Overview

`LibDNA` is a Swift package for the Divesoft DNA Bluetooth Oxygen Sensor. It owns the DNA sensor service/characteristic protocol for an already-connected `CBPeripheral`; apps own reusable BLE scanning and central-manager link lifecycles.

## Architecture & Patterns

### 1. Concurrency Model (Swift 6)
- **Strict Concurrency** is enabled.
- **`@MainActor`**: `DNASensorSession` is isolated to the Main Actor. This greatly simplifies state management for UI-driven apps (Common case for iOS/macOS).
- **`Sendable`**: All data models (`DNASensorReading`, `DNADeviceInfo`, `DNADeviceStatus`) are `Sendable`.
- **CoreBluetooth Isolation**:
    - `attach(to:callbackQueue:)` takes the serial queue the app's `CBCentralManager` was created with. Every `CBPeripheral`, `CBService` and `CBCharacteristic` call and property read happens on that queue, because CoreBluetooth delivers the peripheral's delegate callbacks there.
    - `DNAPeripheralDriver` holds all protocol state, confined to that queue (checked with `dispatchPrecondition` in debug builds). Delegate callbacks enter it synchronously; `DNACoreBluetoothPeripheral` copies CoreBluetooth objects into plain values (`DNACharacteristicID`, properties, `Data`) before they reach the driver.
    - Only `DNACharacteristicValue` (UUID, flag, `Data`) crosses to the main actor, via `DispatchQueue.main.async`, tagged with the attachment's session ID. The session drops values whose ID is no longer current.
    - The driver is a queue-confined class rather than an actor on a `DispatchSerialQueue` executor: `assumeIsolated` from a plain dispatch block needs `checkIsolated` runtime support that iOS 17 does not have.

### 2. Async/Await And Observation
- The library uses Swift Observation plus async streams.
- **Observation**: Used for state properties (`isAttached`, `deviceStatus`) because they represent continuous state.
- **Async/Await**: Used for the stream of sensor readings (`readings: AsyncStream<DNASensorReading>`) because it feels more modern and natural for handling a "stream of events".

### 3. File Structure
- **`DNASensorSession.swift`**: The `@MainActor` session surface: attach/detach lifecycle, session tokens, the same-peripheral reattach delay, and UI-facing state and streams.
- **`DNAPeripheralDriver.swift`**: The queue-confined GATT protocol driver (discovery, notifications, one-shot metadata reads) and the `DNAPeripheralIO` seam tests fake.
- **`DNACoreBluetoothPeripheral.swift`**: `DNAPeripheralIO` over a real `CBPeripheral`; also its `CBPeripheralDelegate`.
- **`DNASensorData.swift`**: Data models (`DNASensorReading`, `DNADeviceInfo`, `DNASimulatedDevice`) and byte parsing logic. Parsing is done safely with bit-shifting.
- **`DNASensorEvent.swift`**: Public session events and cached device status snapshots.
- **`DNAUUIDs.swift`**: Public scan UUIDs via `DNASensorAdvertisement`; internal service/characteristic UUIDs stay hidden.

## Key Implementation Details

### Sensor Data Parsing
The sensor sends 8 bytes of data:
- Bytes 2-3: Raw Voltage (UInt16 LE) -> divide by 100.0 for mV.
- Bytes 4-5: Filtered Voltage (UInt16 LE) -> divide by 100.0 for mV.
- Bytes 6-7: Pressure (UInt16 LE) -> divide by 10.0 for hPa.

### BLE Stability
- The driver issues **one GATT request at a time** (`discoverCharacteristics`, `setNotifyValue`, `readValue`): the next goes out when the previous one's delegate callback arrives, or after a 3 s timeout.
- **Required vs optional:** finding the DNA service and a notifying reading characteristic in it, then enabling its notifications, is required. A discovery error, timeout or absence (`.readingCharacteristicNotFound`), or a notification error or timeout, fails the attach: the driver turns off what it enabled, clears its delegate, and the session emits `.attachFailed(_)` then `.attachmentChanged(isAttached: false)`. Discovery and metadata reads (device info, battery) are optional: a timeout skips them and a late answer is still applied.
- **Attach guards** run on the callback queue before the delegate is set: the peripheral must be `.connected`, and its delegate must be nil or one this session installed earlier. Otherwise the attach fails with `.peripheralNotConnected` / `.peripheralDelegateInUse` and the delegate is not touched.
- **Teardown** (`detach()`, reattach, failure, or the session being deallocated while attached) runs on the callback queue. While still connected and still the delegate, it calls `setNotifyValue(false)` for every characteristic this driver asked to notify, even if the enable is still pending. It does not check `isNotifying`, because a late enable would otherwise leave notifications on. It then clears the delegate only if it is still ours. If another owner has taken over the delegate, both steps leave the peripheral alone.
- **Reason**: The Divesoft DNA sensor's BLE stack can get overwhelmed if multiple requests are fired instantly, causing it to disconnect or ignore commands.
- Reattaching to the **same** peripheral waits 500 ms before talking to it again; `detach()` or another `attach` cancels that wait.

## Common Pitfalls

- **Scanner ownership**: apps or demos own `CBCentralManager` scanning, connection, disconnect, and Bluetooth authorization/state handling. `DNASensorSession.attach(to:callbackQueue:)` expects an already-connected peripheral and the central manager's own callback queue (`.main` if the central was created with a `nil` queue). Always pass the same queue for the same peripheral: release builds cannot detect a mismatch.
- **"N/A" Device Info**: `DNAClient` uses a debounce logic because device info characteristics arrive asynchronously and potentially out of order.
- **Permissions**: Code running on macOS needs `Privacy - Bluetooth Always Usage Description` in `Info.plist` (app) or terminal permissions (CLI).

## Verification
Always verify changes by running the CLI:
```bash
swift run DNAClient
```
It should:
1. Scan and find the device.
2. Connect.
3. Print full device info (No N/A).
4. Prompt for calibration (showing live `Volt` and `Press` readings).
5. Stream readable PO2/Voltage values after calibration.

**Note**: The CLI owns a tiny scanner and "auto-connect" logic by automatically picking the first discovered device. The library itself does not scan or auto-connect.
