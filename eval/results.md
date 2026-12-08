# Tatlin model pilot · 8 December 2026

Hardware: Apple M5 Pro, 64 GiB unified memory, macOS 27.2.1, Xcode 27.2. App baseline: `1449bd3` plus icon-only changes. The pilot leaves app defaults intact. The tested checkpoints, public fixture sources and runner are documented in [the pilot directory](pilot/README.md).

## Parakeet timing

**Advance standard Core ML v3 for a larger transcription trial. The timing-only comparison is inconclusive.** Both backends processed the same four clips. Core ML produced usable lexical timing for all 405 decoded words. The frozen-turn control assigned the wrong speaker to the same 14 of 227 matched meeting words with either fine or coarse timing.

| Clip | Seconds | Reference words | MLX edits (S/D/I) | Core ML edits (S/D/I) | Core ML timed words |
|---|---:|---:|---|---|---:|
| AMI introductions | 55.0 | 119 | 22/31/1 | 8/7/2 | 114/114 |
| AMI discussion | 60.0 | 165 | 18/45/1 | 10/32/2 | 135/135 |
| FLEURS DE → RU | 47.4 | 79 | 27/18/1 | 4/3/0 | 76/76 |
| FLEURS RU → DE | 42.4 | 79 | 37/35/0 | 3/0/1 | 80/80 |
| **Pooled WER** | **204.9** | **442** | **236/442 (53.4%)** | **72/442 (16.3%)** | **405/405** |

S/D/I means substitutions/deletions/insertions. On the Russian-first splice the MLX app path frequently rendered Cyrillic speech in Latin characters. The two paths also normalize numbers differently. These are practical backend comparisons and include text processing, segmentation and language-hint behavior. A1 uses Tatlin’s normal language setting and A2 uses FluidAudio’s multilingual default. The two FLEURS clips join read utterances with silence. Natural intra-sentence language switching remains untested.

| Real-meeting readout | Introductions | Discussion |
|---|---:|---:|
| Wrong speaker, same matched words across A1 MLX / A2 Core ML words / A3 Core ML sentences | 1 / 0 / 0 of 66 | 13 / 0 / 0 of 92 |
| Wrong speaker, A2 / A3 on all Core ML matches | 13 / 13 of 104 | 1 / 1 of 123 |
| Wrong speaker at reference speaker changes, A2 / A3 | 4 / 4 of 8 | 1 / 1 of 17 |
| Wrong speaker during reference overlap, A2 / A3 | 2 / 2 of 6 | 1 / 1 of 27 |
| Median absolute onset / end discrepancy vs AMI alignment | 90 / 95 ms | 70 / 90 ms |

The VBx output supplied only two labels per excerpt. The introduction contains four known speakers. Short missing turns leave little scope for finer timestamps to improve assignment. A2 versus A3 changed one of 249 decoded meeting-word labels, outside the aligned matching subset. Across 284 meeting reference words, both decoders matched 158, only MLX matched 10, only Core ML matched 69, and neither matched 47. The common-word denominator is 158. Mapping uses recording-wide maximum overlap against AMI word intervals, pending human confirmation. AMI has human speaker transcripts, with **forced-aligned** word times. The boundary discrepancies are relative to that alignment. Hand-timed anchor accuracy remains open. [AMI transcription methodology](https://groups.inf.ed.ac.uk/ami/corpus/transcription.shtml)

MLX load took 0.15–0.16 s and inference 0.31–0.47 s per clip in the retained run. Core ML’s first observed load at the verified asset path took 11.53 s, subsequent loads 0.10 s, and inference 0.15–0.18 s. These files are precompiled model bundles and OS compilation/cache cost is included in load. Peak **worker-process** footprint was 3.90–4.24 GiB MLX and 59–71 MiB Core ML. This measurement excludes memory attributed to OS accelerator services.

Evidence: private run `speech-e2ead10c1aac`, 4/4 clips with all four worker stages successful. Earlier diagnostic run `speech-efa3d2ae3dca` is excluded. It exposed a zero upstream duration for chunked decodes and FluidAudio cache paths differing from repository names. The retained run reads WAV frame duration and enforces offline loading from the verified model subdirectories. An independent two-speaker controlled replay confirms that coarse and fine assignment can diverge when the same sentence spans a resolved turn.

On a separate 30-second digital silence control, both recognizers inserted zero words (0 reference words). FluidAudio VBx reported `noSpeechDetected`, so this control contributes no speaker or timing measurements. Private run `speech-de8c5047849d`.

Before changing defaults, test a real RU/DE/EN meeting and clips with human-marked word boundaries, reviewed speaker mapping and a diarizer-resolved turn inside a sentence.

## Meeting notes

Both checkpoints ran through the text loader in `mlx-swift-lm` 2.31.3. The candidate’s template rendered a closed thinking block with `enable_thinking=false`. Its checkpoint declares EOS IDs 248046 and 248044. Both checkpoints used Tatlin’s English single-pass task, temperature 0.3, top-p 0.9 and a 3,000-token output limit. The models ran serially in fresh processes.

The independent comparison uses the full chronological, manually transcribed English AMI ES2002a meeting, a frozen roster, and its held-out human annotations (three decisions, three role-owned actions). Russian/German meeting-note quality and longitudinal state are outside this fixture.

**Keep the current summarizer for now.** Qwen3.8 corrected a repeatable speaker-identity error but took 5.5× as long to generate notes (median 115.7 vs 21.0 seconds). It introduced an unsupported action owner in every repetition. A targeted identity and action-ownership trial is more informative than a general upgrade on this evidence.

| One English meeting, three repetitions per checkpoint | Current Qwen3-30B-A3B | Qwen3.8-27B |
|---|---:|---:|
| Parsed on first attempt | 3/3 | 3/3 |
| Load time | 3.13–4.59 s | 2.83–3.32 s |
| Notes generation and validation after loading | 20.43–21.14 s | 115.13–117.73 s |
| Peak worker-process footprint | 34.35–34.84 GiB | 31.85 GiB |
| Generation stop | Unavailable from app API | Normal stop 3/3, 982–1,014 tokens |
| Reference decisions stated anywhere, preliminary | 7/9 | 7/9 |
| Reference decisions in Key Decisions, preliminary | 4/9 | 3/9 |
| Correctly owned reference actions | 9/9 | 9/9 |
| Correct structured speaker-label proposals | 6/12 | 12/12 |
| Extra email action assigned to an unsupported owner | 0/3 | 3/3 |
| Outputs promoting tentative product scope to a decision | 3/3 | 3/3 |

A blinded **AI review** scored all six shuffled answers before opening the assignment key. The denominators reuse the same three decisions, three actions and four speakers. They measure repetition consistency on one meeting. A human review is pending. Decision coverage gave credit for the sale price, international scope and explicit production cost ceiling. Stating a cost amount alone or mentioning an international discussion earned partial evidence only, excluded from the counts. Both models omitted two full decision credits across repetitions. Section placement varied from one to two credits for the baseline and zero to two for the candidate. All six used English, retained the open scope question somewhere, and produced distinct answers.

The introductions establish all four identities (transcript lines 3–10). The baseline swapped two labels in every repetition. The candidate got all four structured suggestions right, yet both models attributed remarks to the wrong people in their narrative highlights (e.g., lines 162–166 and 175–194). The candidate therefore improves the structured identity proposal on this example, while its narrative attribution still needs review. The meeting assigned three duties and said instructions would be emailed, without naming a sender (202–204). The candidate assigned the email to the project manager three times. The baseline instead added a redundant unassigned waiting or preparation task in each run.

The brief sets financial and geographic requirements (80). The group left the wholesale/retail interpretation uncertain (85–90) and feature scope open (159–166, 217–224). Both models occasionally gave a price interpretation more certainty than the source. The preliminary review counted five baseline and four candidate decision bullets that overstated a commitment across three repetitions. These judgments depend on how a reviewer distinguishes an agreed goal from a design suggestion. The human scorecard links each anonymous output to the same numbered transcript and human reference. There is no longitudinal state reference for this fixture.

Private runs were `baseline-5e5bbd6c3d86` and `candidate-0011e8810c7c`. Both used the same reference hash (`06edd6586e5b`), frozen transcript/roster hash (`553db7e27c09`), package lock (`87f5291c742f`) and initial task messages across all six outputs (`2f0364cf1fc0`). No repair was necessary. The pilot did not test a long transcript, RU/DE notes or the user's own meetings.
