import AVFoundation

/// Stateful streaming sample-rate conversion. No physical input/output nodes are opened.
final class CrispAudioResampler {
    private final class OneShotInput: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        var supplied = false
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    private let source: AVAudioFormat
    private let destination: AVAudioFormat
    private let converter: AVAudioConverter
    private var inputBuffer: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?

    init(from: Double, to: Double) throws {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false),
              let conversion = AVAudioConverter(from: input, to: output) else {
            throw CrispAudioWire.Failure(reason: String(localized: "Unsupported audio sample rate"))
        }
        source = input
        destination = output
        converter = conversion
        converter.primeMethod = .none
    }

    func convert(_ samples: [Float]) throws -> [Float] {
        try samples.withUnsafeBufferPointer { try convert($0) }
    }

    func convert(_ samples: ArraySlice<Float>) throws -> [Float] {
        try samples.withUnsafeBufferPointer { try convert($0) }
    }

    func convert(_ samples: UnsafeBufferPointer<Float>) throws -> [Float] {
        guard !samples.isEmpty, let base = samples.baseAddress else { return [] }
        let inFrames = AVAudioFrameCount(samples.count)
        let outCap = AVAudioFrameCount(ceil(Double(samples.count) * destination.sampleRate / source.sampleRate)) + 64
        guard let input = reusableInputBuffer(capacity: inFrames),
              let inputChannel = input.floatChannelData?[0],
              let output = reusableOutputBuffer(capacity: outCap),
              let outputChannel = output.floatChannelData?[0]
        else { return [] }
        input.frameLength = inFrames
        output.frameLength = 0
        inputChannel.update(from: base, count: samples.count)
        let box = OneShotInput(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if box.supplied { state.pointee = .noDataNow; return nil }
            box.supplied = true
            state.pointee = .haveData
            return box.buffer
        }
        guard status != .error, error == nil else {
            throw error ?? CrispAudioWire.Failure(reason: String(localized: "Audio resampling failed"))
        }
        return Array(UnsafeBufferPointer(start: outputChannel, count: Int(output.frameLength)))
    }

    private func reusableInputBuffer(capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = inputBuffer, existing.frameCapacity >= capacity { return existing }
        let created = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: capacity)
        inputBuffer = created
        return created
    }

    private func reusableOutputBuffer(capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = outputBuffer, existing.frameCapacity >= capacity { return existing }
        let created = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity)
        outputBuffer = created
        return created
    }
}
