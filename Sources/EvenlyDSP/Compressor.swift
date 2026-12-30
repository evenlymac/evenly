import Foundation

/// Режимы Simple Compressor: makeup / push / speed.
public struct CompressorMode: Equatable {
    public var makeup: Float
    public var push: Float
    public var speed: Float

    public init(makeup: Float, push: Float, speed: Float) {
        self.makeup = makeup
        self.push = push
        self.speed = speed
    }

    public static let off = CompressorMode(makeup: 1, push: 0, speed: 0)
    public static let music = CompressorMode(makeup: 1, push: 1, speed: 0)
    public static let movie = CompressorMode(makeup: 1, push: 0.7, speed: 0.3)
    public static let voice = CompressorMode(makeup: 1, push: 0.8, speed: 0.3)
    /// Единый режим для MVP: Music (Magic Boost, проверен замерами) с отпусканием на полпути к Movie/Voice.
    public static let universal = CompressorMode(makeup: 1, push: 1, speed: 0.15)
    public static let radio = CompressorMode(makeup: 0.88, push: 0.9, speed: 1.0)
}

/// Нормализатор громкости для одного канала: опережение 512 кадров,
/// самонастраивающийся подъём тихого и ограничение громкого у порога 0.9.
public struct ChannelCompressor {
    public static let lookahead = 512
    static let attackRate: Float = 0.015
    static let releaseRate: Float = 5e-7
    /// Поправка по замерам против эталона: усиление у эталона нарастает ~1,3 раза быстрее, чем по тексту спецификации.
    static let releaseCalibration: Float = 1.3
    static let maximumGain: Float = 100
    static let kneeMax: Float = 200

    private var delay: [Float]
    private var writeIndex = 0
    private(set) var gain: Float = 1
    private var releaseKnee: Float = 1
    private var push: Float = 0
    private let scale: Float

    public init(sampleRate: Double) {
        delay = [Float](repeating: 0, count: Self.lookahead)
        let rate = sampleRate.isFinite && (8000...384000).contains(sampleRate) ? sampleRate : 44100
        scale = Float(44100 / rate)
    }

    public var currentGain: Float { gain }

    /// Обрабатывает блок на месте (in-place допустим: input и output могут совпадать).
    public mutating func process(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>,
                                 count: Int, mode: CompressorMode, targetPush: Float) {
        let s = scale
        let threshold = max(0.9, 1 - targetPush)
        let speedFactor = min(max(1 - mode.speed, 0.005), 1)

        var energy: Float = 0
        for i in 0..<count { energy += abs(input[i]) }
        let k: Float = energy > 0 ? 1 : 0.01

        for i in 0..<count {
            let a = input[i]
            let d = delay[writeIndex]
            delay[writeIndex] = a
            writeIndex += 1
            if writeIndex == Self.lookahead { writeIndex = 0 }

            if push < targetPush {
                push = min(push + s * 0.01, targetPush)
            } else if push > targetPush {
                push = max(push - s * 0.01, targetPush)
            }

            let gPrev = gain
            if abs(a * gain) > threshold {
                gain -= max(gain, 1) * s * Self.attackRate
                if gain < 0 { gain = 0 }
                if releaseKnee > 1 { releaseKnee -= 5 }
                if releaseKnee < 1 { releaseKnee = 1 }
            } else {
                gain += k * s * Self.releaseRate * Self.releaseCalibration * releaseKnee / speedFactor
                if gain > Self.maximumGain { gain = Self.maximumGain }
                if releaseKnee < Self.kneeMax { releaseKnee += 0.1 }
            }

            let processed = d * ((gPrev - 0.15) + 1) / 2 * mode.makeup
            let mix = min(max(push, 0), 1)
            output[i] = d * (1 - mix) + processed * mix
        }
    }
}

/// Обёртка как `Normalizer` в Rust-ядре: ОДНО состояние DSP на весь interleaved-поток,
/// а не отдельное на каждый канал; `channel` оставлен для совместимости вызовов.
public final class Normalizer {
    public var mode: CompressorMode = .universal
    public var enabled: Bool = true
    private var comp: ChannelCompressor

    public init(channelCount: Int, sampleRate: Double) {
        self.channelCount = max(channelCount, 1)
        comp = ChannelCompressor(sampleRate: sampleRate)
    }

    public let channelCount: Int
    public var gain: Float { comp.currentGain }

    /// Один interleaved-поток на все каналы; `channel` не индексирует отдельное состояние.
    public func process(channel _: Int, input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, count: Int) {
        process(channel: 0, input: input, output: output, count: count, enabled: enabled)
    }

    /// То же с явным флагом включения (для чтения из RT-колбэка без гонки за `enabled`).
    public func process(channel _: Int, input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, count: Int, enabled: Bool) {
        comp.process(input: input, output: output, count: count,
                     mode: mode, targetPush: enabled ? mode.push : 0)
    }
}
