import Foundation
import Accelerate
import MLX

/// Local MLX runtime for NVIDIA Parakeet TDT 0.6B v3 (FastConformer encoder with
/// depthwise-striding 8x subsampling, Transformer-XL relative positional attention,
/// and 2-layer LSTM Token-and-Duration Transducer head).
/// Reads `config.json` and `model.safetensors` from `mlx-community/parakeet-tdt-0.6b-v3`
/// without network access or external tokenizer libraries.
enum ParakeetError: Error {
    case invalidConfiguration(String)
    case missingWeight(String)
    case invalidAudio
}

struct ParakeetConfiguration {
    let sampleRate: Int
    let features: Int
    let winLength: Int
    let hopLength: Int
    let nFFT: Int
    let preemph: Float?
    let normalize: String
    let layers: Int
    let dModel: Int
    let heads: Int
    let subsamplingFactor: Int
    let subsamplingChannels: Int
    let convKernel: Int
    let useBias: Bool
    let xscaling: Bool
    let predHidden: Int
    let predLayers: Int
    let jointHidden: Int
    let durations: [Int]
    let vocabulary: [String]
    var blank: Int { vocabulary.count }
    var tokenClasses: Int { vocabulary.count + 1 }
    var totalOutputs: Int { tokenClasses + durations.count }
    var frameSeconds: Double { Double(subsamplingFactor * hopLength) / Double(sampleRate) }

    static func load(_ directory: URL) throws -> Self {
        let url = directory.appendingPathComponent("config.json")
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) < 8_000_000,
              let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw ParakeetError.invalidConfiguration("config")
        }
        let pre = root["preprocessor"] as? [String: Any] ?? [:]
        let enc = root["encoder"] as? [String: Any] ?? [:]
        let dec = root["decoder"] as? [String: Any] ?? [:]
        let prednet = dec["prednet"] as? [String: Any] ?? [:]
        let joint = root["joint"] as? [String: Any] ?? [:]
        let jointnet = joint["jointnet"] as? [String: Any] ?? [:]
        let defaults = root["model_defaults"] as? [String: Any] ?? [:]
        let decoding = root["decoding"] as? [String: Any] ?? [:]
        func int(_ object: [String: Any], _ key: String, _ fallback: Int) -> Int { (object[key] as? NSNumber)?.intValue ?? fallback }
        func dbl(_ object: [String: Any], _ key: String, _ fallback: Double) -> Double { (object[key] as? NSNumber)?.doubleValue ?? fallback }

        let sr = int(pre, "sample_rate", int(root, "sample_rate", 16000))
        let winSec = dbl(pre, "window_size", 0.025)
        let hopSec = dbl(pre, "window_stride", 0.01)
        let winLength = Int((winSec * Double(sr)).rounded())
        let hopLength = Int((hopSec * Double(sr)).rounded())
        let nFFT = int(pre, "n_fft", 512)
        let features = int(pre, "features", 128)
        let preemph: Float? = pre.keys.contains("preemph")
            ? (pre["preemph"] as? NSNumber).map { Float($0.doubleValue) }
            : Float(0.97)
        let normalize = pre["normalize"] as? String ?? "per_feature"

        guard let vocabulary = joint["vocabulary"] as? [String], !vocabulary.isEmpty, vocabulary.count < 100_000 else {
            throw ParakeetError.invalidConfiguration("vocabulary")
        }
        let rawDurations = (defaults["tdt_durations"] as? [NSNumber])
            ?? (decoding["durations"] as? [NSNumber])
            ?? [0, 1, 2, 3, 4].map { NSNumber(value: $0) }
        let durations = rawDurations.map(\.intValue)

        let config = Self(
            sampleRate: sr,
            features: features,
            winLength: winLength,
            hopLength: hopLength,
            nFFT: nFFT,
            preemph: preemph,
            normalize: normalize,
            layers: int(enc, "n_layers", 24),
            dModel: int(enc, "d_model", 1024),
            heads: int(enc, "n_heads", 8),
            subsamplingFactor: int(enc, "subsampling_factor", 8),
            subsamplingChannels: int(enc, "subsampling_conv_channels", 256),
            convKernel: int(enc, "conv_kernel_size", 9),
            useBias: enc["use_bias"] as? Bool ?? false,
            xscaling: enc["xscaling"] as? Bool ?? false,
            predHidden: int(prednet, "pred_hidden", 640),
            predLayers: int(prednet, "pred_rnn_layers", 2),
            jointHidden: int(jointnet, "joint_hidden", 640),
            durations: durations,
            vocabulary: vocabulary
        )
        guard config.sampleRate == 16000, config.features > 0, config.hopLength > 0,
              config.winLength > 0, config.nFFT >= config.winLength,
              config.dModel > 0, config.heads > 0, config.dModel % config.heads == 0,
              (1...48).contains(config.layers),
              config.subsamplingFactor == 8,
              config.convKernel % 2 == 1,
              (1...4).contains(config.predLayers),
              !config.durations.isEmpty,
              enc["subsampling"] as? String ?? "dw_striding" == "dw_striding",
              enc["self_attention_model"] as? String ?? "rel_pos" == "rel_pos" else {
            throw ParakeetError.invalidConfiguration("architecture")
        }
        return config
    }
}

struct ParakeetWord: Equatable {
    let text: String
    let start: Double
    let end: Double
}

final class ParakeetModel {
    let configuration: ParakeetConfiguration
    private let weights: [String: MLXArray]
    private let melFilterbank: MLXArray
    private let window: [Float]
    private let tdt: TDTDecoder

    init(directory: URL) throws {
        let c = try ParakeetConfiguration.load(directory)
        let url = directory.appendingPathComponent("model.safetensors")
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw ParakeetError.missingWeight("model.safetensors")
        }
        var loaded = try loadArrays(url: url)

        // Extract CPU decoder weights first and drop them from GPU memory.
        tdt = try TDTDecoder(loaded: &loaded, configuration: c)

        // Keep encoder weights in bfloat16 (~1.2 GB instead of 2.4 GB), keeping tiny
        // normalization/batch_norm/bias stats in float32 for numerical stability.
        var gpuWeights: [String: MLXArray] = [:]
        gpuWeights.reserveCapacity(loaded.count)
        let keys = Array(loaded.keys)
        for key in keys {
            guard let raw = loaded.removeValue(forKey: key) else { continue }
            let keepFloat32 = key.contains("norm_") || key.contains("batch_norm") || key.contains("pos_bias")
            let converted = keepFloat32 ? raw.asType(.float32) : raw.asType(.bfloat16)
            eval(converted)
            gpuWeights[key] = converted
        }

        configuration = c
        weights = gpuWeights
        melFilterbank = Self.slaneyMelFilterbank(sampleRate: c.sampleRate, nFFT: c.nFFT, nMels: c.features)
        eval(melFilterbank)
        // Periodic Hann window matching np.hanning(winLength + 1)[:-1]
        window = (0..<c.winLength).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(c.winLength)) }
        try validateWeights()
        Memory.clearCache()
    }

    private func weight(_ key: String) throws -> MLXArray {
        guard let value = weights[key] else { throw ParakeetError.missingWeight(key) }
        return value
    }

    private func validateWeights() throws {
        let c = configuration
        guard try weight("encoder.pre_encode.conv.0.weight").shape == [c.subsamplingChannels, 3, 3, 1] else {
            throw ParakeetError.invalidConfiguration("pre_encode.conv.0")
        }
        let finalFreq = c.features / c.subsamplingFactor
        guard try weight("encoder.pre_encode.out.weight").shape == [c.dModel, c.subsamplingChannels * finalFreq] else {
            throw ParakeetError.invalidConfiguration("pre_encode.out")
        }
        for layer in 0..<c.layers {
            let p = "encoder.layers.\(layer)."
            for suffix in [
                "norm_feed_forward1.weight", "feed_forward1.linear1.weight", "feed_forward1.linear2.weight",
                "norm_self_att.weight", "self_attn.linear_q.weight", "self_attn.linear_k.weight",
                "self_attn.linear_v.weight", "self_attn.linear_pos.weight", "self_attn.linear_out.weight",
                "self_attn.pos_bias_u", "self_attn.pos_bias_v",
                "norm_conv.weight", "conv.pointwise_conv1.weight", "conv.depthwise_conv.weight",
                "conv.batch_norm.weight", "conv.batch_norm.bias", "conv.batch_norm.running_mean", "conv.batch_norm.running_var",
                "conv.pointwise_conv2.weight",
                "norm_feed_forward2.weight", "feed_forward2.linear1.weight", "feed_forward2.linear2.weight",
                "norm_out.weight"
            ] {
                _ = try weight(p + suffix)
            }
        }
        guard try weight("joint.enc.weight").shape == [c.jointHidden, c.dModel] else {
            throw ParakeetError.invalidConfiguration("joint.enc")
        }
    }

    // MARK: Slaney Mel Filterbank & Features

    /// Returns `[nFFT / 2 + 1, nMels]` float32 Slaney mel filterbank matching librosa/NeMo.
    static func slaneyMelFilterbank(sampleRate: Int, nFFT: Int, nMels: Int) -> MLXArray {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        func hzToMel(_ hz: Double) -> Double {
            hz >= minLogHz ? (minLogMel + log(hz / minLogHz) / logStep) : (hz / fSp)
        }
        func melToHz(_ mel: Double) -> Double {
            mel >= minLogMel ? (minLogHz * exp(logStep * (mel - minLogMel))) : (fSp * mel)
        }
        let nFreqs = nFFT / 2 + 1
        let fftHz = (0..<nFreqs).map { Double($0) * Double(sampleRate) / Double(nFFT) }
        let melMin = hzToMel(0.0)
        let melMax = hzToMel(Double(sampleRate) / 2.0)
        let edges = (0..<(nMels + 2)).map { i in
            melToHz(melMin + (melMax - melMin) * Double(i) / Double(nMels + 1))
        }
        var transposed = [Float](repeating: 0, count: nFreqs * nMels)
        for m in 0..<nMels {
            let left = edges[m], center = edges[m + 1], right = edges[m + 2]
            let leftWidth = center - left
            let rightWidth = right - center
            let enorm = 2.0 / (right - left)
            for f in 0..<nFreqs {
                let hz = fftHz[f]
                let rising = (hz - left) / leftWidth
                let falling = (right - hz) / rightWidth
                let tri = Float(max(0.0, min(rising, falling)))
                transposed[f * nMels + m] = Float(Double(tri) * enorm)
            }
        }
        return MLXArray(transposed, [nFreqs, nMels])
    }

    /// Log-mel spectrogram `[1, T, features]` in bfloat16 matching NeMo/parakeet-mlx.
    func features(_ samples: [Float]) throws -> MLXArray {
        let c = configuration
        guard samples.count >= c.hopLength else { throw ParakeetError.invalidAudio }
        var signal = samples
        if let preemph = c.preemph, signal.count > 1 {
            var filtered = [Float](repeating: 0, count: signal.count)
            filtered[0] = signal[0]
            for i in 1..<signal.count {
                filtered[i] = signal[i] - preemph * signal[i - 1]
            }
            signal = filtered
        }
        let pad = c.nFFT / 2
        let paddedSignal: [Float]
        if signal.count > pad {
            let prefix = (1...pad).reversed().map { signal[$0] }
            let suffix = (1...pad).map { signal[signal.count - 1 - $0] }
            paddedSignal = prefix + signal + suffix
        } else {
            paddedSignal = [Float](repeating: 0, count: pad) + signal + [Float](repeating: 0, count: pad)
        }
        guard paddedSignal.count >= c.nFFT else { throw ParakeetError.invalidAudio }
        let frames = 1 + (paddedSignal.count - c.nFFT) / c.hopLength
        var framed = [Float](repeating: 0, count: frames * c.nFFT)
        paddedSignal.withUnsafeBufferPointer { source in
            framed.withUnsafeMutableBufferPointer { target in
                for frame in 0..<frames {
                    let base = frame * c.hopLength
                    let dstBase = frame * c.nFFT
                    for index in 0..<c.winLength {
                        target[dstBase + index] = source[base + index] * window[index]
                    }
                }
            }
        }
        let spectrum = rfft(MLXArray(framed, [frames, c.nFFT]), n: c.nFFT, axis: -1, stream: .cpu)
        let power = square(abs(spectrum, stream: .cpu), stream: .cpu)
        let mel = log(matmul(power, melFilterbank) + Float(1e-5))
        let normalized: MLXArray
        if c.normalize == "per_feature" {
            let meanVal = mean(mel, axis: 0, keepDims: true)
            let centered = mel - meanVal
            let stdVal = sqrt(mean(square(centered), axis: 0, keepDims: true))
            normalized = centered / (stdVal + Float(1e-5))
        } else {
            let meanVal = mean(mel)
            let centered = mel - meanVal
            let stdVal = sqrt(mean(square(centered)))
            normalized = centered / (stdVal + Float(1e-5))
        }
        return normalized.expandedDimensions(axis: 0).asType(.bfloat16)
    }

    // MARK: Encoder

    private func linear(_ x: MLXArray, _ prefix: String, bias: Bool) throws -> MLXArray {
        let y = matmul(x, try weight(prefix + ".weight").transposed())
        return bias ? y + (try weight(prefix + ".bias")) : y
    }

    private func conv1(_ x: MLXArray, _ prefix: String, padding: Int = 0, groups: Int = 1, bias: Bool) throws -> MLXArray {
        let y = conv1d(x, try weight(prefix + ".weight"), stride: 1, padding: padding, groups: groups)
        return bias ? y + (try weight(prefix + ".bias")) : y
    }

    private func conv2(_ x: MLXArray, _ prefix: String, stride: Int, padding: Int, groups: Int = 1) throws -> MLXArray {
        conv2d(x, try weight(prefix + ".weight"), stride: IntOrPair(stride), padding: IntOrPair(padding), groups: groups)
            + (try weight(prefix + ".bias"))
    }

    private func norm(_ x: MLXArray, _ prefix: String) throws -> MLXArray {
        layerNorm(x.asType(.float32), weight: try weight(prefix + ".weight"), bias: try weight(prefix + ".bias"), eps: 1e-5).asType(x.dtype)
    }

    private static func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }

    /// Relative sinusoidal positional encoding `[1, 2*time - 1, dModel]`.
    private static func relativePositionalEncoding(time: Int, dModel: Int, dtype: DType) -> MLXArray {
        let posLen = 2 * time - 1
        var positions = [Float](repeating: 0, count: posLen)
        for i in 0..<posLen { positions[i] = Float((time - 1) - i) }
        var divTerm = [Float](repeating: 0, count: dModel / 2)
        let factor = -log(10000.0) / Double(dModel)
        for j in 0..<(dModel / 2) { divTerm[j] = Float(exp(Double(2 * j) * factor)) }
        let angles = matmul(MLXArray(positions, [posLen, 1]), MLXArray(divTerm, [1, dModel / 2]))
        let interleaved = stacked([sin(angles), cos(angles)], axis: -1).reshaped([1, posLen, dModel])
        return interleaved.asType(dtype)
    }

    private static func relShift(_ x: MLXArray) -> MLXArray {
        let b = x.dim(0), h = x.dim(1), tq = x.dim(2), posLen = x.dim(3)
        let zeros = MLXArray.zeros([b, h, tq, 1], dtype: x.dtype)
        let padded = concatenated([zeros, x], axis: -1)
        let reshaped = padded.reshaped([b, h, posLen + 1, tq])
        let sliced = reshaped[0..., 0..., 1..., 0...]
        return sliced.reshaped([b, h, tq, posLen])
    }

    /// Returns encoder output `[T', dModel]` in bfloat16.
    func encode(_ features: MLXArray) throws -> MLXArray {
        let c = configuration
        // DwStridingSubsampling: [1, T, F] -> [1, T, F, 1]
        var x = features.expandedDimensions(axis: -1)
        x = maximum(try conv2(x, "encoder.pre_encode.conv.0", stride: 2, padding: 1), Float(0))
        x = try conv2(x, "encoder.pre_encode.conv.2", stride: 2, padding: 1, groups: c.subsamplingChannels)
        x = maximum(try conv2(x, "encoder.pre_encode.conv.3", stride: 1, padding: 0), Float(0))
        x = try conv2(x, "encoder.pre_encode.conv.5", stride: 2, padding: 1, groups: c.subsamplingChannels)
        x = maximum(try conv2(x, "encoder.pre_encode.conv.6", stride: 1, padding: 0), Float(0))
        // Transpose [1, T', F', C] -> [1, T', C, F'] then flatten to [1, T', C * F']
        let time = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped([1, time, -1])
        x = try linear(x, "encoder.pre_encode.out", bias: true)
        if c.xscaling { x = x * Float(sqrt(Double(c.dModel))) }
        eval(x)

        let posEmb = Self.relativePositionalEncoding(time: time, dModel: c.dModel, dtype: x.dtype)
        eval(posEmb)
        let headDim = c.dModel / c.heads
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let convPad = (c.convKernel - 1) / 2

        for layer in 0..<c.layers {
            let p = "encoder.layers.\(layer)."
            var residual = x

            // FF1
            var h = try linear(
                Self.silu(try linear(try norm(residual, p + "norm_feed_forward1"), p + "feed_forward1.linear1", bias: c.useBias)),
                p + "feed_forward1.linear2", bias: c.useBias
            )
            residual = residual + h * Float(0.5)

            // Relative-position Multi-Head Self-Attention
            h = try norm(residual, p + "norm_self_att")
            let q = try linear(h, p + "self_attn.linear_q", bias: c.useBias).reshaped([1, time, c.heads, headDim])
            let biasU = (try weight(p + "self_attn.pos_bias_u")).asType(x.dtype)
            let biasV = (try weight(p + "self_attn.pos_bias_v")).asType(x.dtype)
            let qU = (q + biasU).transposed(0, 2, 1, 3)
            let qV = (q + biasV).transposed(0, 2, 1, 3)
            let k = try linear(h, p + "self_attn.linear_k", bias: c.useBias).reshaped([1, time, c.heads, headDim]).transposed(0, 2, 1, 3)
            let v = try linear(h, p + "self_attn.linear_v", bias: c.useBias).reshaped([1, time, c.heads, headDim]).transposed(0, 2, 1, 3)
            let pos = try linear(posEmb, p + "self_attn.linear_pos", bias: false).reshaped([1, 2 * time - 1, c.heads, headDim]).transposed(0, 2, 1, 3)

            let matrixAC = matmul(qU, k.transposed(0, 1, 3, 2))
            let matrixBD = Self.relShift(matmul(qV, pos.transposed(0, 1, 3, 2)))[0..., 0..., 0..., 0..<time]
            let attn = softmax((matrixAC + matrixBD) * scale, axis: -1, precise: true)
            let out = matmul(attn, v).transposed(0, 2, 1, 3).reshaped([1, time, c.dModel])
            residual = residual + (try linear(out, p + "self_attn.linear_out", bias: c.useBias))

            // Convolution module
            h = try norm(residual, p + "norm_conv")
            h = try conv1(h, p + "conv.pointwise_conv1", bias: c.useBias)
            let gates = split(h, parts: 2, axis: -1)
            h = gates[0] * sigmoid(gates[1])
            h = try conv1(h, p + "conv.depthwise_conv", padding: convPad, groups: c.dModel, bias: c.useBias)
            let bnMean = try weight(p + "conv.batch_norm.running_mean")
            let bnVar = try weight(p + "conv.batch_norm.running_var")
            let bnW = try weight(p + "conv.batch_norm.weight")
            let bnB = try weight(p + "conv.batch_norm.bias")
            h = ((h.asType(.float32) - bnMean) * rsqrt(bnVar + Float(1e-5)) * bnW + bnB).asType(x.dtype)
            h = try conv1(Self.silu(h), p + "conv.pointwise_conv2", bias: c.useBias)
            residual = residual + h

            // FF2 + norm_out
            h = try linear(
                Self.silu(try linear(try norm(residual, p + "norm_feed_forward2"), p + "feed_forward2.linear1", bias: c.useBias)),
                p + "feed_forward2.linear2", bias: c.useBias
            )
            residual = residual + h * Float(0.5)
            x = try norm(residual, p + "norm_out")
            eval(x)
        }
        return x[0]
    }

    // MARK: Decoding & Words

    func decode(_ encoded: MLXArray) throws -> [(token: Int, frame: Int, duration: Int)] {
        let projected = (try linear(encoded, "joint.enc", bias: true)).asType(.float32)
        eval(projected)
        return tdt.greedy(projectedEncoder: projected.asArray(Float.self), frames: encoded.dim(0))
    }

    static func words(tokens: [(token: Int, frame: Int, duration: Int)], vocabulary: [String], frameSeconds: Double) -> [ParakeetWord] {
        var words: [ParakeetWord] = []
        var bytes: [UInt8] = []
        var first = -1
        var lastEnd = -1

        func commit() {
            defer { bytes.removeAll(); first = -1; lastEnd = -1 }
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, first >= 0 else { return }
            let startSec = Double(first) * frameSeconds
            let endSec = Double(max(lastEnd, first + 1)) * frameSeconds
            words.append(ParakeetWord(text: " " + text, start: startSec, end: endSec))
        }

        for entry in tokens {
            guard entry.token >= 0, entry.token < vocabulary.count else { continue }
            var piece = vocabulary[entry.token]
            if piece.hasPrefix("<|") && piece.hasSuffix("|>") { continue }
            if piece == "<unk>" || piece == "<pad>" { continue }
            let tokenEnd = entry.frame + max(1, entry.duration)
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"),
               let byte = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                if first < 0 { first = entry.frame }
                bytes.append(byte)
                lastEnd = max(lastEnd, tokenEnd)
                continue
            }
            if piece.hasPrefix("\u{2581}") {
                commit()
                piece.removeFirst()
            }
            piece = piece.replacingOccurrences(of: "\u{2581}", with: " ")
            if piece.isEmpty { continue }
            if first < 0 { first = entry.frame }
            bytes.append(contentsOf: Array(piece.utf8))
            lastEnd = max(lastEnd, tokenEnd)
        }
        commit()
        return words
    }

    /// One bounded window of 16 kHz mono PCM to timed words (window-relative seconds).
    func transcribe(_ samples: [Float]) throws -> [ParakeetWord] {
        let encoded = try encode(try self.features(samples))
        let frames = encoded.dim(0)
        guard frames > 0 else { return [] }
        let tokens = try decode(encoded)
        let duration = Double(samples.count) / Double(configuration.sampleRate)
        let frameSec = configuration.frameSeconds
        return Self.words(tokens: tokens, vocabulary: configuration.vocabulary, frameSeconds: frameSec).map {
            ParakeetWord(text: $0.text, start: min($0.start, duration), end: min(max($0.end, $0.start), duration))
        }
    }
}

/// Multi-layer LSTM prediction network + TDT joint network on CPU via Accelerate.
private final class TDTDecoder {
    private struct LSTMLayer {
        let wx: [Float]
        let wh: [Float]
        let bias: [Float]
    }

    private let hidden: Int
    private let jointHidden: Int
    private let tokenClasses: Int
    private let blank: Int
    private let durations: [Int]
    private let totalOutputs: Int
    private let embedding: [Float]
    private let layers: [LSTMLayer]
    private let predWeight: [Float]
    private let predBias: [Float]
    private let outWeight: [Float]
    private let outBias: [Float]
    private let zeroGates: [Float]
    private let maximumSymbols = 10

    init(loaded: inout [String: MLXArray], configuration c: ParakeetConfiguration) throws {
        func take(_ key: String, _ shape: [Int]) throws -> [Float] {
            guard let value = loaded.removeValue(forKey: key) else { throw ParakeetError.missingWeight(key) }
            guard value.shape == shape else { throw ParakeetError.invalidConfiguration(key) }
            let f32 = value.asType(.float32)
            eval(f32)
            return f32.asArray(Float.self)
        }
        hidden = c.predHidden
        jointHidden = c.jointHidden
        tokenClasses = c.tokenClasses
        blank = c.blank
        durations = c.durations
        totalOutputs = c.totalOutputs
        zeroGates = [Float](repeating: 0, count: 4 * c.predHidden)

        // Embedding may have vocab_size or vocab_size + 1 rows (blank_as_pad).
        guard let embedRaw = loaded.removeValue(forKey: "decoder.prediction.embed.weight") else {
            throw ParakeetError.missingWeight("decoder.prediction.embed.weight")
        }
        guard embedRaw.ndim == 2, embedRaw.dim(1) == c.predHidden,
              embedRaw.dim(0) == c.vocabulary.count || embedRaw.dim(0) == c.tokenClasses else {
            throw ParakeetError.invalidConfiguration("decoder.prediction.embed.weight")
        }
        let embedF32 = embedRaw.asType(.float32)
        eval(embedF32)
        embedding = embedF32.asArray(Float.self)

        var lstmLayers: [LSTMLayer] = []
        for i in 0..<c.predLayers {
            let prefix = "decoder.prediction.dec_rnn.lstm.\(i)."
            let wx = try take(prefix + "Wx", [4 * c.predHidden, c.predHidden])
            let wh = try take(prefix + "Wh", [4 * c.predHidden, c.predHidden])
            let bias = try take(prefix + "bias", [4 * c.predHidden])
            lstmLayers.append(LSTMLayer(wx: wx, wh: wh, bias: bias))
        }
        layers = lstmLayers
        predWeight = try take("joint.pred.weight", [c.jointHidden, c.predHidden])
        predBias = try take("joint.pred.bias", [c.jointHidden])
        outWeight = try take("joint.joint_net.2.weight", [c.totalOutputs, c.jointHidden])
        outBias = try take("joint.joint_net.2.bias", [c.totalOutputs])
    }

    private func affine(_ w: [Float], _ x: [Float], _ b: [Float], rows: Int, columns: Int) -> [Float] {
        var y = [Float](repeating: 0, count: rows)
        vDSP_mmul(w, 1, x, 1, &y, 1, vDSP_Length(rows), 1, vDSP_Length(columns))
        return vDSP.add(y, b)
    }

    private static func sigmoid(_ x: Float) -> Float { 1 / (1 + exp(-x)) }

    private func step(_ label: Int?, _ states: [(h: [Float], c: [Float])]) -> (output: [Float], states: [(h: [Float], c: [Float])]) {
        var x = label.map { Array(embedding[($0 * hidden)..<(($0 + 1) * hidden)]) }
            ?? [Float](repeating: 0, count: hidden)
        var nextStates = states
        for i in 0..<layers.count {
            let layer = layers[i]
            let prev = states[i]
            let gates = vDSP.add(
                affine(layer.wx, x, layer.bias, rows: 4 * hidden, columns: hidden),
                affine(layer.wh, prev.h, zeroGates, rows: 4 * hidden, columns: hidden)
            )
            var h = [Float](repeating: 0, count: hidden)
            var c = [Float](repeating: 0, count: hidden)
            for j in 0..<hidden {
                let ig = Self.sigmoid(gates[j])
                let fg = Self.sigmoid(gates[hidden + j])
                let gg = tanh(gates[2 * hidden + j])
                let og = Self.sigmoid(gates[3 * hidden + j])
                c[j] = fg * prev.c[j] + ig * gg
                h[j] = og * tanh(c[j])
            }
            nextStates[i] = (h, c)
            x = h
        }
        return (x, nextStates)
    }

    func greedy(projectedEncoder: [Float], frames: Int) -> [(token: Int, frame: Int, duration: Int)] {
        guard frames > 0, projectedEncoder.count == frames * jointHidden else { return [] }
        let zeroState = (0..<layers.count).map { _ in
            ([Float](repeating: 0, count: hidden), [Float](repeating: 0, count: hidden))
        }
        var currentStates = zeroState
        var lastToken: Int? = nil
        var result: [(token: Int, frame: Int, duration: Int)] = []

        // Cache prediction step for the current (lastToken, currentStates) pair.
        var cachedPred = step(lastToken, currentStates)
        var projectedPred = affine(predWeight, cachedPred.output, predBias, rows: jointHidden, columns: hidden)

        var frame = 0
        var newSymbols = 0
        while frame < frames {
            let base = frame * jointHidden
            var combined = [Float](repeating: 0, count: jointHidden)
            for j in 0..<jointHidden {
                let sum = projectedEncoder[base + j] + projectedPred[j]
                combined[j] = sum > 0 ? sum : 0
            }
            let logits = affine(outWeight, combined, outBias, rows: totalOutputs, columns: jointHidden)

            var bestToken = 0
            var bestTokenVal = logits[0]
            for k in 1..<tokenClasses {
                if logits[k] > bestTokenVal { bestTokenVal = logits[k]; bestToken = k }
            }
            var bestDurIdx = 0
            var bestDurVal = logits[tokenClasses]
            for d in 1..<durations.count {
                let val = logits[tokenClasses + d]
                if val > bestDurVal { bestDurVal = val; bestDurIdx = d }
            }
            let dur = durations[bestDurIdx]

            if bestToken != blank {
                result.append((token: bestToken, frame: frame, duration: dur))
                lastToken = bestToken
                currentStates = cachedPred.states
                cachedPred = step(lastToken, currentStates)
                projectedPred = affine(predWeight, cachedPred.output, predBias, rows: jointHidden, columns: hidden)
            }

            if dur > 0 {
                frame += dur
                newSymbols = 0
            } else {
                newSymbols += 1
                if bestToken == blank || newSymbols >= maximumSymbols {
                    frame += 1
                    newSymbols = 0
                }
            }
        }
        return result
    }
}
