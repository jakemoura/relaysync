import Foundation
import WhoopProtocol

/// Pure parser for the standard BLE Heart Rate Measurement characteristic (0x2A37).
/// Lifted from NOOP (`Strand/BLE/StandardHeartRate.swift`).
///
/// `rr` contains milliseconds converted from 1/1024-second units per the BLE spec.
/// `rrRawTicks` contains the raw u16 values before conversion. WHOOP 5.0 / MG
/// sends millisecond values directly on this characteristic (non-compliant with
/// the BLE spec), so WHOOP 5.0 callers MUST use `rrRawTicks`.
public enum StandardHeartRate {
    public static func parse(_ data: [UInt8]) -> (hr: Int, rr: [Int], rrRawTicks: [Int], contact: StandardHRContact)? {
        guard !data.isEmpty else { return nil }
        let flags = data[0]
        let contact = StandardHRContact.fromMeasurementFlags(flags)
        var idx = 1
        let hr: Int
        if flags & 0x01 != 0 { // 16-bit HR
            guard idx + 1 < data.count else { return nil }
            hr = Int(data[idx]) | (Int(data[idx + 1]) << 8)
            idx += 2
        } else { // 8-bit HR
            guard idx < data.count else { return nil }
            hr = Int(data[idx])
            idx += 1
        }
        if flags & 0x08 != 0 { idx += 2 } // skip Energy Expended (bit 3)
        var rr: [Int] = []
        var rrRawTicks: [Int] = []
        if (flags >> 4) & 0x01 != 0 { // R-R present (bit 4)
            while idx + 1 < data.count {
                let raw = Int(data[idx]) | (Int(data[idx + 1]) << 8)
                rrRawTicks.append(raw)
                rr.append(Int((Double(raw) / 1024.0 * 1000.0).rounded()))
                idx += 2
            }
        }
        return (hr, rr, rrRawTicks, contact)
    }
}
