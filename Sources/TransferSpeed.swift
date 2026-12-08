import Foundation

struct TransferSpeedSample {
    let elapsed: TimeInterval
    let bytesPerSecond: Double
}

struct TransferSpeedMeter {
    static let rollingWindow: TimeInterval = 1
    static let historyWindow: TimeInterval = 30

    private struct Reading {
        let elapsed: TimeInterval
        let bytes: Double
    }

    private var readings = [Reading(elapsed: 0, bytes: 0)]
    private(set) var history = [TransferSpeedSample(elapsed: 0, bytesPerSecond: 0)]

    @discardableResult
    mutating func record(bytes: Int64, at elapsed: TimeInterval) -> Double {
        let previous = readings[readings.count - 1]
        guard elapsed.isFinite, elapsed > previous.elapsed else {
            return history.last?.bytesPerSecond ?? 0
        }

        let total = max(previous.bytes, Double(bytes))
        readings.append(Reading(elapsed: elapsed, bytes: total))
        let start = max(0, elapsed - Self.rollingWindow)
        while readings.count > 2, readings[1].elapsed <= start {
            readings.removeFirst()
        }
        let lower = readings[0]
        let upper = readings[1]
        let fraction = (start - lower.elapsed) / (upper.elapsed - lower.elapsed)
        let bytesAtStart = lower.bytes + (upper.bytes - lower.bytes) * fraction
        let speed = max(0, (total - bytesAtStart) / (elapsed - start))

        history.removeAll { $0.elapsed < elapsed - Self.historyWindow }
        history.append(TransferSpeedSample(elapsed: elapsed, bytesPerSecond: speed))
        return speed
    }
}
