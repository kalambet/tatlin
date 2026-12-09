import Foundation

/// Describes a single downloadable file within a model bundle.
public struct ModelFile: Codable, Sendable {
    /// Full HTTPS URL for the file (may be a Hugging Face resolve URL).
    public let urlString: String
    /// Hex-encoded lowercase SHA-256 of the file as downloaded.
    /// `nil` = not yet recorded; verification is skipped when nil.
    public let sha256: String?
    /// Byte count of the file on disk (used for download progress estimation).
    public let sizeBytes: Int64?
    /// Path relative to the model's local directory where the file is stored.
    public let relativePath: String

    public init(
        urlString: String,
        sha256: String? = nil,
        sizeBytes: Int64? = nil,
        relativePath: String
    ) {
        self.urlString = urlString
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.relativePath = relativePath
    }
}

/// Broad stage a model belongs to — drives the `models/{asr,diarization,llm}/` layout.
public enum ModelKind: String, Codable, Sendable {
    case asr
    case diarization
    case llm
}

/// Everything needed to download, verify, and reference one model bundle.
public struct ModelSpec: Codable, Sendable {
    /// Stable short key used as the directory name, e.g. "parakeet-tdt-0.6b-v3".
    public let key: String
    /// Human-readable name shown in the UI / CLI, including HF repo id.
    public let displayName: String
    public let kind: ModelKind
    public let files: [ModelFile]
    /// SPDX license identifier, e.g. "Apache-2.0".
    public let license: String

    public init(
        key: String,
        displayName: String,
        kind: ModelKind,
        files: [ModelFile],
        license: String
    ) {
        self.key = key
        self.displayName = displayName
        self.kind = kind
        self.files = files
        self.license = license
    }
}

/// Immutable upstream snapshots for the Tatlin-managed assets.
public enum ModelManifest {
    public static let parakeet = "parakeet-tdt-0.6b-v3"
    public static let diarizer = "speaker-diarization-coreml"
    public static let summarizer = "qwen3-30b-a3b-instruct-2507-mlx-8bit"
    public static let requiredKeys: Set<String> = [parakeet, diarizer, summarizer]

    public static func isReady(installedKeys: Set<String>) -> Bool {
        requiredKeys.isSubset(of: installedKeys)
    }

    private static func pinned(key: String, kind: ModelKind, repository: String, revision: String,
                               license: String, files: [(String, Int64, String)]) -> ModelSpec {
        let base = "https://huggingface.co/\(repository)/resolve/\(revision)"
        return ModelSpec(key: key, displayName: repository, kind: kind, files: files.map { name, bytes, digest in
            ModelFile(urlString: "\(base)/\(name)", sha256: digest, sizeBytes: bytes, relativePath: name)
        }, license: license)
    }

    public static let `default`: [ModelSpec] = [
        pinned(key: "parakeet-tdt-0.6b-v3", kind: .asr,
               repository: "mlx-community/parakeet-tdt-0.6b-v3",
               revision: "ed2b7e8c15f9aaa0b5772e2efb986255eaef7e15", license: "CC-BY-4.0", files: [
                ("config.json", 244_093,
                 "f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c"),
                ("model.safetensors", 2_508_288_736,
                 "05e01c7f396c298cf7d23f61da7b504adeab698f0aaeafd9c82d198625464592"),
                ("tokenizer.model", 360_916,
                 "eacec2b0a77f336d4a2ca4a25a7047575d3c2b74de47e997f4c205126ed3135e")
               ]),
        pinned(key: "voxtral-mini-4b-realtime-2602", kind: .asr,
               repository: "mlx-community/Voxtral-Mini-4B-Realtime-2602-fp16",
               revision: "9977a0f5c0fce8472083af92957497118adc412b", license: "Apache-2.0", files: [
                ("config.json", 1_118,
                 "18260cecbb7088b66dda6fc0843964738e41268a86dd12d8bc2ac3fa474be230"),
                ("model.safetensors", 8_870_608_794,
                 "36d4ea445ef8787434c82cdc26dfdaf374890da6ae8d30d9fd1eec81719abf37"),
                ("tekken.json", 14_910_348,
                 "8434af1d39eba99f0ef46cf1450bf1a63fa941a26933a1ef5dbbf4adf0d00e44")
               ]),
        pinned(key: "speaker-diarization-coreml", kind: .diarization,
               repository: "FluidInference/speaker-diarization-coreml",
               revision: "7eab74f3463c736418d0eb10296261ae581146c9", license: "CC-BY-4.0", files: [
                ("Embedding.mlmodelc/analytics/coremldata.bin", 243,
                 "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"),
                ("Embedding.mlmodelc/coremldata.bin", 704,
                 "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004"),
                ("Embedding.mlmodelc/metadata.json", 2_818,
                 "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5"),
                ("Embedding.mlmodelc/model.mil", 78_432,
                 "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3"),
                ("Embedding.mlmodelc/weights/weight.bin", 13_412_288,
                 "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b"),
                ("FBank.mlmodelc/analytics/coremldata.bin", 243,
                 "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a"),
                ("FBank.mlmodelc/coremldata.bin", 853,
                 "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759"),
                ("FBank.mlmodelc/metadata.json", 3_409,
                 "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a"),
                ("FBank.mlmodelc/model.mil", 15_667,
                 "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed"),
                ("FBank.mlmodelc/weights/weight.bin", 1_776_896,
                 "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36"),
                ("PldaRho.mlmodelc/analytics/coremldata.bin", 243,
                 "8940ea6044dbcbefa22da8cc41e0b485e1fb5ed89aecaf37c6e0c483a97ddcd7"),
                ("PldaRho.mlmodelc/coremldata.bin", 763,
                 "4d9741477f721c79b09fcdfe455110c4b7d4272e2de3496bf1729d966d3ee418"),
                ("PldaRho.mlmodelc/metadata.json", 2_749,
                 "b314cf25a93e46b4076883a6f5a2f8848b73c3851bd9d36074d067f35a1c7945"),
                ("PldaRho.mlmodelc/model.mil", 7_613,
                 "83aee2e5310d19b5f202aea97d07a0e12102556d1b32ef3ed08b36f7f9725041"),
                ("PldaRho.mlmodelc/weights/weight.bin", 200_192,
                 "80f7d229202636d372428c90596f11a91545f07da77259f07153aaf225914a36"),
                ("Segmentation.mlmodelc/analytics/coremldata.bin", 243,
                 "64265f8e7ad41a5f68d630c15288c2499cca5892ad49e20096819cdeac004cdb"),
                ("Segmentation.mlmodelc/coremldata.bin", 812,
                 "ea51481b8bd3e496ad3cf16f066ddaa37f20e8772eaac76b3393c28de20e06bc"),
                ("Segmentation.mlmodelc/metadata.json", 3_410,
                 "88dbf0b07208fe142e1729c2b4c974ad3599fcb2ae5d5f18fce782b225384124"),
                ("Segmentation.mlmodelc/model.mil", 43_063,
                 "d37e4ce30b406a6b34f765f769b9baed3178cc0c2b2e299c641daa43a052dd3f"),
                ("Segmentation.mlmodelc/weights/weight.bin", 5_959_360,
                 "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2"),
                ("plda-parameters.json", 89_416,
                 "38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f")
               ]),
        pinned(key: "qwen3-30b-a3b-instruct-2507-mlx-8bit", kind: .llm,
               repository: "lmstudio-community/Qwen3-30B-A3B-Instruct-2507-MLX-8bit",
               revision: "e572d18c55cdb752a0760e0a9cfbb083a1cc4f22", license: "Apache-2.0", files: [
                ("added_tokens.json", 707,
                 "c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680"),
                ("chat_template.jinja", 4_040,
                 "40c21f34cf67d8c760ef72f8ad3ae5afad514299d4b06e91dd9a8d705af7b541"),
                ("config.json", 1_190,
                 "f4c33969e88a34a35781fddf92c331348f16dbb5b82c60b718cf17eeec57a6a2"),
                ("generation_config.json", 239,
                 "19d306dd769db12a9d710b44cf7f83b635efbe5166b84fb4358a08fb7d88bb53"),
                ("merges.txt", 1_671_853,
                 "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
                ("model-00001-of-00007.safetensors", 5_199_377_503,
                 "a7898f0a64df95bf02425fb1e5667f699c41bf66f1178447e5f9330f99899d46"),
                ("model-00002-of-00007.safetensors", 5_296_584_444,
                 "fdcf9e3d0bbeb75c4a4a55ff6eb38e5177e5fb41f27ff844edc99f1b76bdc329"),
                ("model-00003-of-00007.safetensors", 5_296_584_466,
                 "cf8d30fa8af58be1c7bddeca62ba9942178c12949f116b29ffa8994e37a4978d"),
                ("model-00004-of-00007.safetensors", 5_296_584_454,
                 "35a09dae9b3c0d59a84783f52f24223fdb28f3456444ebbaaaf2f4caa274c9ab"),
                ("model-00005-of-00007.safetensors", 5_296_584_354,
                 "101bfaed85712a4b12fca71228453d5f85e5d821e9ac0ce8dd8f4b2d067b7321"),
                ("model-00006-of-00007.safetensors", 5_296_584_402,
                 "8b82dbbba969d0b5f88af63eb92d64d8586d5d9b477da90c3953a9c203c8e9a5"),
                ("model-00007-of-00007.safetensors", 758_436_976,
                 "34d4f7960f2794c61922ae48f891ead41ec03b9b23d75990cf59e2844547e3c8"),
                ("model.safetensors.index.json", 119_598,
                 "b3025770273810c4d546267a4ba253d61a05bea76e74f7298f9451467656062d"),
                ("special_tokens_map.json", 613,
                 "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
                ("tokenizer.json", 11_422_654,
                 "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
                ("tokenizer_config.json", 9_626,
                 "4578f3e8d75353afb9e5ff19043d44169a06fc72f62626c3f623f0b056b08032"),
                ("vocab.json", 2_776_833,
                 "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910")
               ])
    ]
}
