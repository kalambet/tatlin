# Tatlin local model pilot

The isolated Swift executable uses the application’s exact ASR, diarizer, baseline summarizer and speaker-assignment paths. Keep all model files, clips, manifests and raw outputs under the private scratch directory. Git ignores `build/model-pilot/`. Use Python 3.11+, ffmpeg and the Xcode Metal toolchain on Apple silicon.

## Prepare

From the repository root, set `scratch="$PWD/build/model-pilot"`, create it with mode 700 and create its `inputs/` directory. Run `python3 eval/pilot/provision.py "$scratch/models"` to fetch the public snapshots in [models.json](models.json). The downloader verifies the Git blob or upstream LFS hash of every selected file, then writes a SHA-256 manifest. The two Qwen checkpoints together require about 62 GB on disk. FluidAudio uses its own folder names inside `models/fluid/`. The Swift executable enforces FluidAudio offline mode.

Inside `eval/pilot/`, build with:

```sh
xcodebuild -scheme TatlinPilot -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$scratch/derived" \
  -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO build
```

Xcode’s executable needs the Metal resource bundles beside it. The original run also used `-clonedSourcePackagesDirPath` pointing to the project’s existing Xcode checkout cache. The application package and its lockfiles are independent of this executable.

## Inputs

The development meeting is ES2002a from the [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/). Place the [manual annotation archive](https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip) in `inputs/ami.zip` and the [first room array channel](https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/ES2002a/audio/ES2002a.Array1-01.wav) in `inputs/ES2002a.wav`. AMI word times are forced alignments. Speakers, transcript and abstractive notes are human annotations. The meeting belongs to AMI’s training partition. [Annotation method](https://groups.inf.ed.ac.uk/ami/corpus/transcription.shtml)

For [Google FLEURS](https://huggingface.co/datasets/google/fleurs), save the dataset server’s `first-rows` response for each configuration `de_de` and `ru_ru` (dataset `google/fleurs`, split `validation`) as `inputs/fleurs-<config>.json`. Use the source snapshot `70bb2e84b976b7e960aa89f1c648e09c59f894dd`. The two four-utterance splices exercise mixed scripts across utterance boundaries. Their references support word error rate (WER). They have no speaker or within-sentence code-switch reference. Both corpora use CC BY 4.0. Inputs and human annotations stay local.

Run `python3 eval/pilot/fixtures.py "$scratch/inputs"`. It uses the two preselected AMI intervals (50–105 s and 675–735 s), assembles the full chronological attributed notes transcript, and stores the original human notes separately from the model input. The supplied first names come from introductions. For private clips, supply a mono 16 kHz WAV with a companion `<clip>.ref.json` array of lexical words (`text`, optional speaker ID and clip-relative start/end seconds). Use only fully annotated intervals. For notes, provide a JSON object with `transcript` (Tatlin-style speaker-prefixed lines), `roster` (names), `language`, and optional `priorContext`. Keep reference decisions/owners separately.

## Run and score

```sh
python3 -B eval/pilot/check.py "$scratch/derived/Build/Products/Release/TatlinPilot"
python3 eval/pilot/run.py speech "$scratch"
python3 eval/pilot/score.py "$scratch/runs/<speech-run>" "$scratch/inputs"
# Optional digital-silence control. VBx can report noSpeechDetected.
python3 eval/pilot/run.py speech "$scratch" --clips silence
python3 eval/pilot/run.py baseline "$scratch"
python3 eval/pilot/run.py candidate "$scratch"
python3 eval/pilot/blind.py "$scratch/runs/<baseline-run>" "$scratch/runs/<candidate-run>" "$scratch/packet"
```

Each run has a new ID. Each worker writes to a new directory and exits to release its models. The manifest includes checkpoint/file hashes, binary and lock identity, fixture hashes, settings, failures, elapsed time and Darwin’s reported process peak footprint. Core ML’s first observed load can include OS compilation and cache work. The SDK does not expose a pure compilation measurement here. The app’s baseline summary API hides the stop reason. The candidate uses the same generation policy and records its native completion info, including token limit stops.

A1 assigns MLX’s sentence labels to each lexical word. A2 groups Core ML token pieces into words, validates against the WAV’s frame duration, and applies Tatlin’s aligner. A3 uses the same Core ML words and one frozen VBx output, grouping words up to terminal punctuation and replaying each group as one span. The scorer uses Unicode whitespace, lowercasing and internal hyphens/apostrophes. Repeated-word alignments use a fixed diagonal-first tie break. Invalid clips keep their WER and lose timing eligibility. Without `--mappings`, the maximum-overlap speaker mapping is exploratory. For confirmation, pass a human-reviewed JSON mapping keyed by clip ID and VBx label. Empty reference intervals report insertion counts.

To score hand-timed anchors, pass `--anchors anchors.json`. Key it by clip ID and reference word ID, with each leaf containing numeric `start` and `end` seconds relative to the clip. Exclude ambiguous anchors. The scorer reports reference coverage and median onset/end errors on exact lexical matches.

For blinded notes review, give the reviewer only the `review/` folder. Its scorecard links to the numbered transcript, frozen reference and six anonymized answers. Score supported decisions and correctly owned actions out of three each, source-supported extra items separately, invented claims/owners, omissions, negations, unsupported identities, English output and parse failures. Keep the key separate until review. Compare identical initial prompt hashes across all six outputs.
