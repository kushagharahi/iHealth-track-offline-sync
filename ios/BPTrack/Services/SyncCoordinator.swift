import Foundation
import Combine
import UserNotifications
import UIKit

/// Lock-screen-accessible (`FileProtectionType.none`) local ledger so background BLE syncs
/// never log duplicate readings even while the iPhone is locked and HealthKit queries are inaccessible.
public final class SyncedRecordsStore {
    private struct PersistedData: Codable {
        var syncedKeys: Set<String>
        var syncedHistory: [BloodPressureReading]
        var lastSyncSummary: LastSyncRecord?
    }

    public struct LastSyncRecord: Codable, Equatable, Sendable {
        public let date: Date
        public let newlySavedCount: Int
        public let skippedDuplicateCount: Int
        public let skippedDefaultDateCount: Int
    }

    private let fileURL: URL
    private var state: PersistedData

    public init() {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = baseDir.appendingPathComponent("BPTrack", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: appDir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.none]
        )
        self.fileURL = appDir.appendingPathComponent("synced_ledger.json")

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(PersistedData.self, from: data) {
            self.state = decoded
        } else {
            self.state = PersistedData(syncedKeys: [], syncedHistory: [], lastSyncSummary: nil)
        }
    }

    public var history: [BloodPressureReading] {
        state.syncedHistory.sorted { $0.timestamp > $1.timestamp }
    }

    public var lastSyncSummary: LastSyncRecord? {
        state.lastSyncSummary
    }

    public func isSynced(_ key: String) -> Bool {
        state.syncedKeys.contains(key)
    }

    public func markSynced(_ reading: BloodPressureReading, recordInHistory: Bool = true) {
        state.syncedKeys.insert(reading.dedupKey)
        if recordInHistory && !state.syncedHistory.contains(where: { $0.dedupKey == reading.dedupKey }) {
            state.syncedHistory.append(reading)
        }
        persist()
    }

    public func updateLastSummary(_ summary: LastSyncRecord) {
        state.lastSyncSummary = summary
        persist()
    }

    private func persist() {
        guard let encoded = try? JSONEncoder().encode(state) else { return }
        try? encoded.write(to: fileURL, options: [.atomic, .noFileProtection])
    }
}

/// Central coordinator bridging `KN550BTManager` (BLE) and `HealthKitManager` (Apple Health).
@MainActor
public final class SyncCoordinator: ObservableObject {
    public static let shared = SyncCoordinator()

    @Published public private(set) var syncState: CuffSyncState = .waitingForCuff(pairedUUID: nil)
    @Published public private(set) var pairedUUID: String?
    @Published public private(set) var history: [BloodPressureReading] = []
    @Published public private(set) var lastSummary: SyncedRecordsStore.LastSyncRecord?
    @Published public private(set) var debugLogs: [String] = []
    @Published public private(set) var healthAuthError: String?

    @Published public var logArrhythmiaSymptom: Bool {
        didSet { UserDefaults.standard.set(logArrhythmiaSymptom, forKey: "settings.logArrhythmiaSymptom") }
    }

    @Published public var notifyOnSync: Bool {
        didSet { UserDefaults.standard.set(notifyOnSync, forKey: "settings.notifyOnSync") }
    }

    private let bleManager = KN550BTManager()
    private let healthManager = HealthKitManager()
    private let store = SyncedRecordsStore()

    private init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "settings.logArrhythmiaSymptom": true,
            "settings.notifyOnSync": true
        ])
        self.logArrhythmiaSymptom = defaults.bool(forKey: "settings.logArrhythmiaSymptom")
        self.notifyOnSync = defaults.bool(forKey: "settings.notifyOnSync")

        self.history = store.history
        self.lastSummary = store.lastSyncSummary
        self.pairedUUID = bleManager.pairedPeripheralUUIDString

        wireCallbacks()
    }

    public func onAppAppear() {
        Task {
            await requestPermissionsIfNeeded()
            bleManager.ensureArmedForAutoSync(inForeground: true)
        }
    }

    public func onAppBackground() {
        bleManager.ensureArmedForAutoSync(inForeground: false)
    }

    public func syncNow() {
        bleManager.syncNow()
    }

    public func forgetPairedCuff() {
        bleManager.forgetPairedCuff()
        pairedUUID = nil
    }

    public func clearDebugLogs() {
        debugLogs.removeAll()
    }

    public func requestPermissionsIfNeeded() async {
        do {
            try await healthManager.requestAuthorization()
            healthAuthError = nil
        } catch {
            healthAuthError = error.localizedDescription
        }

        if notifyOnSync {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        }
    }

    private func wireCallbacks() {
        bleManager.onStateChanged = { [weak self] newState in
            guard let self else { return }
            self.syncState = newState
            self.pairedUUID = self.bleManager.pairedPeripheralUUIDString
        }

        bleManager.onDebugLog = { [weak self] line in
            guard let self else { return }
            self.debugLogs.append(line)
            if self.debugLogs.count > 250 {
                self.debugLogs.removeFirst(self.debugLogs.count - 250)
            }
        }

        bleManager.onReadingsDownloaded = { [weak self] readings in
            guard let self else { return }
            Task {
                await self.processDownloadedReadings(readings)
            }
        }
    }

    private func processDownloadedReadings(_ readings: [BloodPressureReading]) async {
        let sorted = readings.sorted { $0.timestamp < $1.timestamp }

        var newlySaved: [BloodPressureReading] = []
        var skippedDuplicates = 0
        var skippedDefaultDates = 0
        var seenInBatch = Set<String>()

        for reading in sorted {
            // 1. Reject factory-reset / uncalibrated timestamps (e.g. 2023-01-01 or bit 0x01)
            if reading.isDefaultOrUncalibratedDate {
                skippedDefaultDates += 1
                appendLog("⏭️ Skipped uncalibrated/default date reading: \(reading.systolic)/\(reading.diastolic) (\(reading.year))")
                continue
            }

            // 2. Reject within-batch & local ledger duplicates
            if seenInBatch.contains(reading.dedupKey) || store.isSynced(reading.dedupKey) {
                skippedDuplicates += 1
                continue
            }
            seenInBatch.insert(reading.dedupKey)

            // 3. Double-check HealthKit directly so reinstalling the app never creates duplicates
            let alreadyInHealth = await healthManager.existsInHealthKit(around: reading.timestamp)
            if alreadyInHealth {
                store.markSynced(reading, recordInHistory: true)
                skippedDuplicates += 1
                appendLog("⏭️ Already in Apple Health: \(reading.systolic)/\(reading.diastolic) @ \(reading.timestamp)")
                continue
            }

            // 4. Write to Apple Health
            do {
                try await healthManager.saveReading(reading, logArrhythmiaSymptom: logArrhythmiaSymptom)
                store.markSynced(reading, recordInHistory: true)
                newlySaved.append(reading)
                appendLog("❤️ Saved to Apple Health: \(reading.systolic)/\(reading.diastolic) mmHg, \(reading.heartRate) bpm\(reading.arrhythmia ? " [ARRHYTHMIA]" : "")")
            } catch {
                appendLog("❌ HealthKit save error: \(error.localizedDescription)")
                healthAuthError = "HealthKit write failed: \(error.localizedDescription)"
            }
        }

        let summary = SyncedRecordsStore.LastSyncRecord(
            date: Date(),
            newlySavedCount: newlySaved.count,
            skippedDuplicateCount: skippedDuplicates,
            skippedDefaultDateCount: skippedDefaultDates
        )
        store.updateLastSummary(summary)
        self.history = store.history
        self.lastSummary = summary

        if !newlySaved.isEmpty {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)

            if notifyOnSync && UIApplication.shared.applicationState != .active {
                sendSyncNotification(for: newlySaved)
            }
        }
    }

    private func sendSyncNotification(for saved: [BloodPressureReading]) {
        guard let latest = saved.last else { return }
        let content = UNMutableNotificationContent()
        if saved.count == 1 {
            content.title = "Blood Pressure Logged"
            let arrNote = latest.arrhythmia ? " • ⚠️ Irregular Rhythm" : ""
            content.body = "\(latest.systolic)/\(latest.diastolic) mmHg • \(latest.heartRate) bpm\(arrNote)"
        } else {
            content.title = "Logged \(saved.count) BP Readings"
            content.body = "Latest: \(latest.systolic)/\(latest.diastolic) mmHg • \(latest.heartRate) bpm"
        }
        content.sound = .default

        let req = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        debugLogs.append("[\(formatter.string(from: Date()))] \(message)")
    }
}
