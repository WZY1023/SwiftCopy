import Foundation

struct SpeedCheckFailure: Error {
    let message: String
}

@main
struct TransferSpeedChecks {
    static func main() throws {
        func require(_ valid: Bool, _ message: String) throws {
            if !valid { throw SpeedCheckFailure(message: message) }
        }
        func close(_ actual: Double, _ expected: Double) -> Bool {
            abs(actual - expected) < 0.000_001
        }

        var meter = TransferSpeedMeter()
        try require(close(meter.record(bytes: 200, at: 0.2), 1_000), "First partial window")
        try require(close(meter.record(bytes: 800, at: 0.8), 1_000), "Stable transfer")
        try require(close(meter.record(bytes: 2_000, at: 1.4), 1_600), "Interpolate the rolling boundary")
        try require(close(meter.record(bytes: 2_000, at: 2.4), 0), "An idle second reaches zero")
        try require(close(meter.record(bytes: 1_000, at: 3.4), 0), "An old byte total cannot reduce progress")
        try require(close(meter.record(bytes: 3_000, at: 4.4), 1_000), "The next sample uses the prior maximum")
        let samples = meter.history.count
        _ = meter.record(bytes: 8_000, at: 4.4)
        _ = meter.record(bytes: 8_000, at: 4.0)
        try require(meter.history.count == samples, "Duplicate and out-of-order timestamps")

        var longTransfer = TransferSpeedMeter()
        for tick in 1...400 {
            longTransfer.record(bytes: Int64(tick * 200), at: Double(tick) / 5)
        }
        try require(longTransfer.history.count <= 151, "The chart retains at most thirty seconds of samples")
        try require(longTransfer.history.first?.elapsed == 50 && longTransfer.history.last?.elapsed == 80,
                    "The chart evicts old samples and keeps the newest")
        try require(close(longTransfer.history.last?.bytesPerSecond ?? -1, 1_000), "Steady rate after history eviction")
        print("PASS transfer speed interpolation, idle intervals, stale events, and 30-second history")
    }
}
