import Foundation
import HealthKit

public struct SyncBatchSummary: Equatable, Sendable {
    public let totalDownloaded: Int
    public let newlySaved: [BloodPressureReading]
    public let skippedDuplicates: Int
    public let skippedDefaultDates: Int
    public let timestamp: Date
}

/// Handles HealthKit authorization, duplicate detection against Apple Health, and correlated
/// Blood Pressure + Heart Rate + Arrhythmia writing.
public final class HealthKitManager {
    private let healthStore = HKHealthStore()

    public var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    private var systolicType: HKQuantityType {
        HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic)!
    }

    private var diastolicType: HKQuantityType {
        HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic)!
    }

    private var heartRateType: HKQuantityType {
        HKQuantityType.quantityType(forIdentifier: .heartRate)!
    }

    private var bloodPressureCorrelationType: HKCorrelationType {
        HKCorrelationType.correlationType(forIdentifier: .bloodPressure)!
    }

    private var skippedHeartbeatCategoryType: HKCategoryType {
        HKCategoryType.categoryType(forIdentifier: .skippedHeartbeat)!
    }

    public init() {}

    /// Requests HealthKit write & read permissions.
    /// Note: HealthKit requires requesting constituent `.bloodPressureSystolic` and `.bloodPressureDiastolic`
    /// types (never `HKCorrelationTypeIdentifierBloodPressure` directly, which throws an exception).
    public func requestAuthorization() async throws {
        guard isAvailable else {
            throw NSError(
                domain: "BPTrack.HealthKit",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Apple Health is not available on this device."]
            )
        }

        let shareTypes: Set<HKSampleType> = [
            systolicType,
            diastolicType,
            heartRateType,
            skippedHeartbeatCategoryType
        ]

        let readTypes: Set<HKObjectType> = [
            systolicType,
            diastolicType,
            heartRateType
        ]

        try await healthStore.requestAuthorization(toShare: shareTypes, read: readTypes)
    }

    /// Checks whether Apple Health already has a Blood Pressure reading within ±2 seconds of `date`.
    /// Returns `false` if the HealthKit database is temporarily locked (e.g. background BLE sync on Lock Screen)
    /// so the caller can safely rely on the lock-exempt local ledger (`SyncedRecordsStore`).
    public func existsInHealthKit(around date: Date, toleranceSeconds: TimeInterval = 2.0) async -> Bool {
        guard isAvailable else { return false }

        let start = date.addingTimeInterval(-toleranceSeconds)
        let end = date.addingTimeInterval(toleranceSeconds)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: systolicType,
                predicate: predicate,
                limit: 1,
                sortDescriptors: nil
            ) { _, samples, error in
                if let hkError = error as? HKError, hkError.code == .errorDatabaseInaccessible {
                    // Device is locked in background; fall back to local SyncedRecordsStore
                    continuation.resume(returning: false)
                    return
                }
                let found = (samples?.isEmpty == false)
                continuation.resume(returning: found)
            }
            healthStore.execute(query)
        }
    }

    /// Writes a correlated Blood Pressure sample (Systolic + Diastolic), Heart Rate sample,
    /// and Arrhythmia metadata (plus optional Skipped Heartbeat symptom when `arrhythmia == true`)
    /// into Apple Health at the exact reading timestamp.
    public func saveReading(
        _ reading: BloodPressureReading,
        logArrhythmiaSymptom: Bool = true
    ) async throws {
        guard isAvailable else { return }

        let mmHg = HKUnit.millimeterOfMercury()
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())

        let device = HKDevice(
            name: "iHealth Track",
            manufacturer: "iHealth",
            model: "KN-550BT",
            hardwareVersion: nil,
            firmwareVersion: nil,
            softwareVersion: nil,
            localIdentifier: "KN-550BT",
            udiDeviceIdentifier: nil
        )

        let sharedMetadata: [String: Any] = [
            "ArrhythmiaDetected": reading.arrhythmia,
            "BodyMovementDetected": reading.bodyMovement,
            "SourceDevice": "iHealth Track KN-550BT"
        ]

        var bpMetadata = sharedMetadata
        bpMetadata[HKMetadataKeyExternalUUID] = reading.healthKitBPUUID

        let systolicQuantity = HKQuantity(unit: mmHg, doubleValue: Double(reading.systolic))
        let diastolicQuantity = HKQuantity(unit: mmHg, doubleValue: Double(reading.diastolic))

        let systolicSample = HKQuantitySample(
            type: systolicType,
            quantity: systolicQuantity,
            start: reading.timestamp,
            end: reading.timestamp,
            device: device,
            metadata: bpMetadata
        )

        let diastolicSample = HKQuantitySample(
            type: diastolicType,
            quantity: diastolicQuantity,
            start: reading.timestamp,
            end: reading.timestamp,
            device: device,
            metadata: bpMetadata
        )

        let bpCorrelation = HKCorrelation(
            type: bloodPressureCorrelationType,
            start: reading.timestamp,
            end: reading.timestamp,
            objects: [systolicSample, diastolicSample],
            device: device,
            metadata: bpMetadata
        )

        var objectsToSave: [HKObject] = [bpCorrelation]

        if reading.heartRate > 0 {
            var hrMetadata = sharedMetadata
            hrMetadata[HKMetadataKeyExternalUUID] = reading.healthKitHRUUID
            hrMetadata[HKMetadataKeyHeartRateMotionContext] = NSNumber(
                value: HKHeartRateMotionContext.sedentary.rawValue
            )

            let hrQuantity = HKQuantity(unit: bpmUnit, doubleValue: Double(reading.heartRate))
            let hrSample = HKQuantitySample(
                type: heartRateType,
                quantity: hrQuantity,
                start: reading.timestamp,
                end: reading.timestamp,
                device: device,
                metadata: hrMetadata
            )
            objectsToSave.append(hrSample)
        }

        if reading.arrhythmia && logArrhythmiaSymptom {
            var symptomMeta = sharedMetadata
            symptomMeta[HKMetadataKeyExternalUUID] = "kn550bt-arr-\(Int(reading.timestamp.timeIntervalSince1970.rounded()))"
            let symptomSample = HKCategorySample(
                type: skippedHeartbeatCategoryType,
                value: HKCategoryValueSeverity.unspecified.rawValue,
                start: reading.timestamp,
                end: reading.timestamp,
                device: device,
                metadata: symptomMeta
            )
            objectsToSave.append(symptomSample)
        }

        try await healthStore.save(objectsToSave)
    }
}
