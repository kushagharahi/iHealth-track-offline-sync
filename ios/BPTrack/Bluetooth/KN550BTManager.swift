import Foundation
import CoreBluetooth
import UIKit

/// Connection and protocol sync states surfaced to the UI.
public enum CuffSyncState: Equatable, Sendable {
    case bluetoothUnavailable(String)
    case waitingForCuff(pairedUUID: String?)
    case scanning
    case connecting(String)
    case authenticating
    case syncingClock
    case queryingRecords
    case downloadingRecords(expected: Int)
    case completed(downloadedCount: Int)
    case failed(String)

    public var statusText: String {
        switch self {
        case .bluetoothUnavailable(let reason):
            return reason
        case .waitingForCuff(let uuid):
            if uuid != nil {
                return "Background auto-sync armed — just take BP or press 'M'"
            } else {
                return "Press 'M' on cuff once to pair & enable background sync"
            }
        case .scanning:
            return "Scanning for KN-550BT (press 'M' on cuff)…"
        case .connecting(let name):
            return "Connecting to \(name)…"
        case .authenticating:
            return "Authenticating (XXTEA2)…"
        case .syncingClock:
            return "Syncing cuff date & time…"
        case .queryingRecords:
            return "Checking offline memory…"
        case .downloadingRecords(let expected):
            return "Downloading \(expected) reading\(expected == 1 ? "" : "s")…"
        case .completed(let count):
            return count == 0 ? "Synced — background auto-sync armed" : "Downloaded \(count) reading\(count == 1 ? "" : "s")"
        case .failed(let message):
            return message
        }
    }

    public var isBusy: Bool {
        switch self {
        case .connecting, .authenticating, .syncingClock, .queryingRecords, .downloadingRecords:
            return true
        default:
            return false
        }
    }
}

/// Manages CoreBluetooth discovery, zero-touch background auto-sync (`bluetooth-central`),
/// XXTEA2 authentication, clock calibration, and offline record transfer for KN-550BT.
public final class KN550BTManager: NSObject {
    public static let restoreIdentifier = "dev.ihealth.bptrack.central"
    private static let savedPeripheralUUIDKey = "kn550bt.savedPeripheralUUID"

    private let serviceUUID = CBUUID(string: KN550BTProtocol.serviceUUIDString)
    private let writeCharUUID = CBUUID(string: KN550BTProtocol.writeCharUUIDString)
    private let notifyCharUUID = CBUUID(string: KN550BTProtocol.notifyCharUUIDString)

    private let bleQueue = DispatchQueue(label: "dev.ihealth.bptrack.ble", qos: .userInitiated)
    private var centralManager: CBCentralManager!

    private var targetPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private var unpacker = KN550BTStreamUnpacker()
    private var seqID: UInt8 = 1
    private var offlineRawBuffer: [UInt8] = []
    private var expectedRecordCount: Int = 0
    private var isAuthenticated = false
    private var didFinishSession = false
    private var didAttemptFullServiceDiscovery = false
    private var isWaitingCooldown = false

    private var txQueue: [[UInt8]] = []
    private var isDrainingTX = false

    private var sessionTimeoutWorkItem: DispatchWorkItem?
    private var rearmWorkItem: DispatchWorkItem?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    public var onStateChanged: ((CuffSyncState) -> Void)?
    public var onReadingsDownloaded: (([BloodPressureReading]) -> Void)?
    public var onDebugLog: ((String) -> Void)?

    public var pairedPeripheralUUIDString: String? {
        UserDefaults.standard.string(forKey: Self.savedPeripheralUUIDKey)
    }

    public override init() {
        super.init()
        centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )
    }

    // MARK: - Public Controls

    /// Starts an active foreground scan/connect immediately (cancels any post-sync cooldown).
    public func syncNow() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.rearmWorkItem?.cancel()
            self.rearmWorkItem = nil
            self.isWaitingCooldown = false

            guard self.centralManager.state == .poweredOn else {
                self.publishState(self.unavailableState(for: self.centralManager.state))
                return
            }

            if let current = self.targetPeripheral, current.state == .connected {
                self.log("Already connected to \(current.name ?? current.identifier.uuidString)")
                return
            }

            self.armConnection(activeScan: true)
        }
    }

    /// Ensures passive background auto-connect AND service-UUID background scan are armed
    /// before the app suspends or whenever Bluetooth is powered on.
    public func ensureArmedForAutoSync(inForeground: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard self.centralManager.state == .poweredOn else { return }
            if let current = self.targetPeripheral, current.state == .connected {
                return
            }
            if self.isWaitingCooldown && inForeground {
                return
            }
            // If transitioning to background during a cooldown, arm immediately before iOS suspends us!
            if !inForeground && self.isWaitingCooldown {
                self.rearmWorkItem?.cancel()
                self.rearmWorkItem = nil
                self.isWaitingCooldown = false
            }
            self.armConnection(activeScan: inForeground)
        }
    }

    /// Forgets the saved cuff UUID and starts scanning for a new KN-550BT monitor.
    public func forgetPairedCuff() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.rearmWorkItem?.cancel()
            self.sessionTimeoutWorkItem?.cancel()
            self.isWaitingCooldown = false
            if let peripheral = self.targetPeripheral {
                self.centralManager.cancelPeripheralConnection(peripheral)
            }
            self.targetPeripheral = nil
            UserDefaults.standard.removeObject(forKey: Self.savedPeripheralUUIDKey)
            self.log("Cleared paired cuff UUID.")
            if self.centralManager.state == .poweredOn {
                self.armConnection(activeScan: true)
            } else {
                self.publishState(.waitingForCuff(pairedUUID: nil))
            }
        }
    }

    // MARK: - Connection & Session Lifecycle (runs on bleQueue)

    /// Registers BOTH:
    /// 1. Pending `centralManager.connect(knownPeripheral)` (wakes background app by peripheral UUID), AND
    /// 2. `centralManager.scanForPeripherals(withServices: [serviceUUID])` (wakes background app when
    ///    KN-550BT advertises `636f6d2e-6a69-7561-6e2e-646576000000`, even if iOS rotated/evicted the peripheral UUID).
    private func armConnection(activeScan: Bool) {
        isWaitingCooldown = false
        centralManager.stopScan()

        if let uuidString = pairedPeripheralUUIDString,
           let uuid = UUID(uuidString: uuidString),
           let known = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
            targetPeripheral = known
            known.delegate = self
            centralManager.connect(known, options: nil)
            publishState(.waitingForCuff(pairedUUID: uuidString))
        } else if pairedPeripheralUUIDString != nil {
            publishState(.waitingForCuff(pairedUUID: pairedPeripheralUUIDString))
        } else {
            publishState(.scanning)
        }

        // Always keep service-UUID scan active in background (and unfiltered scan in foreground if unpaired)
        // because KN-550BT broadcasts `serviceUUID` (`636f6d2e-6a69-7561-6e2e-646576000000`) in its advertisement packet!
        let scanServices: [CBUUID]? = (activeScan && pairedPeripheralUUIDString == nil) ? nil : [serviceUUID]
        centralManager.scanForPeripherals(withServices: scanServices, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        log("Armed BLE listener (services=\(scanServices != nil ? "KN550BT" : "all"), paired=\(pairedPeripheralUUIDString != nil))")
    }

    private func resetSessionState() {
        unpacker.reset()
        seqID = 1
        offlineRawBuffer.removeAll()
        expectedRecordCount = 0
        isAuthenticated = false
        didFinishSession = false
        didAttemptFullServiceDiscovery = false
        txQueue.removeAll()
        isDrainingTX = false
        writeCharacteristic = nil
        notifyCharacteristic = nil
    }

    private func beginBackgroundKeepAlive() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.backgroundTaskID != .invalid {
                return
            }
            self.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "KN550BT-BLE-Sync") { [weak self] in
                guard let self else { return }
                let expiringID = self.backgroundTaskID
                self.backgroundTaskID = .invalid
                // Guarantee BLE background scan/connect is re-armed BEFORE calling endBackgroundTask!
                self.bleQueue.async {
                    self.rearmWorkItem?.cancel()
                    self.rearmWorkItem = nil
                    if self.centralManager.state == .poweredOn {
                        self.armConnection(activeScan: false)
                    }
                    if expiringID != .invalid {
                        DispatchQueue.main.async {
                            UIApplication.shared.endBackgroundTask(expiringID)
                        }
                    }
                }
            }
        }
    }

    private func endBackgroundKeepAlive() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
    }

    private func scheduleSessionTimeout(seconds: TimeInterval = 22.0) {
        sessionTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.didFinishSession else { return }
            self.log("⏱️ BLE sync session timed out.")
            self.finishSessionWithError("Sync timed out before cuff finished responding.")
        }
        sessionTimeoutWorkItem = work
        bleQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func completeSessionSuccess(readings: [BloodPressureReading]) {
        guard !didFinishSession else { return }
        didFinishSession = true
        sessionTimeoutWorkItem?.cancel()

        log("✅ Sync finished with \(readings.count) total record(s) downloaded from cuff.")
        publishState(.completed(downloadedCount: readings.count))

        DispatchQueue.main.async { [weak self] in
            self?.onReadingsDownloaded?(readings)
        }

        if let peripheral = targetPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }

        // Hold our UIBackgroundTask alive during a 15s quiet window while the cuff turns off its radio,
        // then arm CoreBluetooth BEFORE releasing the background task so iOS never suspends us unarmed!
        scheduleRearmBeforeSuspending(preferredDelay: 15.0)
    }

    private func finishSessionWithError(_ message: String) {
        guard !didFinishSession else { return }
        didFinishSession = true
        sessionTimeoutWorkItem?.cancel()
        publishState(.failed(message))

        if let peripheral = targetPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        scheduleRearmBeforeSuspending(preferredDelay: 5.0)
    }

    private func scheduleRearmBeforeSuspending(preferredDelay: TimeInterval) {
        rearmWorkItem?.cancel()
        isWaitingCooldown = true

        let safeDelay: TimeInterval = DispatchQueue.main.sync {
            let remaining = UIApplication.shared.backgroundTimeRemaining
            if remaining < 600 {
                // Running in background: ensure we re-arm well before iOS background budget expires
                return max(1.0, min(preferredDelay, remaining - 6.0))
            }
            return preferredDelay
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isWaitingCooldown = false
            if self.centralManager.state == .poweredOn {
                self.armConnection(activeScan: false)
            }
            // Only end the background task AFTER CoreBluetooth scan + connect are registered!
            self.endBackgroundKeepAlive()
        }
        rearmWorkItem = work
        bleQueue.asyncAfter(deadline: .now() + safeDelay, execute: work)
    }

    // MARK: - Protocol Command Dispatch & TX Pacing

    private func sendCommand(_ payload: [UInt8]) {
        let chunks = KN550BTProtocol.packageCommand(payload, seqID: &seqID)
        enqueueRawChunks(chunks)
    }

    private func enqueueRawChunks(_ chunks: [[UInt8]]) {
        txQueue.append(contentsOf: chunks)
        drainTXQueueIfNeeded()
    }

    private func drainTXQueueIfNeeded() {
        guard !isDrainingTX, !txQueue.isEmpty else { return }
        guard let peripheral = targetPeripheral,
              peripheral.state == .connected,
              let writeChar = writeCharacteristic else {
            txQueue.removeAll()
            return
        }

        isDrainingTX = true
        let nextPacket = txQueue.removeFirst()
        let data = Data(nextPacket)
        let hex = nextPacket.map { String(format: "%02X", $0) }.joined()
        log("TX: \(hex)")

        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(data, for: writeChar, type: writeType)

        bleQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.isDrainingTX = false
            self.drainTXQueueIfNeeded()
        }
    }

    private func handleUnpackedFrame(_ frame: KN550BTStreamUnpacker.UnpackedFrame, from peripheral: CBPeripheral) {
        if frame.requiresAck {
            let ack = KN550BTProtocol.buildAck(
                stateID: frame.stateID,
                receivedSeqID: frame.seqID,
                nextSeqID: &seqID
            )
            enqueueRawChunks([ack])
        }

        switch frame.commandID {
        case 0xFB:
            log("🔐 Received 0xFB challenge (\(frame.data.count) bytes)")
            guard let fcPayload = KN550BTProtocol.buildAuthResponsePayload(fromChallenge: frame.data) else {
                finishSessionWithError("Invalid 0xFB authentication challenge length (\(frame.data.count)B).")
                return
            }
            sendCommand(fcPayload)

        case 0xFD:
            log("✅ XXTEA2 authentication succeeded!")
            isAuthenticated = true
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedPeripheralUUIDKey)

            publishState(.syncingClock)
            sendCommand(KN550BTProtocol.buildTimeSyncPayload())

            bleQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, !self.didFinishSession else { return }
                self.publishState(.queryingRecords)
                self.sendCommand(KN550BTProtocol.buildOfflineCountPayload())
            }

        case 0xFE:
            log("❌ Device rejected XXTEA2 authentication (0xFE).")
            finishSessionWithError("Authentication rejected by cuff (0xFE).")

        case 0x40:
            let count = frame.data.count >= 2 ? Int(frame.data[1]) : 0
            expectedRecordCount = count
            log("📊 Cuff reports \(count) offline record(s) in memory.")
            if count > 0 {
                publishState(.downloadingRecords(expected: count))
                offlineRawBuffer.removeAll()
                sendCommand(KN550BTProtocol.buildGetOfflineDataPayload())
            } else {
                completeSessionSuccess(readings: [])
            }

        case 0x4A:
            if frame.data.count < 2 {
                let parsed = KN550BTProtocol.parseOfflineRecords(offlineRawBuffer)
                completeSessionSuccess(readings: parsed)
                return
            }

            let remainingBatches = Int(frame.data[1])
            if frame.data.count > 2 {
                offlineRawBuffer.append(contentsOf: frame.data[2...])
            }
            log("📥 Received 0x4A batch (remaining=\(remainingBatches), buffer=\(offlineRawBuffer.count)B)")

            if remainingBatches != 0 {
                scheduleSessionTimeout(seconds: 22.0)
                sendCommand(KN550BTProtocol.buildGetOfflineDataPayload())
            } else {
                let parsed = KN550BTProtocol.parseOfflineRecords(offlineRawBuffer)
                completeSessionSuccess(readings: parsed)
            }

        default:
            log(String(format: "ℹ️ Unhandled cmd 0x%02X (%d bytes)", frame.commandID, frame.data.count))
        }
    }

    // MARK: - Helpers

    private func unavailableState(for state: CBManagerState) -> CuffSyncState {
        switch state {
        case .poweredOff:
            return .bluetoothUnavailable("Bluetooth is turned off.")
        case .unauthorized:
            return .bluetoothUnavailable("Bluetooth permission denied. Enable it in Settings.")
        case .unsupported:
            return .bluetoothUnavailable("Bluetooth LE is not supported on this device.")
        case .resetting:
            return .bluetoothUnavailable("Bluetooth is resetting…")
        default:
            return .bluetoothUnavailable("Waiting for Bluetooth…")
        }
    }

    private func publishState(_ state: CuffSyncState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(state)
        }
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        DispatchQueue.main.async { [weak self] in
            self?.onDebugLog?(line)
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension KN550BTManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        beginBackgroundKeepAlive()
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restored = peripherals.first {
            targetPeripheral = restored
            restored.delegate = self
            log("Woken in background by CoreBluetooth state restoration: \(restored.identifier.uuidString)")
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("Bluetooth powered on.")
            if let restored = targetPeripheral, restored.state == .connected {
                log("Resuming restored background connection to \(restored.identifier.uuidString)")
                beginBackgroundKeepAlive()
                resetSessionState()
                scheduleSessionTimeout()
                restored.discoverServices([serviceUUID])
            } else {
                let isActive = DispatchQueue.main.sync {
                    UIApplication.shared.applicationState == .active
                }
                armConnection(activeScan: isActive)
            }
        default:
            publishState(unavailableState(for: central.state))
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []

        let matchesSaved = peripheral.identifier.uuidString == pairedPeripheralUUIDString
        let matchesName = advName.localizedCaseInsensitiveContains("KN-550")
            || advName.localizedCaseInsensitiveContains("Track")
            || advName.localizedCaseInsensitiveContains("550BT")
        let matchesService = advServices.contains(serviceUUID)

        guard matchesSaved || matchesService || matchesName else {
            return
        }

        beginBackgroundKeepAlive()
        log("Discovered cuff: \(advName.isEmpty ? peripheral.identifier.uuidString : advName) (RSSI \(RSSI))")
        central.stopScan()

        targetPeripheral = peripheral
        peripheral.delegate = self
        publishState(.connecting(advName.isEmpty ? "KN-550BT" : advName))
        central.connect(peripheral, options: nil)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        central.stopScan()
        beginBackgroundKeepAlive()
        resetSessionState()

        let displayName = peripheral.name ?? "KN-550BT"
        log("🔌 Connected to \(displayName) [\(peripheral.identifier.uuidString)]")
        publishState(.connecting(displayName))
        scheduleSessionTimeout()
        peripheral.discoverServices([serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("⚠️ Failed to connect: \(error?.localizedDescription ?? "unknown error")")
        scheduleRearmBeforeSuspending(preferredDelay: 3.0)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        sessionTimeoutWorkItem?.cancel()
        if !didFinishSession {
            if isAuthenticated {
                log("Cuff disconnected early: \(error?.localizedDescription ?? "closed by cuff")")
                publishState(.failed("Cuff disconnected before sync completed."))
                scheduleRearmBeforeSuspending(preferredDelay: 4.0)
            } else {
                log("Disconnected before auth; re-arming background listener.")
                scheduleRearmBeforeSuspending(preferredDelay: 2.0)
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finishSessionWithError("Service discovery failed: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            if !didAttemptFullServiceDiscovery {
                didAttemptFullServiceDiscovery = true
                peripheral.discoverServices(nil)
            } else {
                finishSessionWithError("KN-550BT BLE service not found on peripheral.")
            }
            return
        }
        for service in services {
            peripheral.discoverCharacteristics([writeCharUUID, notifyCharUUID], for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            finishSessionWithError("Characteristic discovery failed: \(error.localizedDescription)")
            return
        }
        guard let characteristics = service.characteristics else { return }

        for char in characteristics {
            if char.uuid == writeCharUUID {
                writeCharacteristic = char
            } else if char.uuid == notifyCharUUID {
                notifyCharacteristic = char
            }
        }

        if let notifyChar = notifyCharacteristic, writeCharacteristic != nil {
            peripheral.setNotifyValue(true, for: notifyChar)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finishSessionWithError("Failed enabling BLE notifications: \(error.localizedDescription)")
            return
        }
        guard characteristic.uuid == notifyCharUUID, characteristic.isNotifying else { return }

        log("Notifications active — starting Step 1 Identify (0xFA)")
        publishState(.authenticating)
        sendCommand(KN550BTProtocol.buildIdentifyPayload())
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.uuid == notifyCharUUID, let data = characteristic.value else {
            return
        }
        let bytes = [UInt8](data)
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        log("RX: \(hex)")

        let frames = unpacker.append(bytes)
        for frame in frames {
            handleUnpackedFrame(frame, from: peripheral)
        }
    }
}
