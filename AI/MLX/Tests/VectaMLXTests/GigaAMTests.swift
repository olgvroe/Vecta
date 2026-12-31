import XCTest
import MLX
@testable import VectaMLX

/// Model-free GigaAM checks: word grouping, window policy and a tiny synthetic
/// Conformer + RNN-T / CTC checkpoint run end to end. No real weights are used.
final class GigaAMTests: XCTestCase {
    func testSentencePieceWordsKeepPunctuationAndTiming() {
        let vocabulary = ["<unk>", "▁при", "вет", ",", "▁мир", ".", "<0xD0>", "<0x96>", "▁"]
        let tokens = [(1, 2), (2, 3), (3, 4), (4, 10), (5, 12), (8, 13), (6, 15), (7, 16)]
        let words = GigaAMModel.words(tokens: tokens, vocabulary: vocabulary, sentencePiece: true, controlTokens: [], frameSeconds: 0.04)
        XCTAssertEqual(words.map(\.text), [" привет,", " мир.", " Ж"])
        XCTAssertEqual(words[0].start, 0.08, accuracy: 1e-9)
        XCTAssertEqual(words[0].end, 0.2, accuracy: 1e-9)
        XCTAssertEqual(words[1].start, 0.4, accuracy: 1e-9)
        XCTAssertEqual(words[2].end, 0.68, accuracy: 1e-9)
    }

    func testCharacterVocabularyAndControlTokens() {
        let vocabulary = [" ", "а", "б"]
        let words = GigaAMModel.words(tokens: [(1, 0), (2, 1), (0, 2), (2, 3), (1, 9)], vocabulary: vocabulary, sentencePiece: false, controlTokens: [], frameSeconds: 0.1)
        XCTAssertEqual(words.map(\.text), [" аб", " ба"])
        XCTAssertEqual(GigaAMModel.words(tokens: [(0, 0)], vocabulary: ["<s>", "▁a"], sentencePiece: true, controlTokens: [0], frameSeconds: 0.04).map(\.text), [])
    }

    func testWindowsMatchTheSpeechWorkerPolicy() throws {
        let windows = try GigaAMSpeech.windows(duration: 45, chunk: 20, overlap: 2)
        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows[0].start, 0); XCTAssertEqual(windows[0].end, 22)
        XCTAssertEqual(windows[1].coreStart, 20); XCTAssertEqual(windows[1].start, 18)
        XCTAssertEqual(windows[2].coreEnd, 45); XCTAssertEqual(windows[2].end, 45)
        XCTAssertThrowsError(try GigaAMSpeech.windows(duration: 45, chunk: 10, overlap: 2))
    }

    // MARK: Synthetic checkpoint

    private var seed: UInt64 = 0x9E3779B97F4A7C15
    private func values(_ count: Int, scale: Float = 0.2) -> [Float] {
        (0..<count).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float(seed >> 40) / Float(1 << 24) - 0.5) * 2 * scale
        }
    }
    private func array(_ shape: [Int], scale: Float = 0.2) -> MLXArray {
        MLXArray(values(shape.reduce(1, *), scale: scale), shape).asType(.float16)
    }

    private func writeSyntheticModel(head: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-synthetic-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let d = 8, features = 4, kernel = 5, vocabulary = ["▁a", "b", "."], classes = 4, pred = 6, joint = 5
        var weights: [String: MLXArray] = [
            "mel_filterbank": MLXArray(values(161 * features, scale: 1).map { abs($0) }, [161, features]),
            "stft_window": MLXArray((0..<320).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / 320) }),
            "encoder.pre_encode.conv.0.weight": array([d, kernel, features]), "encoder.pre_encode.conv.0.bias": array([d]),
            "encoder.pre_encode.conv.2.weight": array([d, kernel, d]), "encoder.pre_encode.conv.2.bias": array([d]),
        ]
        let p = "encoder.layers.0."
        for norm in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2", "norm_out", "conv.batch_norm"] {
            weights[p + norm + ".weight"] = MLXArray([Float](repeating: 1, count: d)).asType(.float16)
            weights[p + norm + ".bias"] = array([d])
        }
        for ff in ["feed_forward1", "feed_forward2"] {
            weights[p + ff + ".linear1.weight"] = array([4 * d, d]); weights[p + ff + ".linear1.bias"] = array([4 * d])
            weights[p + ff + ".linear2.weight"] = array([d, 4 * d]); weights[p + ff + ".linear2.bias"] = array([d])
        }
        for projection in ["linear_q", "linear_k", "linear_v", "linear_out"] {
            weights[p + "self_attn." + projection + ".weight"] = array([d, d]); weights[p + "self_attn." + projection + ".bias"] = array([d])
        }
        weights[p + "conv.pointwise_conv1.weight"] = array([2 * d, 1, d]); weights[p + "conv.pointwise_conv1.bias"] = array([2 * d])
        weights[p + "conv.depthwise_conv.weight"] = array([d, kernel, 1]); weights[p + "conv.depthwise_conv.bias"] = array([d])
        weights[p + "conv.pointwise_conv2.weight"] = array([d, 1, d]); weights[p + "conv.pointwise_conv2.bias"] = array([d])
        var configuration: [String: Any] = [
            "model_type": "gigaam", "sample_rate": 16000,
            "preprocessor": ["sample_rate": 16000, "features": features, "win_length": 320, "hop_length": 160, "n_fft": 320, "center": false],
            "encoder": ["feat_in": features, "n_layers": 1, "d_model": d, "subsampling": "conv1d", "subs_kernel_size": kernel, "subsampling_factor": 4,
                        "ff_expansion_factor": 4, "self_attention_model": "rotary", "pos_emb_max_len": 5000, "n_heads": 2, "conv_kernel_size": kernel, "conv_norm_type": "layer_norm"],
            "head_type": head, "vocabulary": vocabulary, "tokenizer_type": "sentencepiece", "tokenizer_control_token_ids": [Int](),
        ]
        if head == "rnnt" {
            configuration["head"] = ["decoder": ["pred_hidden": pred, "pred_rnn_layers": 1, "num_classes": classes],
                                     "joint": ["enc_hidden": d, "pred_hidden": pred, "joint_hidden": joint, "num_classes": classes]]
            weights["head.decoder.embed.weight"] = array([classes, pred])
            weights["head.decoder.lstm.Wx"] = array([4 * pred, pred]); weights["head.decoder.lstm.Wh"] = array([4 * pred, pred])
            weights["head.decoder.lstm.bias"] = array([4 * pred])
            weights["head.joint.enc.weight"] = array([joint, d]); weights["head.joint.enc.bias"] = array([joint])
            weights["head.joint.pred.weight"] = array([joint, pred]); weights["head.joint.pred.bias"] = array([joint])
            weights["head.joint.joint_net_linear.weight"] = array([classes, joint], scale: 2); weights["head.joint.joint_net_linear.bias"] = array([classes])
        } else {
            configuration["head"] = ["feat_in": d, "num_classes": classes]
            weights["head.decoder_layers.0.weight"] = array([classes, 1, d], scale: 2); weights["head.decoder_layers.0.bias"] = array([classes])
        }
        try save(arrays: weights, url: directory.appendingPathComponent("model.safetensors"))
        try JSONSerialization.data(withJSONObject: configuration).write(to: directory.appendingPathComponent("config.json"))
        return directory
    }

    private func checkSyntheticRun(head: String) throws {
        let directory = try writeSyntheticModel(head: head)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try GigaAMModel(directory: directory)
        let samples = values(16000 * 3, scale: 0.3)
        let features = try model.features(samples)
        XCTAssertEqual(features.shape, [1, 1 + (samples.count - 320) / 160, 4])
        let encoded = try model.encode(features)
        XCTAssertEqual(encoded.shape, [75, 8])
        XCTAssertTrue(encoded.asArray(Float.self).allSatisfy(\.isFinite))
        let words = try model.transcribe(samples)
        for word in words {
            XCTAssertTrue(word.text.hasPrefix(" "))
            XCTAssertTrue(word.start >= 0 && word.end >= word.start && word.end <= 3)
        }
    }

    func testSyntheticRNNTCheckpointRunsEndToEnd() throws { try checkSyntheticRun(head: "rnnt") }
    func testSyntheticCTCCheckpointRunsEndToEnd() throws { try checkSyntheticRun(head: "ctc") }

    private func encodeSentencePieceModel(_ pieces: [(String, UInt64)]) -> Data {
        func varint(_ value: UInt64) -> Data {
            var v = value, out = Data()
            while true {
                var b = UInt8(v & 0x7F); v >>= 7
                if v != 0 { b |= 0x80 }
                out.append(b)
                if v == 0 { break }
            }
            return out
        }
        var model = Data()
        for (piece, kind) in pieces {
            var msg = Data()
            let utf8 = Data(piece.utf8)
            msg.append(0x0A); msg.append(varint(UInt64(utf8.count))); msg.append(utf8) // field 1: piece
            msg.append(0x15); msg.append(contentsOf: [0, 0, 0, 0])                     // field 2: score (float32)
            msg.append(0x18); msg.append(varint(kind))                                  // field 3: type
            model.append(0x0A); model.append(varint(UInt64(msg.count))); model.append(msg)
        }
        return model
    }

    func testSentencePieceProtobufParserExtractsPiecesAndControlTokens() throws {
        let data = encodeSentencePieceModel([("<unk>", 2), ("<s>", 3), ("▁при", 1), ("вет", 1), ("▁AI", 1)])
        let parsed = try SentencePieceModel.parse(data)
        XCTAssertEqual(parsed.pieces, ["<unk>", "<s>", "▁при", "вет", "▁AI"])
        XCTAssertEqual(parsed.controlTokens, [1])
    }

    func testSyntheticZapformerV4RNNTCheckpointRunsEndToEnd() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-v4-synthetic-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let features = 16, c1 = 2, c2 = 4, c3 = 4
        let freqOut = ((features - 1) / 2 - 1) / 2 // 3
        let d0 = 8, d1 = 12, pred = 6, joint = 5
        let pieces: [(String, UInt64)] = [("<unk>", 2), ("▁при", 1), ("вет", 1), (".", 1)]
        let classes = pieces.count + 1

        var w: [String: MLXArray] = [
            "encoder.encoder_embed.conv1.weight": array([c1, 3, 3, 1]), "encoder.encoder_embed.conv1.bias": array([c1]),
            "encoder.encoder_embed.conv2.weight": array([c2, 3, 3, c1]), "encoder.encoder_embed.conv2.bias": array([c2]),
            "encoder.encoder_embed.conv3.weight": array([c3, 3, 3, c2]), "encoder.encoder_embed.conv3.bias": array([c3]),
            "encoder.encoder_embed.convnext.depthwise_conv.weight": array([c3, 3, 3, 1]), "encoder.encoder_embed.convnext.depthwise_conv.bias": array([c3]),
            "encoder.encoder_embed.convnext.pointwise_conv1.weight": array([c3 * 3, 1, 1, c3]), "encoder.encoder_embed.convnext.pointwise_conv1.bias": array([c3 * 3]),
            "encoder.encoder_embed.convnext.pointwise_conv2.weight": array([c3, 1, 1, c3 * 3]), "encoder.encoder_embed.convnext.pointwise_conv2.bias": array([c3]),
            "encoder.encoder_embed.out.weight": array([d0, c3 * freqOut]), "encoder.encoder_embed.out.bias": array([d0]),
            "encoder.out_norm.scale": MLXArray(Float(0.2)).asType(.float16),
            "encoder.out_norm.eps": MLXArray(Float(0.1)).asType(.float16),
        ]

        let stageSpecs: [(Int, Int, Int, Int, Int, Int, Int)] = [
            (1, d0, 1, 2, 4, 4, 5),
            (2, d1, 1, 2, 4, 4, 0),
            (1, d0, 1, 2, 4, 4, 5),
        ]
        for (si, spec) in stageSpecs.enumerated() {
            let (ds, dim, nLayers, heads, qd, vd, kernel) = spec
            let sp = "encoder.encoders.\(si)."
            w[sp + "proj.weight"] = array([dim, d0 * ds])
            w[sp + "residual_scales"] = array([nLayers + 1])
            w[sp + "input_scale"] = MLXArray([Float(1.0)]).asType(.float16)
            for l in 0..<nLayers {
                let lp = sp + "layers.\(l)."
                w[lp + "feed_forward1.in_proj.weight"] = array([dim * 2, dim]); w[lp + "feed_forward1.in_proj.bias"] = array([dim * 2])
                w[lp + "feed_forward1.out_proj.weight"] = array([dim, dim * 2]); w[lp + "feed_forward1.out_proj.bias"] = array([dim])
                w[lp + "self_attn.in_norm.weight"] = MLXArray([Float](repeating: 1, count: dim)).asType(.float16)
                w[lp + "self_attn.qk_in_proj.weight"] = array([2 * heads * qd, dim]); w[lp + "self_attn.qk_in_proj.bias"] = array([2 * heads * qd])
                w[lp + "self_attn.vg_in_proj.weight"] = array([3 * heads * vd, dim]); w[lp + "self_attn.vg_in_proj.bias"] = array([3 * heads * vd])
                w[lp + "self_attn.out_proj.weight"] = array([dim, heads * vd]); w[lp + "self_attn.out_proj.bias"] = array([dim])
                w[lp + "norm.weight"] = MLXArray([Float](repeating: 1, count: dim)).asType(.float16)
                if kernel > 0 {
                    w[lp + "conv_module.in_proj.weight"] = array([2 * dim, dim]); w[lp + "conv_module.in_proj.bias"] = array([2 * dim])
                    w[lp + "conv_module.depthwise_conv.weight"] = array([dim, kernel, 1]); w[lp + "conv_module.depthwise_conv.bias"] = array([dim])
                    w[lp + "conv_module.weighted_mean_weights"] = array([dim])
                    w[lp + "conv_module.out_proj.weight"] = array([dim, dim]); w[lp + "conv_module.out_proj.bias"] = array([dim])
                    w[lp + "feed_forward2.in_proj.weight"] = array([dim * 2, dim]); w[lp + "feed_forward2.in_proj.bias"] = array([dim * 2])
                    w[lp + "feed_forward2.out_proj.weight"] = array([dim, dim * 2]); w[lp + "feed_forward2.out_proj.bias"] = array([dim])
                }
            }
        }

        // RNN-T decoder & joint in FP32 matching aystream/GigaAM-v4-e2e-rnnt-mlx
        w["decoder.embed.weight"] = array([classes, pred]).asType(.float32)
        w["decoder.lstm.Wx"] = array([4 * pred, pred]).asType(.float32)
        w["decoder.lstm.Wh"] = array([4 * pred, pred]).asType(.float32)
        w["decoder.lstm.bias"] = array([4 * pred]).asType(.float32)
        w["joint.enc_proj.weight"] = array([joint, d0]).asType(.float32); w["joint.enc_proj.bias"] = array([joint]).asType(.float32)
        w["joint.pred_proj.weight"] = array([joint, pred]).asType(.float32); w["joint.pred_proj.bias"] = array([joint]).asType(.float32)
        w["joint.out.weight"] = array([classes, joint], scale: 2).asType(.float32); w["joint.out.bias"] = array([classes]).asType(.float32)

        let config: [String: Any] = [
            "model_type": "gigaam_mlx", "version": "v4", "architecture": "zapformer",
            "preprocessor": ["sample_rate": 16000, "n_mels": features, "hop_length": 160, "win_length": 320, "n_fft": 320, "center": false],
            "encoder": [
                "in_channels": features, "frontend_channels": "\(c1),\(c2),\(c3)",
                "downsampling_factor": "1,2,1", "encoder_dim": "\(d0),\(d1),\(d0)",
                "num_encoder_layers": "1,1,1", "num_heads": "2,2,2",
                "query_head_dim": "4,4,4", "value_head_dim": "4,4,4",
                "feedforward_multiple": "2,2,2", "conv_params": "5,0,5", "activation": "SiLU",
            ],
            "head": ["type": "rnnt", "mode": "e2e", "num_classes": classes, "pred_hidden": pred, "joint_hidden": joint],
            "tokenizer": "tokenizer.model",
        ]
        try save(arrays: w, url: directory.appendingPathComponent("weights.safetensors"))
        try JSONSerialization.data(withJSONObject: config).write(to: directory.appendingPathComponent("config.json"))
        try encodeSentencePieceModel(pieces).write(to: directory.appendingPathComponent("tokenizer.model"))

        let model = try GigaAMModel(directory: directory)
        XCTAssertEqual(model.configuration.architecture, .zapformer)
        // Test odd output frame count (1.5s -> 149 mel frames -> 38 subsampled frames) and odd subsampled count (~1.53s -> 152 mel -> 38, 1.49s -> 148 mel -> 37!)
        for sampleCount in [16000 * 2, 16000 + 7840] {
            let samples = values(sampleCount, scale: 0.3)
            let feats = try model.features(samples)
            let encoded = try model.encode(feats)
            XCTAssertEqual(encoded.dim(1), d0)
            XCTAssertTrue(encoded.asType(.float32).asArray(Float.self).allSatisfy(\.isFinite))
            let words = try model.transcribe(samples)
            let duration = Double(sampleCount) / 16000.0
            for word in words {
                XCTAssertTrue(word.text.hasPrefix(" "))
                XCTAssertTrue(word.start >= 0 && word.end >= word.start && word.end <= duration + 1e-6)
            }
        }
    }

    func testMismatchedCheckpointIsRejected() throws {
        let directory = try writeSyntheticModel(head: "ctc")
        defer { try? FileManager.default.removeItem(at: directory) }
        var configuration = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as! [String: Any]
        configuration["vocabulary"] = ["▁a"]
        try JSONSerialization.data(withJSONObject: configuration).write(to: directory.appendingPathComponent("config.json"))
        XCTAssertThrowsError(try GigaAMModel(directory: directory))
    }
}
