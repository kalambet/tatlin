# Tatlin model evaluation plan

**Milestone 1 approved · 8 December 2026 · application baseline `1449bd3`**

The first milestone answers two independent questions on the M5 Pro with 64 GB. Does Core ML Parakeet supply usable word timing that improves speaker attribution over Tatlin’s MLX path? Does 8-bit Qwen3.8-27B produce more faithful, usable meeting notes than the current 8-bit Qwen3-30B-A3B-Instruct-2507 at an acceptable local cost? The deliverable is a short decision report for each workload. Production adoption requires separate evidence and review. [December research](research.md) · [Project architecture and ADRs](docs/history/2026-09-09-project-plan.md)

## Milestone 1 — two small comparisons

**Inputs.** Use three or four short, local excerpts of roughly 30–90 seconds each. Across the set include Russian, German, English, a code switch, a speaker change within a sentence, overlapping speech and a quiet interval. One excerpt can cover several conditions. Start with in-person audio so the owner-mic override does not obscure timing differences. Have a human correct the text, identify speakers, mark scored intervals and time a small set of words around the change, overlap and ordinary speech. Mark ambiguous words explicitly. For notes, use one human-corrected, speaker-attributed transcript that fits Tatlin’s single-pass prompt. Mark its decisions, action items, owners and evidence for any speaker names before generating notes. The two comparisons can use different meetings.

**Run conditions.** Hash fixtures, references and fixed inputs. Record hardware, OS, compiler, dependency pins, model revision, actual model asset hashes, quantization, settings and channel mode. Use local model directories and one fresh scratch output directory per run. Keep recordings, transcripts, prompts and raw completions private. Run one model at a time, releasing it before the next load. Separate load and inference times, record peak process footprint and flag missing measurements. Measure Core ML first compilation separately from a cached load.

### A. MLX and Core ML Parakeet timing

| Run | What to produce | What it answers |
|---|---|---|
| A1 · current MLX | Current MLX Parakeet TDT 0.6B v3 transcript with one timed span per sentence | What users get from Tatlin today |
| A2 · standard Core ML v3 | One FluidAudio 0.15.4 decode of the same audio, raw token timings, reconstructed words and assigned speakers | Practical effect of changing backend, conversion and timing together |
| A3 · timing control | Replay A2 from disk with its words grouped into sentence spans, then repeat speaker assignment | Effect of timing granularity with exactly the same recognition output |

- [x] Use the current `ParakeetEngine` for A1. For A2 explicitly select FluidAudio’s standard v3 assets, a fresh decoder state per clip and the offline `AsrManager` path that returns `ASRResult`. Record the effective language hints and timing settings. Save the original text from both decoders.
- [x] Assemble words from `tokenTimings` using leading spaces as boundaries, appending continuation pieces and preserving punctuation. Use lexical token bounds. Check reconstructed text against the decode and validate finite, ordered, in-clip spans. Record missing timings or mismatches per word/clip. Keep transcription eligible for word error rate (WER) even where timing fails.
- [x] For A3, freeze sentence grouping using a documented punctuation rule with an end-of-clip boundary. Each group spans its first to last timed word. Apply Tatlin’s one-span-per-sentence assignment, then give its label to the constituent words for scoring. Preserve identical text and word IDs in A2/A3. A1 and A3 supply sentence-level attribution only.
- [ ] Compute offline FluidAudio VBx turns once per clip. Freeze the turns and a human-checked mapping of diarizer labels to reference speakers for all three runs. Pass identical inputs to `WordAligner.align` with empty owner intervals. Keep scorer input turns separate from the human reference.
- [ ] Report per-clip WER counts on the two decodes, using a fixed Unicode-whitespace policy and retaining RU/DE spelling distinctions. For silence report insertions. For A2 report valid timed words / eligible words and median absolute onset/end error against hand-timed matching words, with counts. For A1/A2/A3 report wrong-speaker counts over matched words, especially at changes and overlap. Compare A1/A2 on the common matched reference IDs and list exclusions, deletions and insertions separately. Compare A2/A3 on identical words. Include illustrative errors and the runtime/footprint cost.

Proposed evaluation adapter excerpt using the pinned FluidAudio interface. The assembly and validation helper is future evaluation code.

```swift
let result = try await manager.transcribe(audioURL, decoderState: &state, language: nil)
let words = try assembleTimedWords(result.tokenTimings ?? [], decodedText: result.text)
```

**Readout.** Advance Core ML to a larger timing trial if spans reconcile to the audio and A2 fixes identifiable wrong-speaker assignments versus A3 without material transcription or resource regressions versus A1. If A2/A3 agree, inspect whether the clips contain a resolvable change and whether the frozen diarizer missed it. Report that limitation before investing in an MLX patch.

### B. Current summarizer and Qwen3.8-27B

| Run | Checkpoint | Input |
|---|---|---|
| B1 · baseline | `lmstudio-community/Qwen3-30B-A3B-Instruct-2507-MLX-8bit` | Corrected transcript, fixed roster, language and prior context |
| B2 · candidate | `mlx-community/Qwen3.8-27B-8bit` | Same frozen input and Tatlin task messages |

- [x] Capture B1 on Tatlin’s current runtime. Render the single-pass body and use `SummaryPrompt.map`, the current message ordering, a fixed output language, temperature 0.3, top-p 0.9 and 3,000 output tokens. Save the messages and resolved settings. Apply the same parser, validator and one-repair policy to both models. Save initial and repaired answers and validation errors.
- [x] Preflight B2 from local weights on the pinned text runtime. Check loading, tokenizer, chat template, EOS, a complete visible answer and Qwen3.8’s explicit `enable_thinking=false` setting. If a newer loader is needed, use a separate **text-only** Swift package pinned to mlx-swift-lm 3.33.0 and compatible MLX. Replay the frozen messages for **both** checkpoints there, with the same generation policy. Compare the current checkpoint across runtimes and compare model quality within the same runtime. If a common working runtime cannot be established, report compatibility separately and leave the model comparison inconclusive.
- [x] Generate three paired repetitions per checkpoint on the one transcript. Log template/stop settings, raw answers, repairs, truncation or unknown stop status, elapsed time and peak footprint. Blind model identities and shuffle output order for human review.
- [ ] Count supported, omitted and invented decisions/actions, incorrect or invented owners and unsupported speaker-name proposals. Check requested language, negations, and whether the result parses. Link each discrepancy to the corrected transcript. Record variability across repetitions. For a state-update spot check where a reference exists, give both models the same human-approved notes and prior state, with the same 1,500-token budget. Keep this score separate from notes quality.

**Readout.** Recommend a larger summary trial only if review shows a concrete quality or cost advantage, with unsupported claims, invalid notes, latency and memory visible alongside it. If repetition changes the preference or the fixture cannot distinguish the models, record that and identify the next discriminating example. One meeting cannot qualify a new default.

### Proposed files and completion

| Proposed location after approval | Responsibility |
|---|---|
| `eval/pilot/` | Small isolated Swift driver, pinned package resolution, fixture manifest example, replay/scoring instructions. Keep a second text-only package here only if the baseline runtime fails the candidate preflight. |
| `Sources/TatlinML/ParakeetEngine.swift`, `Sources/TatlinKit/Alignment/WordAligner.swift` | Reuse the production MLX baseline and speaker assignment. Keep the Core ML adapter and the coarse replay in the pilot. |
| `Sources/TatlinKit/Summarization/{SummaryPrompt,NotesParser}.swift`, `Sources/TatlinML/QwenSummarizer.swift`, `Sources/TatlinKit/Pipeline/BatchPipeline.swift` | Reuse prompt/validation behavior and capture baseline messages. The isolated candidate driver records the actual checkpoint identity and template options. |
| `eval/results.md` | De-identified tables, run IDs, counts, exclusions, resource observations, representative errors and a separate keep/advance/inconclusive decision for each workload. |

- [ ] Before inference, verify fixture/model identity and build the isolated driver with Xcode and Metal resources. Check token assembly, sentence replay and metric denominators on a hand-worked two-speaker example. Check the baseline prompt and repair behavior against the app path.
- [x] Verify A2/A3 text and turn hashes match, and B1/B2 initial task messages and reference hashes match. Keep a private run manifest for every attempt, including failures. Score only paired, eligible inputs. Missing references or failed loads remain open with the reason recorded.
- [x] Deliver the two readouts with denominators and evidence. Record which experiment, if any, warrants expansion. The pilot requires neither a shared runtime migration nor a generalized CLI evaluation framework.

## Execution evidence

See [the two pilot readouts](eval/results.md) for run IDs, counts, exclusions and pending human checks. Four paired speech excerpts, a separate silence control and six notes generations have run. A2/A3 preserved the same lexical sequence and replayed the same frozen VBx file in all four excerpts. The baseline and candidate used identical initial messages and reference hashes. The release executable, hand-worked assembly/replay checks and metric checks passed. The added token-assembly regression check ran after the initial speech decode. Blinded AI notes scoring is recorded. The blinded human notes review, hand-timed anchors and confirmation of the speaker mappings remain open. No user session or state-update reference was available.

## Larger Parakeet comparison · 9 December 2026

The user selected the current summarizer and authorized a larger speech trial. Reuse the pinned MLX and standard Core ML workers, identical mono audio and one frozen VBx output per excerpt. Compare native word timing with the existing coarse replay.

- [x] Run both decoders on four bilingual remote calls. Preserve the participant clock, hash excerpts and keep the raw data in private scratch.
- [x] Include original speaker changes, likely overlapping speech from independent speaker tracks, and an English–Spanish conversational control with human-marked overlapping turns. Record how each interval was selected.
- [x] Report lexical counts on eligible whole-segment windows and keep incomplete references out of WER. Record cross-language and overlap coverage and the limits of each denominator in [the trial results](eval/results.md).
- [ ] Review the acoustic cues on the isolated tracks, transcribe simultaneous speech separately by speaker, and check the speaker mapping. Compare A2/A3 on the same matched words with counts at switches and during overlap. Report missed words separately. A total-order WER cannot establish speaker accuracy during overlap.
- [ ] Add a continuous German–English original-floor excerpt and, when available, a representative RU/DE/EN workplace meeting. Confirm which speakers actually switch languages and mark ambiguous words. Extend the decision to product deployment only after reviewing target-language transcription, speaker attribution and runtime.

## Follow-up milestones, conditional on the pilot

| Trigger | Next work and acceptance |
|---|---|
| Word timing helps | Test the preferred path on more labeled excerpts and dual-channel meetings. Preserve owner/system overlap, verify offset continuity across chunk seams and cover a full two-hour session. Consider exposing MLX typed tokens only if an MLX-specific comparison or deployment advantage warrants maintaining a patch. |
| Recognition errors dominate | Compare Qwen3-ASR-1.7B plus Qwen3-ForcedAligner-0.6B with the best Parakeet result. Verify tagged audio/MLX/toolchain compatibility in isolation, aligner frontend parity, bounded windows, global offsets, surface-word reconciliation and truncation. Track WER independently of alignment eligibility. |
| Compute cost limits speech processing | Test FluidAudio Parakeet Ultra int8 separately with the standard Core ML v3 control. Recheck diarization if the package changes. |
| Notes show a promising difference | Expand the blinded comparison to held-out multilingual meetings, long map/reduce transcripts, applied identities and a chronological three-meeting series. Measure state drift and lost actions. Consider Qwen3.6-35B-A3B as a sparse speed comparator if dense-model latency matters. |
| Results justify a shared evaluation tool or application change | Add isolated runner/provisioning, pooled and per-recording metrics, overlap-aware DER with global one-to-one mapping, regression tests and full app/CLI builds on the proposed dependency graph. Re-run the current models on that graph before proposing a default change. |

Silero VAD and enrollment-threshold tuning address different failure modes. Revisit them if labeled cases implicate speech detection or identity matching. Qwen4 and Nemotron remain on the watch list with the runtime constraints documented in [research.md](research.md).

## Approval

The user explicitly approved Milestone 1 on 8 December 2026. Checked items require recorded pilot evidence. Larger trials and production promotion are separate decisions.
