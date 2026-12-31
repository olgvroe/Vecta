import Foundation
import Accelerate
import MLX

/// Local MLX runtime for Sber GigaAM v4 (Zapformer encoder) and legacy GigaAM v3
/// (Conformer encoder), with RNN-T or CTC heads.
///
/// - GigaAM v4 (`aystream/GigaAM-v4-e2e-rnnt-mlx`, `architecture: "zapformer"`):
///   reads `config.json`, `weights.safetensors` (native FP16 encoder + FP32 RNN-T head)
///   and `tokenizer.model` (SentencePiece protobuf parsed inline). Encoder weights stay
///   in FP16 so peak memory stays well under 2 GB.
/// - Legacy GigaAM v3 (`al-bo/gigaam-v3-e2e-rnnt-mlx`, Conformer): reads `config.json`
///   and `model.safetensors` with embedded `mel_filterbank` and `vocabulary`.
///
/// No network access and no external tokenizer package are needed.
enum GigaAMError: Error {
    case invalidConfiguration(String)
    case missingWeight(String)
    case invalidAudio
}

struct ZapformerStageConfiguration {
    let downsampling: Int
    let dim: Int
    let layers: Int
    let heads: Int
    let qdim: Int
    let vdim: Int
    let multiple: Int
    let kernel: Int
}

struct GigaAMConfiguration {
    enum Architecture {
        case conformer
        case zapformer
    }

    let architecture: Architecture
    let sampleRate: Int
    let features: Int
    let winLength: Int
    let hopLength: Int
    let nFFT: Int
    let center: Bool
    // Conformer (v3) fields
    let layers: Int
    let dModel: Int
    let heads: Int
    let subsamplingKernel: Int
    let subsamplingFactor: Int
    let ropeBase: Double
    let convKernel: Int
    let convNorm: String
    // Zapformer (v4) fields
    let frontendChannels: [Int]
    let stages: [ZapformerStageConfiguration]
    // Shared head & tokenizer fields
    let headType: String
    let predHidden: Int
    let jointHidden: Int
    let vocabulary: [String]
    let sentencePiece: Bool
    let controlTokens: Set<Int>
    var blank: Int { vocabulary.count }
    var classes: Int { vocabulary.count + 1 }

    static func load(_ directory: URL) throws -> Self {
        let url = directory.appendingPathComponent("config.json")
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) < 4_000_000,
              let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw GigaAMError.invalidConfiguration("config")
        }
        let isZapformer = (root["architecture"] as? String)?.lowercased() == "zapformer"
            || (root["version"] as? String)?.lowercased() == "v4"
        return isZapformer ? try loadZapformer(root, directory: directory) : try loadConformer(root)
    }

    private static func intValue(_ object: [String: Any], _ key: String, _ fallback: Int) -> Int {
        (object[key] as? NSNumber)?.intValue ?? fallback
    }

    private static func intList(_ object: [String: Any], _ key: String, _ fallback: [Int]) throws -> [Int] {
        guard let raw = object[key] else { return fallback }
        if let string = raw as? String {
            let parsed = string.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !parsed.isEmpty else { throw GigaAMError.invalidConfiguration(key) }
            return parsed
        }
        if let numbers = raw as? [NSNumber], !numbers.isEmpty {
            return numbers.map(\.intValue)
        }
        throw GigaAMError.invalidConfiguration(key)
    }

    private static func loadZapformer(_ root: [String: Any], directory: URL) throws -> Self {
        let pre = root["preprocessor"] as? [String: Any] ?? [:]
        let enc = root["encoder"] as? [String: Any] ?? [:]
        let head = root["head"] as? [String: Any] ?? [:]

        let sampleRate = intValue(pre, "sample_rate", intValue(root, "sample_rate", 16000))
        let features = intValue(pre, "n_mels", intValue(pre, "features", intValue(enc, "in_channels", 64)))
        let winLength = intValue(pre, "win_length", 320)
        let hopLength = intValue(pre, "hop_length", 160)
        let nFFT = intValue(pre, "n_fft", 320)
        let center = pre["center"] as? Bool ?? false

        let frontendChannels = try intList(enc, "frontend_channels", [16, 32, 64])
        let downsampling = try intList(enc, "downsampling_factor", [1, 2, 1])
        let dims = try intList(enc, "encoder_dim", [768, 1024, 768])
        let layerCounts = try intList(enc, "num_encoder_layers", [4, 11, 4])
        let headCounts = try intList(enc, "num_heads", [12, 16, 12])
        let qdims = try intList(enc, "query_head_dim", [32, 32, 32])
        let vdims = try intList(enc, "value_head_dim", [32, 32, 32])
        let multiples = try intList(enc, "feedforward_multiple", [4, 4, 4])
        let kernels = try intList(enc, "conv_params", [5, 0, 5])
        let activation = (enc["activation"] as? String ?? "SiLU").lowercased()

        let stageCount = dims.count
        guard sampleRate == 16000, features >= 8, hopLength > 0, winLength > 0, nFFT >= winLength,
              frontendChannels.count == 3, frontendChannels.allSatisfy({ $0 > 0 }),
              stageCount >= 1, stageCount <= 8,
              downsampling.count == stageCount, layerCounts.count == stageCount, headCounts.count == stageCount,
              qdims.count == stageCount, vdims.count == stageCount, multiples.count == stageCount, kernels.count == stageCount,
              activation == "silu" else {
            throw GigaAMError.invalidConfiguration("zapformer_architecture")
        }

        var stages: [ZapformerStageConfiguration] = []
        stages.reserveCapacity(stageCount)
        for i in 0..<stageCount {
            let ds = downsampling[i], dim = dims[i], nLayers = layerCounts[i], nHeads = headCounts[i]
            let qd = qdims[i], vd = vdims[i], mult = multiples[i], k = kernels[i]
            guard ds >= 1, dim > 0, (1...32).contains(nLayers), nHeads > 0,
                  qd > 0, qd % 2 == 0, vd > 0, mult >= 1,
                  k == 0 || (k > 0 && k % 2 == 1) else {
                throw GigaAMError.invalidConfiguration("zapformer_stage")
            }
            stages.append(ZapformerStageConfiguration(
                downsampling: ds, dim: dim, layers: nLayers, heads: nHeads,
                qdim: qd, vdim: vd, multiple: mult, kernel: k
            ))
        }

        let headType = (head["type"] as? String ?? root["head_type"] as? String ?? "rnnt").lowercased()
        guard ["rnnt", "ctc"].contains(headType) else { throw GigaAMError.invalidConfiguration("head_type") }
        let predHidden = intValue(head, "pred_hidden", 320)
        let jointHidden = intValue(head, "joint_hidden", 320)

        let vocabulary: [String]
        let sentencePiece: Bool
        let controlTokens: Set<Int>
        if let inlineVocab = root["vocabulary"] as? [String], !inlineVocab.isEmpty, inlineVocab.count < 100_000 {
            vocabulary = inlineVocab
            sentencePiece = (root["tokenizer_type"] as? String)?.lowercased() == "sentencepiece" || headType == "rnnt"
            controlTokens = Set((root["tokenizer_control_token_ids"] as? [NSNumber] ?? []).map(\.intValue))
        } else if headType == "rnnt" {
            let tokenizerName = (root["tokenizer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName = (tokenizerName?.isEmpty == false) ? URL(fileURLWithPath: tokenizerName!).lastPathComponent : "tokenizer.model"
            let parsed = try SentencePieceModel.load(directory.appendingPathComponent(fileName))
            vocabulary = parsed.pieces
            sentencePiece = true
            controlTokens = parsed.controlTokens
        } else {
            throw GigaAMError.invalidConfiguration("vocabulary")
        }

        guard !vocabulary.isEmpty, vocabulary.count < 100_000 else {
            throw GigaAMError.invalidConfiguration("vocabulary")
        }
        let expectedClasses = vocabulary.count + 1
        if let declaredClasses = (head["num_classes"] as? NSNumber)?.intValue, declaredClasses != expectedClasses {
            throw GigaAMError.invalidConfiguration("num_classes")
        }

        let embedDim = dims[0]
        return Self(
            architecture: .zapformer,
            sampleRate: sampleRate, features: features, winLength: winLength, hopLength: hopLength, nFFT: nFFT, center: center,
            layers: layerCounts.reduce(0, +), dModel: embedDim, heads: headCounts[0],
            subsamplingKernel: 3, subsamplingFactor: 4, ropeBase: 10000.0, convKernel: kernels.first ?? 5, convNorm: "rms_norm",
            frontendChannels: frontendChannels, stages: stages,
            headType: headType, predHidden: predHidden, jointHidden: jointHidden,
            vocabulary: vocabulary, sentencePiece: sentencePiece, controlTokens: controlTokens
        )
    }

    private static func loadConformer(_ root: [String: Any]) throws -> Self {
        let pre = root["preprocessor"] as? [String: Any] ?? [:]
        let enc = root["encoder"] as? [String: Any] ?? [:]
        let head = root["head"] as? [String: Any] ?? [:]
        let headType = root["head_type"] as? String ?? "ctc"
        let decoder = head["decoder"] as? [String: Any] ?? [:]
        let joint = head["joint"] as? [String: Any] ?? [:]
        guard let vocabulary = root["vocabulary"] as? [String], !vocabulary.isEmpty, vocabulary.count < 100_000 else {
            throw GigaAMError.invalidConfiguration("vocabulary")
        }
        let configuration = Self(
            architecture: .conformer,
            sampleRate: intValue(root, "sample_rate", 16000), features: intValue(pre, "features", 64),
            winLength: intValue(pre, "win_length", 320), hopLength: intValue(pre, "hop_length", 160), nFFT: intValue(pre, "n_fft", 320),
            center: pre["center"] as? Bool ?? false,
            layers: intValue(enc, "n_layers", 16), dModel: intValue(enc, "d_model", 768), heads: intValue(enc, "n_heads", 16),
            subsamplingKernel: intValue(enc, "subs_kernel_size", 5), subsamplingFactor: intValue(enc, "subsampling_factor", 4),
            ropeBase: Double(intValue(enc, "pos_emb_max_len", 5000)), convKernel: intValue(enc, "conv_kernel_size", 5),
            convNorm: enc["conv_norm_type"] as? String ?? "layer_norm",
            frontendChannels: [], stages: [],
            headType: headType,
            predHidden: intValue(decoder, "pred_hidden", 320), jointHidden: intValue(joint, "joint_hidden", 320),
            vocabulary: vocabulary, sentencePiece: root["tokenizer_type"] as? String == "sentencepiece",
            controlTokens: Set((root["tokenizer_control_token_ids"] as? [NSNumber] ?? []).map(\.intValue)))
        guard configuration.sampleRate == 16000, configuration.features > 0, configuration.hopLength > 0,
              configuration.winLength > 0, configuration.nFFT >= configuration.winLength,
              configuration.dModel > 0, configuration.heads > 0, configuration.dModel % configuration.heads == 0,
              (configuration.dModel / configuration.heads) % 2 == 0, (1...64).contains(configuration.layers),
              configuration.subsamplingFactor > 1, configuration.subsamplingFactor & (configuration.subsamplingFactor - 1) == 0,
              configuration.convKernel % 2 == 1, configuration.subsamplingKernel % 2 == 1,
              enc["subsampling"] as? String ?? "conv1d" == "conv1d",
              enc["self_attention_model"] as? String ?? "rotary" == "rotary",
              ["layer_norm", "batch_norm"].contains(configuration.convNorm),
              ["ctc", "rnnt"].contains(headType) else {
            throw GigaAMError.invalidConfiguration("architecture")
        }
        if headType == "rnnt" {
            guard intValue(decoder, "pred_rnn_layers", 1) == 1, intValue(decoder, "num_classes", configuration.classes) == configuration.classes,
                  intValue(joint, "num_classes", configuration.classes) == configuration.classes else {
                throw GigaAMError.invalidConfiguration("rnnt")
            }
        } else if let classes = (head["num_classes"] as? NSNumber)?.intValue, classes != configuration.classes {
            throw GigaAMError.invalidConfiguration("ctc")
        }
        return configuration
    }
}

/// Minimal, zero-dependency SentencePiece `.model` protobuf reader (`ModelProto.pieces`).
enum SentencePieceModel {
    struct Parsed {
        let pieces: [String]
        let controlTokens: Set<Int>
    }

    static func load(_ url: URL) throws -> Parsed {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size < 8_000_000 else {
            throw GigaAMError.invalidConfiguration("tokenizer")
        }
        return try parse(Data(contentsOf: url))
    }

    static func parse(_ data: Data) throws -> Parsed {
        var pieces: [String] = []
        var controlTokens: Set<Int> = []
        var offset = 0

        func readVarint(in bytes: Data, cursor: inout Int, limit: Int) throws -> UInt64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while cursor < limit {
                let byte = bytes[cursor]; cursor += 1
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return value }
                shift += 7
                if shift >= 64 { throw GigaAMError.invalidConfiguration("tokenizer_varint") }
            }
            throw GigaAMError.invalidConfiguration("tokenizer_eof")
        }

        func skipField(wireType: UInt64, in bytes: Data, cursor: inout Int, limit: Int) throws {
            switch wireType {
            case 0: _ = try readVarint(in: bytes, cursor: &cursor, limit: limit)
            case 1:
                guard cursor + 8 <= limit else { throw GigaAMError.invalidConfiguration("tokenizer_eof") }
                cursor += 8
            case 2:
                let length = Int(try readVarint(in: bytes, cursor: &cursor, limit: limit))
                guard length >= 0, cursor + length <= limit else { throw GigaAMError.invalidConfiguration("tokenizer_eof") }
                cursor += length
            case 5:
                guard cursor + 4 <= limit else { throw GigaAMError.invalidConfiguration("tokenizer_eof") }
                cursor += 4
            default:
                throw GigaAMError.invalidConfiguration("tokenizer_wire")
            }
        }

        let end = data.count
        while offset < end {
            let tag = try readVarint(in: data, cursor: &offset, limit: end)
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            if fieldNumber == 1, wireType == 2 {
                let length = Int(try readVarint(in: data, cursor: &offset, limit: end))
                guard length >= 0, offset + length <= end else { throw GigaAMError.invalidConfiguration("tokenizer_piece") }
                let subEnd = offset + length
                var sub = offset
                var pieceText = ""
                var pieceType: UInt64 = 1
                while sub < subEnd {
                    let subTag = try readVarint(in: data, cursor: &sub, limit: subEnd)
                    let subField = subTag >> 3
                    let subWire = subTag & 0x07
                    if subField == 1, subWire == 2 {
                        let strLen = Int(try readVarint(in: data, cursor: &sub, limit: subEnd))
                        guard strLen >= 0, sub + strLen <= subEnd,
                              let decoded = String(data: data.subdata(in: sub..<(sub + strLen)), encoding: .utf8) else {
                            throw GigaAMError.invalidConfiguration("tokenizer_utf8")
                        }
                        pieceText = decoded
                        sub += strLen
                    } else if subField == 3, subWire == 0 {
                        pieceType = try readVarint(in: data, cursor: &sub, limit: subEnd)
                    } else {
                        try skipField(wireType: subWire, in: data, cursor: &sub, limit: subEnd)
                    }
                }
                let index = pieces.count
                pieces.append(pieceText)
                if pieceType == 3 { controlTokens.insert(index) } // SentencePiece.Type.CONTROL
                offset = subEnd
            } else {
                try skipField(wireType: wireType, in: data, cursor: &offset, limit: end)
            }
        }
        guard !pieces.isEmpty else { throw GigaAMError.invalidConfiguration("tokenizer_empty") }
        return Parsed(pieces: pieces, controlTokens: controlTokens)
    }
}

struct GigaAMWord: Equatable {
    let text: String
    let start: Double
    let end: Double
}

final class GigaAMModel {
    let configuration: GigaAMConfiguration
    private let weights: [String: MLXArray]
    private let melFilterbank: MLXArray
    private let window: [Float]
    private let rnnt: RNNTDecoder?
    private let jointEncKey: String

    init(directory: URL) throws {
        let c = try GigaAMConfiguration.load(directory)
        let primaryName = c.architecture == .zapformer ? "weights.safetensors" : "model.safetensors"
        let fallbackName = c.architecture == .zapformer ? "model.safetensors" : "weights.safetensors"
        let url: URL
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(primaryName).path) {
            url = directory.appendingPathComponent(primaryName)
        } else {
            url = directory.appendingPathComponent(fallbackName)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw GigaAMError.missingWeight(primaryName) }
        var loaded = try loadArrays(url: url)

        let filterbank: MLXArray
        if let storedFB = loaded.removeValue(forKey: "mel_filterbank") {
            guard storedFB.ndim == 2, storedFB.dim(0) == c.nFFT / 2 + 1, storedFB.dim(1) == c.features else {
                throw GigaAMError.invalidConfiguration("mel_filterbank")
            }
            filterbank = storedFB.asType(.float32)
        } else if c.architecture == .zapformer {
            filterbank = Self.htkMelFilterbank(sampleRate: c.sampleRate, nFFT: c.nFFT, nMels: c.features)
        } else {
            throw GigaAMError.missingWeight("mel_filterbank")
        }

        let analysisWindow: [Float]
        if let stored = loaded.removeValue(forKey: "stft_window") {
            guard stored.ndim == 1, stored.dim(0) == c.winLength else { throw GigaAMError.invalidConfiguration("stft_window") }
            analysisWindow = stored.asType(.float32).asArray(Float.self)
        } else {
            // torch.hann_window(periodic=True), matching torchaudio and aystream/gigaam-mlx.
            analysisWindow = (0..<c.winLength).map { Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double($0) / Double(c.winLength))) }
        }

        let rnntPrefix = loaded["decoder.embed.weight"] != nil ? "" : "head."
        let resolvedJointEncKey = loaded["joint.enc_proj.weight"] != nil ? "joint.enc_proj" : "head.joint.enc"

        let decodedRNNT: RNNTDecoder?
        if c.headType == "rnnt" {
            decodedRNNT = try RNNTDecoder(weights: &loaded, configuration: c, prefix: rnntPrefix)
        } else {
            decodedRNNT = nil
        }

        var prepared: [String: MLXArray] = [:]
        prepared.reserveCapacity(loaded.count)
        let keys = Array(loaded.keys)
        if c.architecture == .zapformer {
            // Keep Zapformer encoder weights in their native FP16 to keep peak RAM well under 2 GB.
            // Only the tiny joint.enc_proj layer stays float32 to match the CPU RNN-T decoder.
            for key in keys {
                if let value = loaded.removeValue(forKey: key) {
                    let stored = key.hasPrefix(resolvedJointEncKey + ".") ? value.asType(.float32) : value
                    eval(stored)
                    prepared[key] = stored
                }
            }
        } else {
            // Legacy Conformer v3: upcast activations/weights to float32 like upstream CPU path.
            for key in keys {
                if let value = loaded.removeValue(forKey: key) {
                    let cast = value.asType(.float32)
                    eval(cast)
                    prepared[key] = cast
                }
            }
        }

        configuration = c
        melFilterbank = filterbank
        eval(melFilterbank)
        window = analysisWindow
        weights = prepared
        rnnt = decodedRNNT
        jointEncKey = resolvedJointEncKey
        try validateEncoderWeights()
        Memory.clearCache()
    }

    /// HTK mel filterbank matching `librosa` / `torchaudio` / `aystream/gigaam-mlx/audio.py`.
    /// Shape: `[nFFT / 2 + 1, nMels]` in float32.
    static func htkMelFilterbank(sampleRate: Int, nFFT: Int, nMels: Int) -> MLXArray {
        let bins = nFFT / 2 + 1
        let mMin = 2595.0 * log10(1.0 + 0.0 / 700.0)
        let mMax = 2595.0 * log10(1.0 + (Double(sampleRate) / 2.0) / 700.0)
        let fPts = (0..<(nMels + 2)).map { i -> Double in
            let mel = mMin + (mMax - mMin) * Double(i) / Double(nMels + 1)
            return 700.0 * (pow(10.0, mel / 2595.0) - 1.0)
        }
        var basis = [Float](repeating: 0, count: bins * nMels)
        for k in 0..<bins {
            let freq = Double(k) * Double(sampleRate) / Double(nFFT)
            for m in 0..<nMels {
                let lower = (freq - fPts[m]) / (fPts[m + 1] - fPts[m])
                let upper = (fPts[m + 2] - freq) / (fPts[m + 2] - fPts[m + 1])
                basis[k * nMels + m] = Float(max(0.0, min(lower, upper)))
            }
        }
        return MLXArray(basis, [bins, nMels])
    }

    private func weight(_ key: String) throws -> MLXArray {
        guard let value = weights[key] else { throw GigaAMError.missingWeight(key) }
        return value
    }

    private func validateEncoderWeights() throws {
        let c = configuration
        switch c.architecture {
        case .conformer:
            let first = try weight("encoder.pre_encode.conv.0.weight")
            guard first.shape == [c.dModel, c.subsamplingKernel, c.features] else { throw GigaAMError.invalidConfiguration("pre_encode") }
            for layer in 0..<c.layers {
                let prefix = "encoder.layers.\(layer)."
                for name in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2", "norm_out",
                             "feed_forward1.linear1", "feed_forward1.linear2", "feed_forward2.linear1", "feed_forward2.linear2",
                             "self_attn.linear_q", "self_attn.linear_k", "self_attn.linear_v", "self_attn.linear_out",
                             "conv.pointwise_conv1", "conv.depthwise_conv", "conv.pointwise_conv2", "conv.batch_norm"] {
                    _ = try weight(prefix + name + ".weight")
                }
            }
            let depthwise = try weight("encoder.layers.0.conv.depthwise_conv.weight")
            guard depthwise.shape == [c.dModel, c.convKernel, 1] else { throw GigaAMError.invalidConfiguration("depthwise") }
            if c.headType == "ctc" {
                guard try weight("head.decoder_layers.0.weight").shape == [c.classes, 1, c.dModel] else { throw GigaAMError.invalidConfiguration("ctc_head") }
            }
        case .zapformer:
            let c1 = c.frontendChannels[0], c2 = c.frontendChannels[1], c3 = c.frontendChannels[2]
            guard try weight("encoder.encoder_embed.conv1.weight").shape == [c1, 3, 3, 1],
                  try weight("encoder.encoder_embed.conv2.weight").shape == [c2, 3, 3, c1],
                  try weight("encoder.encoder_embed.conv3.weight").shape == [c3, 3, 3, c2],
                  try weight("encoder.encoder_embed.convnext.depthwise_conv.weight").shape == [c3, 3, 3, 1],
                  try weight("encoder.encoder_embed.convnext.pointwise_conv1.weight").shape == [c3 * 3, 1, 1, c3],
                  try weight("encoder.encoder_embed.convnext.pointwise_conv2.weight").shape == [c3, 1, 1, c3 * 3] else {
                throw GigaAMError.invalidConfiguration("zapformer_frontend")
            }
            let freqOut = ((c.features - 1) / 2 - 1) / 2
            guard try weight("encoder.encoder_embed.out.weight").shape == [c.dModel, c3 * freqOut] else {
                throw GigaAMError.invalidConfiguration("zapformer_frontend_out")
            }
            for (stageIndex, stage) in c.stages.enumerated() {
                let sp = "encoder.encoders.\(stageIndex)."
                guard try weight(sp + "proj.weight").shape == [stage.dim, c.dModel * stage.downsampling],
                      try weight(sp + "residual_scales").shape == [stage.layers + 1],
                      try weight(sp + "input_scale").size == 1 else {
                    throw GigaAMError.invalidConfiguration("zapformer_stage_\(stageIndex)")
                }
                for layer in 0..<stage.layers {
                    let lp = sp + "layers.\(layer)."
                    for name in ["feed_forward1.in_proj", "feed_forward1.out_proj",
                                 "self_attn.in_norm", "self_attn.qk_in_proj", "self_attn.vg_in_proj", "self_attn.out_proj",
                                 "norm"] {
                        _ = try weight(lp + name + ".weight")
                    }
                    if stage.kernel > 0 {
                        guard try weight(lp + "conv_module.depthwise_conv.weight").shape == [stage.dim, stage.kernel, 1] else {
                            throw GigaAMError.invalidConfiguration("zapformer_conv")
                        }
                        for name in ["conv_module.in_proj", "conv_module.out_proj",
                                     "feed_forward2.in_proj", "feed_forward2.out_proj"] {
                            _ = try weight(lp + name + ".weight")
                        }
                        _ = try weight(lp + "conv_module.weighted_mean_weights")
                    }
                }
            }
            _ = try weight("encoder.out_norm.scale")
            _ = try weight("encoder.out_norm.eps")
            if c.headType == "ctc" {
                let ctcKey = weights["head.decoder_layers.weight"] != nil ? "head.decoder_layers.weight" : "head.decoder_layers.0.weight"
                guard try weight(ctcKey).shape == [c.classes, 1, c.dModel] else { throw GigaAMError.invalidConfiguration("ctc_head") }
            }
        }
    }

    // MARK: Features

    /// Log-mel spectrogram matching torchaudio MelSpectrogram(power: 2) + log(clamp(1e-9, 1e9)).
    func features(_ samples: [Float]) throws -> MLXArray {
        let c = configuration
        var signal = samples
        if c.center {
            let pad = c.nFFT / 2
            guard signal.count > pad else { throw GigaAMError.invalidAudio }
            let left = (1...pad).map { signal[$0] }.reversed()
            let right = (1...pad).map { signal[signal.count - 1 - $0] }
            signal = Array(left) + signal + right
        }
        guard signal.count >= c.winLength else { throw GigaAMError.invalidAudio }
        let frames = 1 + (signal.count - c.winLength) / c.hopLength
        var framed = [Float](repeating: 0, count: frames * c.nFFT)
        let offset = (c.nFFT - c.winLength) / 2 // torch centers a shorter window inside n_fft
        signal.withUnsafeBufferPointer { source in
            framed.withUnsafeMutableBufferPointer { target in
                for frame in 0..<frames {
                    let base = frame * c.hopLength
                    for index in 0..<c.winLength {
                        target[frame * c.nFFT + offset + index] = source[base + index] * window[index]
                    }
                }
            }
        }
        let spectrum = rfft(MLXArray(framed, [frames, c.nFFT]), n: c.nFFT, axis: -1, stream: .cpu)
        let power = square(abs(spectrum, stream: .cpu), stream: .cpu)
        let mel = matmul(power, melFilterbank)
        return log(clip(mel, min: Float(1e-9), max: Float(1e9))).expandedDimensions(axis: 0)
    }

    // MARK: Shared Ops

    private func linear(_ x: MLXArray, _ prefix: String, bias: Bool = true) throws -> MLXArray {
        let y = matmul(x, try weight(prefix + ".weight").transposed())
        return bias ? y + (try weight(prefix + ".bias")) : y
    }

    private func conv(_ x: MLXArray, _ prefix: String, stride: Int = 1, padding: Int = 0, groups: Int = 1) throws -> MLXArray {
        conv1d(x, try weight(prefix + ".weight"), stride: stride, padding: padding, groups: groups) + (try weight(prefix + ".bias"))
    }

    private func conv2(_ x: MLXArray, _ prefix: String, stride: IntOrPair = 1, padding: IntOrPair = 0, groups: Int = 1) throws -> MLXArray {
        conv2d(x, try weight(prefix + ".weight"), stride: stride, padding: padding, groups: groups) + (try weight(prefix + ".bias"))
    }

    private func norm(_ x: MLXArray, _ prefix: String) throws -> MLXArray {
        layerNorm(x, weight: try weight(prefix + ".weight"), bias: try weight(prefix + ".bias"), eps: 1e-5)
    }

    private static func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }

    private static func rotateHalf(_ x: MLXArray) -> MLXArray {
        let parts = split(x, parts: 2, axis: -1)
        return concatenated([-parts[1], parts[0]], axis: -1)
    }

    private static func applyZapformerRoPE(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let b = x.dim(0), h = x.dim(1), s = x.dim(2), d = x.dim(3)
        let pairs = x.reshaped([b, h, s, d / 2, 2])
        let x0 = pairs[0..., 0..., 0..., 0..., 0]
        let x1 = pairs[0..., 0..., 0..., 0..., 1]
        let y0 = x0 * cos - x1 * sin
        let y1 = x0 * sin + x1 * cos
        return stacked([y0, y1], axis: -1).reshaped([b, h, s, d])
    }

    // MARK: Encoder

    /// Returns encoder output `[T, d_model]`.
    func encode(_ features: MLXArray) throws -> MLXArray {
        switch configuration.architecture {
        case .conformer: return try encodeConformer(features)
        case .zapformer: return try encodeZapformer(features)
        }
    }

    private func encodeZapformer(_ features: MLXArray) throws -> MLXArray {
        let c = configuration
        let targetDType = try weight("encoder.out_norm.scale").dtype
        var x = features.asType(targetDType)
        guard x.dim(1) >= 1 else { return MLXArray.zeros([0, c.dModel], dtype: targetDType) }

        // 1. Causal 2D Conv + ConvNeXt 4x subsampling frontend
        let f = "encoder.encoder_embed."
        x = x.expandedDimensions(axis: -1) // [1, T_mel, F, 1]
        x = padded(x, widths: [IntOrPair(0), IntOrPair((2, 0)), IntOrPair((1, 1)), IntOrPair(0)])
        x = Self.silu(try conv2(x, f + "conv1", stride: 1, padding: 0))
        x = Self.silu(try conv2(x, f + "conv2", stride: 2, padding: IntOrPair((1, 0))))
        x = Self.silu(try conv2(x, f + "conv3", stride: 2, padding: IntOrPair((1, 0))))

        let cnResidual = x
        var cn = padded(x, widths: [IntOrPair(0), IntOrPair((2, 0)), IntOrPair((1, 1)), IntOrPair(0)])
        cn = try conv2(cn, f + "convnext.depthwise_conv", stride: 1, padding: 0, groups: c.frontendChannels[2])
        cn = Self.silu(try conv2(cn, f + "convnext.pointwise_conv1", stride: 1, padding: 0))
        x = cnResidual + (try conv2(cn, f + "convnext.pointwise_conv2", stride: 1, padding: 0))

        let b = x.dim(0), originalT = x.dim(1), freqOut = x.dim(2), ch = x.dim(3)
        x = x.transposed(0, 1, 3, 2).reshaped([b, originalT, ch * freqOut])
        x = try linear(x, f + "out")
        eval(x)

        // 2. Pad time to multiple of max downsampling factor
        let maxDS = c.stages.map(\.downsampling).max() ?? 1
        let padT = (maxDS - (originalT % maxDS)) % maxDS
        if padT > 0 {
            x = padded(x, widths: [IntOrPair(0), IntOrPair((0, padT)), IntOrPair(0)])
        }
        let tPad = x.dim(1)
        let validFull = MLXArray((0..<tPad).map { $0 < originalT }).reshaped([1, tPad])
        let quarter = MLXArray(Float(0.25)).asType(targetDType)

        // 3. Three Zapformer stages
        for (stageIndex, stage) in c.stages.enumerated() {
            let sp = "encoder.encoders.\(stageIndex)."
            if stage.downsampling > 1 {
                x = x * validFull.expandedDimensions(axis: -1).asType(x.dtype)
            }
            let seqLen = tPad / stage.downsampling
            x = x.reshaped([1, seqLen, c.dModel * stage.downsampling])
            let valid = MLXArray((0..<seqLen).map { ($0 * stage.downsampling) < originalT }).reshaped([1, seqLen])
            let validMask = valid.expandedDimensions(axis: -1).asType(x.dtype)

            // F16-rounded interleaved RoPE tables matching ai-sage/GigaAM-v4 rope_bank
            let halfQ = stage.qdim / 2
            let invFreq = MLXArray((0..<halfQ).map { Float(1.0 / pow(c.ropeBase, Double(2 * $0) / Double(stage.qdim))) })
            let pos = MLXArray((0..<seqLen).map { Float($0) })
            let freqs = matmul(pos.reshaped([seqLen, 1]), invFreq.reshaped([1, halfQ]))
            let cosTable = cos(freqs).asType(.float16).asType(x.dtype).reshaped([1, 1, seqLen, halfQ])
            let sinTable = sin(freqs).asType(.float16).asType(x.dtype).reshaped([1, 1, seqLen, halfQ])

            let attnMask: MLXFast.ScaledDotProductAttentionMaskMode
            if padT > 0 && stage.downsampling == 1 {
                let additive = MLXArray((0..<seqLen).map { ($0 * stage.downsampling) < originalT ? Float(0) : -Float.infinity })
                    .asType(x.dtype).reshaped([1, 1, 1, seqLen])
                attnMask = .array(additive)
            } else {
                attnMask = .none
            }

            let stageResidual = x
            let projWeight = try weight(sp + "proj.weight")
            let weightScale = MLXArray(Float(pow(Double(projWeight.dim(1)), -0.5) / 0.3)).asType(projWeight.dtype)
            let scaledProj = projWeight * weightScale
            let residualScales = try weight(sp + "residual_scales")
            let inputScale = try weight(sp + "input_scale")

            x = matmul(x, scaledProj.transposed())
            var bypass = residualScales[0] * x
            x = inputScale * x

            let attnScale = Float(pow(Double(stage.qdim), -0.5))
            let convRadius = (stage.kernel - 1) / 2
            let validCount = Float(max(1, (0..<seqLen).reduce(0) { $0 + (($1 * stage.downsampling) < originalT ? 1 : 0) }))

            for layer in 0..<stage.layers {
                let lp = sp + "layers.\(layer)."
                let layerResidual = x
                let qk = x

                // Feed-forward 1
                x = x + (try linear(Self.silu(try linear(x, lp + "feed_forward1.in_proj")), lp + "feed_forward1.out_proj"))

                // Gated self-attention with RMSNorm + interleaved RoPE
                let qkNorm = MLXFast.rmsNorm(qk, weight: try weight(lp + "self_attn.in_norm.weight"), eps: 1e-6)
                let qkParts = split(try linear(qkNorm, lp + "self_attn.qk_in_proj"), parts: 2, axis: -1)
                let q = Self.applyZapformerRoPE(qkParts[0].reshaped([1, seqLen, stage.heads, stage.qdim]).transposed(0, 2, 1, 3), cos: cosTable, sin: sinTable)
                let k = Self.applyZapformerRoPE(qkParts[1].reshaped([1, seqLen, stage.heads, stage.qdim]).transposed(0, 2, 1, 3), cos: cosTable, sin: sinTable)

                let vgParts = split(try linear(x, lp + "self_attn.vg_in_proj"), parts: 3, axis: -1)
                let v = (vgParts[0] * sigmoid(vgParts[1])).reshaped([1, seqLen, stage.heads, stage.vdim]).transposed(0, 2, 1, 3)
                let attended = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: attnScale, mask: attnMask)
                    .transposed(0, 2, 1, 3).reshaped([1, seqLen, stage.heads * stage.vdim])
                x = x + (try linear(attended * sigmoid(vgParts[2]), lp + "self_attn.out_proj"))

                // Optional convolution module + feed-forward 2
                if stage.kernel > 0 {
                    let convParts = split(try linear(x, lp + "conv_module.in_proj"), parts: 2, axis: -1)
                    let cx = convParts[0] * validMask
                    let meanVal = (sum(cx.asType(.float32), axis: 1, keepDims: true) / validCount).asType(x.dtype)
                        * (try weight(lp + "conv_module.weighted_mean_weights"))
                    let cy = try conv(cx, lp + "conv_module.depthwise_conv", padding: convRadius, groups: stage.dim)
                    x = x + (try linear(Self.silu((cy + meanVal) * sigmoid(convParts[1])), lp + "conv_module.out_proj"))
                    x = x + (try linear(Self.silu(try linear(x, lp + "feed_forward2.in_proj")), lp + "feed_forward2.out_proj"))
                }

                x = MLXFast.rmsNorm(layerResidual + quarter * (x - layerResidual), weight: try weight(lp + "norm.weight"), eps: 1e-6)
                bypass = bypass + residualScales[layer + 1] * x
                // Bound the lazy graph: evaluate one Zapformer layer at a time to cap peak RAM.
                eval(x, bypass)
            }

            x = stageResidual + matmul(bypass, scaledProj)
            x = x.reshaped([1, tPad, c.dModel])
            eval(x)
        }

        // 4. ScalarRmsNorm output projection
        let cropped = x[0..., 0..<originalT, 0...]
        let xf = cropped.asType(.float32)
        let eps = (try weight("encoder.out_norm.eps")).asType(.float32)
        let scale = (try weight("encoder.out_norm.scale")).asType(.float32)
        let xSq = mean(xf * xf, axis: -1, keepDims: true) + eps * eps
        let normalized = (xf * (scale * rsqrt(xSq))).asType(targetDType)
        eval(normalized)
        return normalized[0]
    }

    private func encodeConformer(_ features: MLXArray) throws -> MLXArray {
        let c = configuration
        var x = features
        let stages = Int(log2(Double(c.subsamplingFactor)))
        let padding = (c.subsamplingKernel - 1) / 2
        for stage in 0..<stages {
            x = maximum(try conv(x, "encoder.pre_encode.conv.\(stage * 2)", stride: 2, padding: padding), Float(0))
        }
        let time = x.dim(1), headDim = c.dModel / c.heads
        let inverse = MLXArray(stride(from: 0, to: headDim, by: 2).map { Float(1 / pow(c.ropeBase, Double($0) / Double(headDim))) })
        let positions = MLXArray((0..<time).map { Float($0) })
        let frequencies = matmul(positions.reshaped([time, 1]), inverse.reshaped([1, headDim / 2]))
        let angles = concatenated([frequencies, frequencies], axis: -1).reshaped([1, time, 1, headDim])
        let cosine = cos(angles), sine = sin(angles)
        let scale = Float(1 / sqrt(Double(headDim)))
        for layer in 0..<c.layers {
            let p = "encoder.layers.\(layer)."
            var residual = x
            var h = try linear(Self.silu(try linear(try norm(residual, p + "norm_feed_forward1"), p + "feed_forward1.linear1")), p + "feed_forward1.linear2")
            residual = residual + h * Float(0.5)

            h = try norm(residual, p + "norm_self_att")
            let heads = h.reshaped([1, time, c.heads, headDim])
            let rotated = (heads * cosine + Self.rotateHalf(heads) * sine).reshaped([1, time, c.dModel])
            let q = try linear(rotated, p + "self_attn.linear_q").reshaped([1, time, c.heads, headDim]).transposed(0, 2, 1, 3)
            let k = try linear(rotated, p + "self_attn.linear_k").reshaped([1, time, c.heads, headDim]).transposed(0, 2, 1, 3)
            let v = try linear(h, p + "self_attn.linear_v").reshaped([1, time, c.heads, headDim]).transposed(0, 2, 1, 3)
            let attention = softmax(matmul(q * scale, k.transposed(0, 1, 3, 2)), axis: -1, precise: true)
            h = matmul(attention, v).transposed(0, 2, 1, 3).reshaped([1, time, c.dModel])
            residual = residual + (try linear(h, p + "self_attn.linear_out"))

            h = try norm(residual, p + "norm_conv")
            h = try conv(h, p + "conv.pointwise_conv1")
            let gates = split(h, parts: 2, axis: -1)
            h = gates[0] * sigmoid(gates[1])
            h = try conv(h, p + "conv.depthwise_conv", padding: (c.convKernel - 1) / 2, groups: c.dModel)
            if c.convNorm == "layer_norm" {
                h = try norm(h, p + "conv.batch_norm")
            } else {
                let mean = try weight(p + "conv.batch_norm.running_mean"), variance = try weight(p + "conv.batch_norm.running_var")
                h = (h - mean) * rsqrt(variance + Float(1e-5)) * (try weight(p + "conv.batch_norm.weight")) + (try weight(p + "conv.batch_norm.bias"))
            }
            h = try conv(Self.silu(h), p + "conv.pointwise_conv2")
            residual = residual + h

            h = try linear(Self.silu(try linear(try norm(residual, p + "norm_feed_forward2"), p + "feed_forward2.linear1")), p + "feed_forward2.linear2")
            residual = residual + h * Float(0.5)
            x = try norm(residual, p + "norm_out")
            // Bound the lazy graph: one evaluated layer at a time.
            eval(x)
        }
        return x[0]
    }

    // MARK: Decoding

    /// Greedy decoding to `(token, frame)` pairs.
    func decode(_ encoded: MLXArray) throws -> [(Int, Int)] {
        if let rnnt {
            let encInput = encoded.asType(try weight(jointEncKey + ".weight").dtype)
            let projected = (try linear(encInput, jointEncKey)).asType(.float32)
            eval(projected)
            return try rnnt.greedy(projectedEncoder: projected.asArray(Float.self), frames: encoded.dim(0))
        }
        let ctcPrefix = weights["head.decoder_layers.weight"] != nil ? "head.decoder_layers" : "head.decoder_layers.0"
        let ctcWeight = try weight(ctcPrefix + ".weight")
        let encInput = encoded.asType(ctcWeight.dtype)
        let logits = matmul(encInput, ctcWeight.squeezed(axis: 1).transposed()) + (try weight(ctcPrefix + ".bias"))
        let labels = argMax(logits, axis: -1).asArray(Int32.self).map { Int($0) }
        var result: [(Int, Int)] = []
        var previous = -1
        for (frame, label) in labels.enumerated() {
            if label != configuration.blank && label != previous { result.append((label, frame)) }
            previous = label
        }
        return result
    }

    /// Word timestamps follow upstream `frames_to_words`: a SentencePiece `▁` (or a
    /// char-wise space) starts a word; start = first frame, end = last frame + 1.
    static func words(tokens: [(Int, Int)], vocabulary: [String], sentencePiece: Bool, controlTokens: Set<Int>, frameSeconds: Double) -> [GigaAMWord] {
        var words: [GigaAMWord] = []
        var bytes: [UInt8] = [], first = -1, last = -1
        func commit() {
            defer { bytes.removeAll(); first = -1; last = -1 }
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, first >= 0 else { return }
            words.append(GigaAMWord(text: " " + text, start: Double(first) * frameSeconds, end: Double(last + 1) * frameSeconds))
        }
        for (token, frame) in tokens {
            guard token >= 0, token < vocabulary.count, !controlTokens.contains(token) else { continue }
            var piece = vocabulary[token]
            if !sentencePiece {
                if piece == " " { commit(); continue }
            } else if piece == "<unk>" {
                piece = "\u{2047}"
            } else if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"), let byte = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                if first < 0 { first = frame }
                bytes.append(byte); last = frame
                continue
            }
            if piece.hasPrefix("\u{2581}") {
                commit()
                piece.removeFirst()
            }
            piece = piece.replacingOccurrences(of: "\u{2581}", with: " ")
            if first < 0 { first = frame }
            bytes.append(contentsOf: Array(piece.utf8)); last = frame
        }
        commit()
        return words
    }

    /// One bounded window of 16 kHz mono PCM to timed words (window-relative seconds).
    func transcribe(_ samples: [Float]) throws -> [GigaAMWord] {
        let encoded = try encode(try self.features(samples))
        let frames = encoded.dim(0)
        guard frames > 0 else { return [] }
        let tokens = try decode(encoded)
        let duration = Double(samples.count) / Double(configuration.sampleRate)
        let c = configuration
        return Self.words(tokens: tokens, vocabulary: c.vocabulary, sentencePiece: c.sentencePiece, controlTokens: c.controlTokens,
                          frameSeconds: duration / Double(frames)).map {
            GigaAMWord(text: $0.text, start: min($0.start, duration), end: min(max($0.end, $0.start), duration))
        }
    }
}

/// Single-layer LSTM prediction network and joint, run on the CPU with Accelerate.
/// Each step is a few small mat-vecs, cheaper than a GPU round trip per frame.
private final class RNNTDecoder {
    private let hidden: Int
    private let jointHidden: Int
    private let classes: Int
    private let blank: Int
    private let embedding: [Float]
    private let inputWeights: [Float]
    private let hiddenWeights: [Float]
    private let lstmBias: [Float]
    private let predictionWeights: [Float]
    private let predictionBias: [Float]
    private let outputWeights: [Float]
    private let outputBias: [Float]
    private let maximumSymbols = 10
    private let zeroGates: [Float]

    init(weights: inout [String: MLXArray], configuration c: GigaAMConfiguration, prefix: String) throws {
        func take(_ key: String, _ shape: [Int], remove: Bool = true) throws -> [Float] {
            guard let value = remove ? weights.removeValue(forKey: key) : weights[key] else { throw GigaAMError.missingWeight(key) }
            guard value.shape == shape else { throw GigaAMError.invalidConfiguration(key) }
            return value.asType(.float32).asArray(Float.self)
        }
        hidden = c.predHidden; jointHidden = c.jointHidden; classes = c.classes; blank = c.blank
        zeroGates = [Float](repeating: 0, count: 4 * c.predHidden)
        let predKey = weights[prefix + "joint.pred_proj.weight"] != nil ? prefix + "joint.pred_proj" : prefix + "joint.pred"
        let outKey = weights[prefix + "joint.out.weight"] != nil ? prefix + "joint.out" : prefix + "joint.joint_net_linear"
        let encKey = weights[prefix + "joint.enc_proj.weight"] != nil ? prefix + "joint.enc_proj" : prefix + "joint.enc"

        embedding = try take(prefix + "decoder.embed.weight", [c.classes, c.predHidden])
        inputWeights = try take(prefix + "decoder.lstm.Wx", [4 * c.predHidden, c.predHidden])
        hiddenWeights = try take(prefix + "decoder.lstm.Wh", [4 * c.predHidden, c.predHidden])
        lstmBias = try take(prefix + "decoder.lstm.bias", [4 * c.predHidden])
        predictionWeights = try take(predKey + ".weight", [c.jointHidden, c.predHidden])
        predictionBias = try take(predKey + ".bias", [c.jointHidden])
        outputWeights = try take(outKey + ".weight", [c.classes, c.jointHidden])
        outputBias = try take(outKey + ".bias", [c.classes])
        guard let encW = weights[encKey + ".weight"], encW.shape == [c.jointHidden, c.dModel],
              let encB = weights[encKey + ".bias"], encB.shape == [c.jointHidden] else {
            throw GigaAMError.invalidConfiguration("joint")
        }
    }

    /// y = W x + b, W row-major [rows, columns].
    private func affine(_ w: [Float], _ x: [Float], _ b: [Float], rows: Int, columns: Int) -> [Float] {
        var y = [Float](repeating: 0, count: rows)
        vDSP_mmul(w, 1, x, 1, &y, 1, vDSP_Length(rows), 1, vDSP_Length(columns))
        return vDSP.add(y, b)
    }

    private static func sigmoid(_ x: Float) -> Float { 1 / (1 + exp(-x)) }

    /// PyTorch gate order i, f, g, o. A nil label is the zero "start" input.
    private func step(_ label: Int?, _ state: (h: [Float], c: [Float])) -> (output: [Float], state: (h: [Float], c: [Float])) {
        let input = label.map { Array(embedding[($0 * hidden)..<(($0 + 1) * hidden)]) } ?? [Float](repeating: 0, count: hidden)
        let gates = vDSP.add(affine(inputWeights, input, lstmBias, rows: 4 * hidden, columns: hidden),
                             affine(hiddenWeights, state.h, zeroGates, rows: 4 * hidden, columns: hidden))
        var h = [Float](repeating: 0, count: hidden), c = [Float](repeating: 0, count: hidden)
        for j in 0..<hidden {
            let i = Self.sigmoid(gates[j]), f = Self.sigmoid(gates[hidden + j])
            let g = tanh(gates[2 * hidden + j]), o = Self.sigmoid(gates[3 * hidden + j])
            c[j] = f * state.c[j] + i * g
            h[j] = o * tanh(c[j])
        }
        return (h, (h, c))
    }

    /// Upstream RNNTGreedyDecoding: at most ten symbols per frame; the prediction
    /// state advances only on a non-blank symbol.
    func greedy(projectedEncoder: [Float], frames: Int) throws -> [(Int, Int)] {
        guard projectedEncoder.count == frames * jointHidden else { throw GigaAMError.invalidConfiguration("encoder") }
        let zero = [Float](repeating: 0, count: hidden)
        var state = (h: zero, c: zero)
        var label: Int? = nil
        var prediction = step(nil, state)
        var predicted = affine(predictionWeights, prediction.output, predictionBias, rows: jointHidden, columns: hidden)
        var result: [(Int, Int)] = []
        var joint = [Float](repeating: 0, count: jointHidden)
        var logits = [Float](repeating: 0, count: classes)
        for t in 0..<frames {
            if t % 256 == 0 { try Task.checkCancellation() }
            for _ in 0..<maximumSymbols {
                projectedEncoder.withUnsafeBufferPointer { encoder in
                    for j in 0..<jointHidden { joint[j] = max(0, encoder[t * jointHidden + j] + predicted[j]) }
                }
                logits = affine(outputWeights, joint, outputBias, rows: classes, columns: jointHidden)
                var best: Float = 0; var index: vDSP_Length = 0
                vDSP_maxvi(logits, 1, &best, &index, vDSP_Length(classes))
                let symbol = Int(index)
                if symbol == blank { break }
                result.append((symbol, t))
                state = prediction.state
                label = symbol
                prediction = step(label, state)
                predicted = affine(predictionWeights, prediction.output, predictionBias, rows: jointHidden, columns: hidden)
            }
        }
        return result
    }
}
