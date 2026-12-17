import XCTest
import MLX
@testable import VectaMLX

final class ParakeetTests: XCTestCase {
    func testWordGroupingHandlesSentencePieceAndSpecialTokens() {
        let vocab = ["<unk>", "<|pnc|>", "\u{2581}Hello", ",", "\u{2581}world", "!"]
        let tokens: [(token: Int, frame: Int, duration: Int)] = [
            (1, 0, 0), (2, 1, 2), (3, 3, 1), (4, 5, 2), (5, 7, 1)
        ]
        let words = ParakeetModel.words(tokens: tokens, vocabulary: vocab, frameSeconds: 0.08)
        XCTAssertEqual(words.map(\.text), [" Hello,", " world!"])
        XCTAssertEqual(words[0].start, 0.08, accuracy: 1e-6)
        XCTAssertEqual(words[0].end, 0.32, accuracy: 1e-6)
        XCTAssertEqual(words[1].start, 0.40, accuracy: 1e-6)
        XCTAssertEqual(words[1].end, 0.64, accuracy: 1e-6)
    }

    func testSlaneyMelFilterbankShapeAndBounds() {
        let fb = ParakeetModel.slaneyMelFilterbank(sampleRate: 16000, nFFT: 512, nMels: 128)
        XCTAssertEqual(fb.shape, [257, 128])
        let values = fb.asArray(Float.self)
        XCTAssertTrue(values.allSatisfy { $0.isFinite && $0 >= 0 })
        XCTAssertTrue(values.contains { $0 > 0 })
    }

    func testSyntheticParakeetModelRunsForwardAndTDTDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-synthetic-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dModel = 16, heads = 2, headDim = 8, subCh = 4, predHidden = 8, jointHidden = 8, featIn = 16
        let vocab = ["<unk>", "\u{2581}hello", "\u{2581}world"]
        let config: [String: Any] = [
            "sample_rate": 16000,
            "model_defaults": ["tdt_durations": [0, 1, 2]],
            "preprocessor": [
                "sample_rate": 16000, "features": featIn, "window_size": 0.025,
                "window_stride": 0.01, "n_fft": 512, "normalize": "per_feature", "preemph": 0.97
            ],
            "encoder": [
                "feat_in": featIn, "n_layers": 1, "d_model": dModel, "n_heads": heads,
                "subsampling": "dw_striding", "subsampling_factor": 8,
                "subsampling_conv_channels": subCh, "conv_kernel_size": 3,
                "use_bias": false, "xscaling": false, "self_attention_model": "rel_pos"
            ],
            "decoder": [
                "vocab_size": vocab.count, "blank_as_pad": true,
                "prednet": ["pred_hidden": predHidden, "pred_rnn_layers": 2]
            ],
            "joint": [
                "num_classes": vocab.count, "num_extra_outputs": 3, "vocabulary": vocab,
                "jointnet": ["joint_hidden": jointHidden, "encoder_hidden": dModel, "pred_hidden": predHidden]
            ]
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: directory.appendingPathComponent("config.json"))

        var tensors: [String: MLXArray] = [:]
        func zeros(_ shape: [Int]) -> MLXArray { MLXArray.zeros(shape, dtype: .float32) }
        func ones(_ shape: [Int]) -> MLXArray { MLXArray.ones(shape, dtype: .float32) }

        tensors["encoder.pre_encode.conv.0.weight"] = zeros([subCh, 3, 3, 1])
        tensors["encoder.pre_encode.conv.0.bias"] = zeros([subCh])
        tensors["encoder.pre_encode.conv.2.weight"] = zeros([subCh, 3, 3, 1])
        tensors["encoder.pre_encode.conv.2.bias"] = zeros([subCh])
        tensors["encoder.pre_encode.conv.3.weight"] = zeros([subCh, 1, 1, subCh])
        tensors["encoder.pre_encode.conv.3.bias"] = zeros([subCh])
        tensors["encoder.pre_encode.conv.5.weight"] = zeros([subCh, 3, 3, 1])
        tensors["encoder.pre_encode.conv.5.bias"] = zeros([subCh])
        tensors["encoder.pre_encode.conv.6.weight"] = zeros([subCh, 1, 1, subCh])
        tensors["encoder.pre_encode.conv.6.bias"] = zeros([subCh])
        tensors["encoder.pre_encode.out.weight"] = zeros([dModel, subCh * (featIn / 8)])
        tensors["encoder.pre_encode.out.bias"] = zeros([dModel])

        let p = "encoder.layers.0."
        for n in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2", "norm_out"] {
            tensors[p + n + ".weight"] = ones([dModel])
            tensors[p + n + ".bias"] = zeros([dModel])
        }
        tensors[p + "feed_forward1.linear1.weight"] = zeros([dModel * 4, dModel])
        tensors[p + "feed_forward1.linear2.weight"] = zeros([dModel, dModel * 4])
        tensors[p + "feed_forward2.linear1.weight"] = zeros([dModel * 4, dModel])
        tensors[p + "feed_forward2.linear2.weight"] = zeros([dModel, dModel * 4])
        for name in ["linear_q", "linear_k", "linear_v", "linear_pos", "linear_out"] {
            tensors[p + "self_attn." + name + ".weight"] = zeros([dModel, dModel])
        }
        tensors[p + "self_attn.pos_bias_u"] = zeros([heads, headDim])
        tensors[p + "self_attn.pos_bias_v"] = zeros([heads, headDim])
        tensors[p + "conv.pointwise_conv1.weight"] = zeros([dModel * 2, 1, dModel])
        tensors[p + "conv.depthwise_conv.weight"] = zeros([dModel, 3, 1])
        tensors[p + "conv.batch_norm.weight"] = ones([dModel])
        tensors[p + "conv.batch_norm.bias"] = zeros([dModel])
        tensors[p + "conv.batch_norm.running_mean"] = zeros([dModel])
        tensors[p + "conv.batch_norm.running_var"] = ones([dModel])
        tensors[p + "conv.pointwise_conv2.weight"] = zeros([dModel, 1, dModel])

        tensors["decoder.prediction.embed.weight"] = zeros([vocab.count + 1, predHidden])
        for i in 0..<2 {
            tensors["decoder.prediction.dec_rnn.lstm.\(i).Wx"] = zeros([4 * predHidden, predHidden])
            tensors["decoder.prediction.dec_rnn.lstm.\(i).Wh"] = zeros([4 * predHidden, predHidden])
            tensors["decoder.prediction.dec_rnn.lstm.\(i).bias"] = zeros([4 * predHidden])
        }
        tensors["joint.enc.weight"] = zeros([jointHidden, dModel])
        tensors["joint.enc.bias"] = zeros([jointHidden])
        tensors["joint.pred.weight"] = zeros([jointHidden, predHidden])
        tensors["joint.pred.bias"] = zeros([jointHidden])
        // Bias token 1 ("▁hello") and duration index 2 (step=2) so synthetic forward emits words cleanly.
        var outBias = [Float](repeating: -2, count: vocab.count + 1 + 3)
        outBias[1] = 5.0
        outBias[vocab.count + 1 + 2] = 5.0
        tensors["joint.joint_net.2.weight"] = zeros([vocab.count + 1 + 3, jointHidden])
        tensors["joint.joint_net.2.bias"] = MLXArray(outBias)

        try save(arrays: tensors, url: directory.appendingPathComponent("model.safetensors"))
        let model = try ParakeetModel(directory: directory)
        let samples = (0..<16000).map { Float(sin(Double($0) * 0.05)) * 0.1 }
        let words = try model.transcribe(samples)
        XCTAssertFalse(words.isEmpty)
        XCTAssertEqual(words.first?.text, " hello")
    }
}
