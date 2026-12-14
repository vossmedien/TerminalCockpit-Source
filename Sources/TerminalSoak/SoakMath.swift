enum SoakMath {
    static func percentile(_ values: [Double], fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))
        return sorted[index]
    }

    static func milliseconds(_ duration: Duration) -> Double {
        seconds(duration) * 1000
    }

    static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    static func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func resourceGrowth(_ values: [Int]) -> Int {
        guard values.count >= 2 else { return 0 }
        let sampleWindow = max(1, values.count / 5)
        let first = values.prefix(sampleWindow).sorted()[sampleWindow / 2]
        let last = values.suffix(sampleWindow).sorted()[sampleWindow / 2]
        return max(0, last - first)
    }
}
