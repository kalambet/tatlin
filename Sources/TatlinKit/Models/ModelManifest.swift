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
        ModelSpec(key: "speaker-diarization-coreml",
                  displayName: "FluidInference/speaker-diarization-coreml (pyannote community-1 lineage)",
                  kind: .diarization, files: [], license: "CC-BY-4.0"),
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
