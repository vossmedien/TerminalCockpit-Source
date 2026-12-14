import PerformanceSupport

struct SoakMeasurements {
    var latencies: [Double] = []
    var errors: [String]
    var iterations = 0
    var resourceSamples: [ProcessTreeSample] = []
    var rendererSwitches = 0
    var maximumActiveRenderers = 0
    var burstMilliseconds = 0.0
    var replayStressMilliseconds = 0.0
    var replayBytesRetained = 0
    var replayByteCapacity = 0
}

struct SoakIterationResult {
    var latencies: [Double] = []
    var errors: [String] = []
}
