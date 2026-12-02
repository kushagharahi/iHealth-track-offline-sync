import Foundation

/// A single blood pressure measurement downloaded from the iHealth Track (KN-550BT).
public struct BloodPressureReading: Codable, Identifiable, Equatable, Sendable {
    public var id: String { dedupKey }

    public let timestamp: Date
    public let year: Int
    public let systolic: Int
    public let diastolic: Int
    public let heartRate: Int
    public let arrhythmia: Bool
    public let bodyMovement: Bool
    /// Hardware bit (`record[10] & 0x01`) set by KN-550BT firmware >= 2.0.0 when the device
    /// clock had not been calibrated at the time of measurement.
    public let needsTimeCalibration: Bool

    public init(
        timestamp: Date,
        year: Int,
        systolic: Int,
        diastolic: Int,
        heartRate: Int,
        arrhythmia: Bool,
        bodyMovement: Bool,
        needsTimeCalibration: Bool
    ) {
        self.timestamp = timestamp
        self.year = year
        self.systolic = systolic
        self.diastolic = diastolic
        self.heartRate = heartRate
        self.arrhythmia = arrhythmia
        self.bodyMovement = bodyMovement
        self.needsTimeCalibration = needsTimeCalibration
    }

    /// True if the reading was recorded before the cuff's clock was synced after battery replacement
    /// (either flagged by the cuff's hardware `TIME_CALIBRATION` bit or using a factory-reset year <= 2024
    /// such as `2023-01-01`).
    public var isDefaultOrUncalibratedDate: Bool {
        if needsTimeCalibration { return true }
        if year <= 2024 { return true }
        // Reject timestamps in the far future (e.g. corrupted clock > 24h ahead)
        if timestamp.timeIntervalSinceNow > 86_400 { return true }
        return false
    }

    /// Deterministic deduplication key matching exact measurement second and vitals.
    public var dedupKey: String {
        let unix = Int(timestamp.timeIntervalSince1970.rounded())
        return "kn550bt-\(unix)-\(systolic)-\(diastolic)-\(heartRate)"
    }

    /// External UUID stored in HealthKit metadata for Blood Pressure correlation.
    public var healthKitBPUUID: String {
        let unix = Int(timestamp.timeIntervalSince1970.rounded())
        return "kn550bt-bp-\(unix)-\(systolic)-\(diastolic)"
    }

    /// External UUID stored in HealthKit metadata for Heart Rate sample.
    public var healthKitHRUUID: String {
        let unix = Int(timestamp.timeIntervalSince1970.rounded())
        return "kn550bt-hr-\(unix)-\(heartRate)"
    }
}

/// Pure-Swift implementation of the iHealth Track KN-550BT BLE wire protocol (`0xA1` / `XXTEA2`).
public enum KN550BTProtocol {
    public static let serviceUUIDString = "636f6d2e-6a69-7561-6e2e-646576000000" // "com.jiuan.dev"
    public static let writeCharUUIDString = "7265632e-6a69-7561-6e2e-646576000000" // "rec.jiuan.dev"
    public static let notifyCharUUIDString = "7365642e-6a69-7561-6e2e-646576000000" // "sed.jiuan.dev"

    public static let deviceType: UInt8 = 0xA1
    public static let txHeader: UInt8 = 0xB0
    public static let rxHeader: UInt8 = 0xA0

    /// 16-byte static device key extracted for KN-550BT (`IdentifyIns2`).
    public static let staticKey: [UInt8] = [
        25, 1, 7, 150, 242, 35, 26, 104,
        139, 84, 52, 98, 140, 87, 235, 25
    ]

    // MARK: - XXTEA2 Encryption

    public static func xxteaToUInt32s(_ data: [UInt8], includeLength: Bool) -> [UInt32] {
        let length = data.count
        var n = length >> 2
        if (length & 3) != 0 {
            n += 1
        }
        var result = [UInt32](repeating: 0, count: includeLength ? (n + 1) : n)
        if includeLength {
            result[n] = UInt32(length)
        }
        for i in 0..<length {
            let shift = UInt32((i & 3) << 3)
            result[i >> 2] |= UInt32(data[i]) << shift
        }
        return result
    }

    public static func xxteaToBytes(_ data: [UInt32], includeLength: Bool) -> [UInt8]? {
        var n = data.count
        if n == 0 { return [] }
        let length: Int
        if includeLength {
            n -= 1
            let encodedLength = Int(data[n])
            if encodedLength < n * 4 - 3 || encodedLength > n * 4 {
                return nil
            }
            length = encodedLength
        } else {
            length = n * 4
        }
        var result = [UInt8](repeating: 0, count: length)
        for i in 0..<length {
            let shift = UInt32((i & 3) << 3)
            result[i] = UInt8((data[i >> 2] >> shift) & 0xFF)
        }
        return result
    }

    /// Encrypts `data` using iHealth's XXTEA2 variant (`includeLength = true` on input, `false` on output).
    public static func xxtea2Encrypt(_ data: [UInt8], key: [UInt8]) -> [UInt8] {
        if data.isEmpty { return [] }
        var v = xxteaToUInt32s(data, includeLength: true)
        var keyBytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(16, key.count) {
            keyBytes[i] = key[i]
        }
        let k = xxteaToUInt32s(keyBytes, includeLength: false)
        let n = v.count - 1
        if n >= 1 {
            let q = 6 + 52 / (n + 1)
            var z = v[n]
            var sumVal: UInt32 = 0
            let delta: UInt32 = 0x9E3779B9
            for _ in 0..<q {
                sumVal = sumVal &+ delta
                let e = Int((sumVal >> 2) & 3)
                for p in 0..<n {
                    let y = v[p + 1]
                    let mx = (((z >> 5) ^ (y << 2)) &+ ((y >> 3) ^ (z << 4))) ^ ((sumVal ^ y) &+ (k[(p & 3) ^ e] ^ z))
                    z = v[p] &+ mx
                    v[p] = z
                }
                let p = n
                let y = v[0]
                let mx = (((z >> 5) ^ (y << 2)) &+ ((y >> 3) ^ (z << 4))) ^ ((sumVal ^ y) &+ (k[(p & 3) ^ e] ^ z))
                z = v[p] &+ mx
                v[p] = z
            }
        }
        return xxteaToBytes(v, includeLength: false) ?? []
    }

    /// Computes the `0xFC` authentication response payload from a 52-byte `0xFB` challenge body.
    public static func buildAuthResponsePayload(fromChallenge fbData: [UInt8]) -> [UInt8]? {
        guard fbData.count >= 52 else { return nil }
        let r2Stroke = Array(fbData[0..<16])
        let deviceID = Array(fbData[36..<52])
        let ka = xxtea2Encrypt(deviceID, key: staticKey)
        let r2 = xxtea2Encrypt(r2Stroke, key: ka)
        return [deviceType, 0xFC] + r2
    }

    // MARK: - Command Builders & Framing

    public static func buildIdentifyPayload(randomBytes: [UInt8]? = nil) -> [UInt8] {
        let r1: [UInt8]
        if let randomBytes, randomBytes.count == 16 {
            r1 = randomBytes
        } else {
            r1 = (0..<16).map { _ in UInt8.random(in: 0...127) }
        }
        return [deviceType, 0xFA] + r1
    }

    public static func buildTimeSyncPayload(date: Date = Date(), calendar: Calendar = .current) -> [UInt8] {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = UInt8(max(0, (comps.year ?? 2026) % 100))
        let month = UInt8(comps.month ?? 1)
        let day = UInt8(comps.day ?? 1)
        let hour = UInt8(comps.hour ?? 0)
        let minute = UInt8(comps.minute ?? 0)
        let second = UInt8(comps.second ?? 0)
        return [deviceType, 0x21, year, month, day, hour, minute, second]
    }

    public static func buildOfflineCountPayload(userGroup: UInt8 = 1) -> [UInt8] {
        [deviceType, 0x40, userGroup, 0x00, 0x00]
    }

    public static func buildGetOfflineDataPayload(userGroup: UInt8 = 1) -> [UInt8] {
        [deviceType, 0x4A, userGroup, 0x00, 0x00]
    }

    public static func buildClearOfflineDataPayload() -> [UInt8] {
        [deviceType, 0x47, 0x00, 0x00, 0x00]
    }

    /// Packages a command payload into a `0xB0` frame and slices it into 20-byte BLE MTU chunks.
    public static func packageCommand(_ payload: [UInt8], seqID: inout UInt8, mtu: Int = 20) -> [[UInt8]] {
        let size = payload.count
        var frame = [UInt8](repeating: 0, count: size + 5)
        frame[0] = txHeader
        frame[1] = UInt8((size + 2) & 0xFF)
        frame[2] = 0x00
        frame[3] = seqID
        seqID = UInt8((Int(seqID) + 2) & 0xFF)

        for i in 0..<size {
            frame[4 + i] = payload[i]
        }

        var checksum = 0
        for i in 2..<(frame.count - 1) {
            checksum = (checksum + Int(frame[i])) & 0xFF
        }
        frame[frame.count - 1] = UInt8(checksum)

        var chunks: [[UInt8]] = []
        var offset = 0
        while offset < frame.count {
            let end = min(offset + mtu, frame.count)
            chunks.append(Array(frame[offset..<end]))
            offset = end
        }
        return chunks
    }

    /// Builds the 6-byte protocol ACK frame for an incoming `0xA0` packet and updates `seqID`.
    public static func buildAck(stateID: UInt8, receivedSeqID: UInt8, nextSeqID: inout UInt8) -> [UInt8] {
        let offset = stateID & 0x0F
        let ackStateID = UInt8((0xA0 + Int(offset)) & 0xFF)
        let tempAsk = receivedSeqID == 0 ? 255 : (Int(receivedSeqID) - 1)
        let ackSeq = UInt8((tempAsk + 2) & 0xFF)

        var packet: [UInt8] = [txHeader, 0x03, ackStateID, ackSeq, deviceType, 0x00]
        let sum = (Int(packet[2]) + Int(packet[3]) + Int(packet[4])) & 0xFF
        packet[5] = UInt8(sum)

        let currentBag = Int(stateID & 0x0F)
        let expectedID = (Int(receivedSeqID) + currentBag * 2) & 0xFF
        nextSeqID = UInt8((expectedID + 2) & 0xFF)
        return packet
    }

    // MARK: - 11-Byte Record Parser

    /// Parses 11-byte KN-550BT offline records from the accumulated `0x4A` data buffer.
    public static func parseOfflineRecords(_ bytes: [UInt8], calendar: Calendar = .current) -> [BloodPressureReading] {
        var readings: [BloodPressureReading] = []
        let recordCount = bytes.count / 11
        guard recordCount > 0 else { return [] }

        for index in 0..<recordCount {
            let base = index * 11
            let fullYear = 2000 + Int(bytes[base])
            let month = Int(bytes[base + 1])
            let day = Int(bytes[base + 2])
            let hour = Int(bytes[base + 3])
            let minute = Int(bytes[base + 4])
            let second = Int(bytes[base + 5])

            let offset = Int(bytes[base + 6])
            let diastolic = Int(bytes[base + 7])
            let systolic = diastolic + offset
            let heartRate = Int(bytes[base + 8])
            let flags = bytes[base + 10]

            let arrhythmia = (flags & 0x80) != 0
            let bodyMovement = (flags & 0x10) != 0
            let needsTimeCalibration = (flags & 0x01) != 0

            var comps = DateComponents()
            comps.year = fullYear
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            comps.second = second

            guard
                (1...12).contains(month),
                (1...31).contains(day),
                (0...23).contains(hour),
                (0...59).contains(minute),
                (0...59).contains(second),
                let date = calendar.date(from: comps)
            else {
                continue
            }

            readings.append(
                BloodPressureReading(
                    timestamp: date,
                    year: fullYear,
                    systolic: systolic,
                    diastolic: diastolic,
                    heartRate: heartRate,
                    arrhythmia: arrhythmia,
                    bodyMovement: bodyMovement,
                    needsTimeCalibration: needsTimeCalibration
                )
            )
        }

        return readings
    }
}

/// Reassembles incoming `0xA0` frames split across arbitrary BLE GATT notification boundaries
/// (port of `BleUnPackageData2` from the iHealth SDK) and verifies frame checksums.
public struct KN550BTStreamUnpacker: Sendable {
    public struct UnpackedFrame: Equatable, Sendable {
        public let stateID: UInt8
        public let seqID: UInt8
        public let deviceType: UInt8
        public let commandID: UInt8
        /// Product payload bytes after `[0xA0, len, stateID, seqID, deviceType, cmdID]` and before `[checksum]`.
        public let data: [UInt8]

        public var requiresAck: Bool {
            (stateID & 0xF0) != 0xF0
        }
    }

    private var buffer: [UInt8] = []

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func append(_ chunk: [UInt8]) -> [UnpackedFrame] {
        buffer.append(contentsOf: chunk)
        var frames: [UnpackedFrame] = []

        while true {
            // Advance until 0xA0 start byte
            if let startIndex = buffer.firstIndex(of: KN550BTProtocol.rxHeader) {
                if startIndex > 0 {
                    buffer.removeFirst(startIndex)
                }
            } else {
                buffer.removeAll()
                break
            }

            // Need at least header + length + state + seq + devType + cmd + checksum = 7 bytes
            // (or 6 bytes minimum frame header check)
            guard buffer.count >= 6 else { break }

            let expectedTotalLength = Int(buffer[1]) + 3
            if expectedTotalLength < 6 || expectedTotalLength > 512 {
                // Malformed length byte; skip false 0xA0 header and rescan
                buffer.removeFirst(1)
                continue
            }

            guard buffer.count >= expectedTotalLength else {
                // Wait for remaining BLE notification chunk(s)
                break
            }

            let rawFrame = Array(buffer[0..<expectedTotalLength])
            buffer.removeFirst(expectedTotalLength)

            // A 6-byte 0xA0 frame ([0xA0, 0x03, state, seq, 0xA1, checksum]) is a transport-layer ACK
            if expectedTotalLength == 6 {
                continue
            }

            var sum = 0
            for i in 2..<(expectedTotalLength - 1) {
                sum = (sum + Int(rawFrame[i])) & 0xFF
            }
            let expectedChecksum = rawFrame[expectedTotalLength - 1]
            guard UInt8(sum) == expectedChecksum else {
                continue
            }

            let stateID = rawFrame[2]
            let seqID = rawFrame[3]
            let devType = rawFrame[4]
            let cmdID = rawFrame[5]
            let productData = expectedTotalLength > 7 ? Array(rawFrame[6..<(expectedTotalLength - 1)]) : []

            frames.append(
                UnpackedFrame(
                    stateID: stateID,
                    seqID: seqID,
                    deviceType: devType,
                    commandID: cmdID,
                    data: productData
                )
            )
        }

        return frames
    }
}
