# Tatlin — Model evaluation and upgrade research

**Refreshed 8 December 2026 · repository baseline `1449bd3` on `main` · original investigation 9 September 2026.**

The December findings narrow [the evaluation plan](plan.md) to two comparisons. Standard Core ML Parakeet can supply token timing through a library Tatlin already pins. The 8-bit Qwen3.8-27B text checkpoint loads on Tatlin’s pinned MLX runtime. The [December pilot readouts](eval/results.md) record measured results on public fixtures. The user found only model assets in the local app container. Performance on the user’s meetings remains open.

Previous project-wide documents are preserved verbatim in [the research snapshot](docs/history/2026-09-09-project-research.md) and [the architecture/plan snapshot](docs/history/2026-09-09-project-plan.md). Historical relative paths refer to the repository root. Existing ADRs remain the architectural baseline.

## Unattended recording incident · 14 December 2026

The Developer ID build from `c457b42` is running and passed strict signature verification. Tatlin started recording at 11:03 Berlin time, recovered an audio route change at 12:25, and lost its ScreenCaptureKit source at 13:01:40 in the same second macOS logged the display turning off. The stream reported `-3815` (`SCStreamErrorNoCaptureSource` in the installed SDK). Ten restart attempts failed. Tatlin entered the failure handler at 13:04:29. macOS logged idle system sleep at 13:04:35. This points to display loss during an unattended recording. The logs show the stream stopped and give no evidence of a process hang. [ScreenCaptureKit source error](https://developer.apple.com/documentation/screencapturekit/scstreamerror/code/nocapturesource)

Both raw WAVs remain on disk at roughly 1.37 GB each and were last modified when Tatlin exhausted retries. No WAV writer or capture lease was visible for the running process when checked. The known session directory has no channel transcripts or internal notes file, and no processing start appears in the logs after capture failed. macOS denied reads of session JSON and WAV contents, so finalization, frame integrity, and the menu's Resume entry could not be verified. No session files were changed.

The watchdog measures successful buffer writes, which can include silence, and generally retries when both inputs stop delivering. A successful stream start resets the failure counters before fresh audio has been verified. The restart failure path ignores errors saving the interrupted session, and a manual Stop can race with the UI callback and skip refreshing Resume. Separately, a Resume that opens a calendar conflict picker can lose the intent to process after the user chooses because that completion path only auto-queues normally finished sessions. A signal activity reminder and a bounded capture failure path address different conditions. Disk space was available when checked. [Recorder](Sources/TatlinKit/Capture/SCStreamRecorder.swift) · [Menu app state](Tatlin/Tatlin/AppModel.swift) · [Session recovery](Sources/TatlinKit/Session/SessionStore.swift)

## Calendar sources and recording boundaries · 13 December 2026

The merged baseline is `2d4f0c8`. The app creates a timestamped session and starts the recorder before calling EventKit. `CalendarService.currentCandidates` currently searches every accessible calendar and includes an event whose scheduled end equals the lookup instant. `AppModel` already presents `EventPickerView` for several results. Lookup guards against an outdated capture ID, but picker actions validate only the pending picker ID, and Stop clears the capture ID without clearing that picker. The desktop app needs a durable, session-specific choice if it is to preserve an unresolved conflict when a person stops. The CLI has its own EventKit entry point and currently chooses the first result unless an event ID is supplied. [Current calendar implementation](Sources/TatlinKit/Calendar/CalendarService.swift) · [Capture lifecycle](Tatlin/Tatlin/AppModel.swift) · [CLI](Sources/tatlin/RecordCommand.swift) · [ADR-13](docs/history/2026-09-09-project-plan.md)

`BatchPipeline` loads a session snapshot when it starts. The selected event affects speaker hints, summary, filename, and recurring-series grouping. A picker write after enqueue can race with those reads and with the export. Session capture timestamps and the calendar's scheduled times are already separate. The Markdown fields `event_start` and `event_end` are scheduled times, and `Session.endedAt` comes from recorder finalization. Current snapshots also copy the event description even though the app only needs the title and participant hints. Preserve legacy decoding and local recurring-series identity. [Pipeline](Sources/TatlinKit/Pipeline/BatchPipeline.swift) · [Sessions](Sources/TatlinKit/Session/Session.swift) · [Markdown writer](Sources/TatlinKit/Output/MarkdownComposer.swift)

**Late titles and exported files.** The session ID, audio paths and intermediate artifacts already have stable names. The Markdown export filename includes the meeting title and session ID. The pipeline holds a per-session lease and remembers the exported URL and digest. Its retry logic reuses that URL and protects externally edited notes, so changing only `Session.title` will leave the existing filename in place. The late-title operation needs to update the owned export and its receipt together, account for the title-derived series key, and refresh the menu's last-export URL only when it points to the renamed note. [Export lifecycle](Sources/TatlinKit/Pipeline/BatchPipeline.swift) · [Session and receipt](Sources/TatlinKit/Session/Session.swift) · [Notes actions](Tatlin/Tatlin/AppModel.swift)

**macOS Calendar.** EventKit lists calendars and can restrict an event predicate to selected `EKCalendar` objects. Reading requires the system's full event-access permission, and Tatlin can restrict its own operations to reads. The list includes calendars from accounts synced to macOS, including Google. A full calendar sync can change local identifiers. A missing selection must ask for reselection, and an empty resolved set must skip the query. Existing permission can be reused after the user checks calendars. [EventKit access](https://developer.apple.com/documentation/eventkit/accessing-the-event-store) · [Calendar-scoped lookup](https://developer.apple.com/documentation/eventkit/ekeventstore/predicateforevents(withstart:end:calendars:)) · [Calendar identifiers](https://developer.apple.com/documentation/eventkit/ekcalendar/calendaridentifier)

**Google Calendar.** A direct integration can list calendars with `calendar.calendarlist.readonly` and read events with `calendar.events.readonly`. Enforce checkboxes through the calendar IDs in the requests. Both list endpoints paginate. Use expanded occurrences and filter by the original recording anchor locally because the two API time bounds constrain different ends of the event and ignore milliseconds. Reject cancelled occurrences and account for hidden details in shared calendars. Google recurring occurrences share an iCalendar UID, and EventKit external identifiers can repeat across copies and occurrences. Treat any uncertain cross-provider duplicate as a conflict. [OAuth scopes](https://developers.google.com/workspace/calendar/api/auth) · [Calendar list](https://developers.google.com/workspace/calendar/api/v3/reference/calendarList/list) · [Event list](https://developers.google.com/workspace/calendar/api/v3/reference/events/list) · [Google recurrence](https://developers.google.com/workspace/calendar/api/guides/recurringevents) · [EventKit external IDs](https://developer.apple.com/documentation/eventkit/ekcalendaritem/calendaritemexternalidentifier)

**Google personal pilot.** Google documents a Personal audience and a Desktop app OAuth client for the Google account that creates the Cloud project. Personal audience avoids the seven-day test refresh-token expiry that applies to an External Testing project requesting calendar scopes. The desktop flow uses a system browser and can use a loopback redirect with PKCE. The current Tatlin sandbox enables outgoing connections and disables incoming ones. Test a loopback-only listener with the incoming-network entitlement in a Developer ID–signed sandbox before committing to that route. Workspace restrictions and public distribution need separate verification. [Google Personal setup](https://support.google.com/cloud/answer/15544987#quick-setup-for-personal-use) · [OAuth audience](https://support.google.com/cloud/answer/15549945) · [Desktop authorization](https://developers.google.com/identity/protocols/oauth2/native-app) · [Apple incoming-network entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.network.server)

## Tatlin’s interface on macOS 27 · 13 December 2026

**Baseline.** Source at `c103f79`. The app targets macOS 26.5, hosted CI builds with Xcode 26.5, and the development Mac has macOS 27.2.1 and Xcode 27.2. Tatlin already uses a native `MenuBarExtra`, a native Settings scene with grouped forms, and the `TatlinGlass` app icon. Apple's WWDC26 SwiftUI session shows the updated Liquid Glass appearance on standard controls and a more selective approach to menu icons. Current release notes document the reduced use of menu-item symbols and the explicit opt-in for icons with meaning. The update can use APIs available to the existing CI build. Validate the appearance on both OS versions, and verify any refinement that depends on linking with the macOS 27 SDK using Xcode 27. [WWDC26 SwiftUI](https://developer.apple.com/videos/play/wwdc2026/269/?time=132) · [macOS 27 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes?changes=latest_minor) · [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)

| Surface | Audit finding and proposed direction |
| --- | --- |
| **Menu bar** | `TatlinApp.swift` supplies the native menu and a changing template image. In `MenuContentView.swift`, the recording toggle remains available during background processing and can still stop capture if models become unavailable. Keep that checkmark, the existing shortcuts, and those transitions. Replace ambiguous status text such as “Done” with the outcome, and make the app icon's accessible name and its capture state meaningful when presented by macOS. Distinguish capture and processing when both are active. Use readable commands and native icon defaults. [Menu bar extras](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar#Menu-bar-extras) · [SwiftUI menu controls](https://developer.apple.com/documentation/swiftui/populating-swiftui-menus-with-adaptive-controls) · [WWDC26 on labels](https://developer.apple.com/videos/play/wwdc2026/290/) |
| **Settings navigation** | `SettingsView.swift` already groups General, Models, Storage, and About, but has no bound pane selection. “Open Settings → Models” and “Choose vault folder…” in the menu both use a generic `SettingsLink`. Expose the specific pane promised by each link, remember the last pane for ordinary Settings opens, and retain the standard Command-Comma path. Distinguish native window presentation from a pane request so the selection also updates when Settings is already open. The 560 × 420 fixed content frame and truncated vault path warrant checks with long text and larger system text. [Settings](https://developer.apple.com/design/human-interface-guidelines/settings) |
| **Models** | `ModelCatalog.swift` knows which models gate recording and reports bytes received. Settings gives required and optional models the same visual treatment. Installed rows immediately remove the selected model directory when Delete is clicked. Make required readiness, optional models, install progress, and retry clear. Confirm removing a model and explain whether recording will be unavailable until it is downloaded again. Use the existing catalog as the source for model status and progress. [Progress indicators](https://developer.apple.com/design/human-interface-guidelines/progress-indicators) · [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts) |
| **Storage** | `RecordingStorageView.swift` confirms audio removal and explains the effect on reprocessing. It currently indicates low space by changing the available-space text color, uses a raw session ID as row metadata, repeats “Show” on every row, and displays a blank list when there are no recordings. Add an explicit low-space label, a useful empty state, a readable date, and contextual names for row actions. Verify the existing removal scope and Cancel path. [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) · [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts) |
| **First-run guide and supporting windows** | `OnboardingView.swift` has the permission explanation and model steps. It can say “You're all set” after the person skips downloads while recording is still blocked. Report actual readiness and give a clear way to finish setup later. Check the keyboard paths and long labels in the event picker and speaker naming windows. Give About's icon-only license links names that identify the destination. [Onboarding](https://developer.apple.com/design/human-interface-guidelines/onboarding) · [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) |

**Suggested first pass.** Focus on the menu, Settings links, model removal, storage feedback, and onboarding readiness. Use existing native controls and semantic colors. Keep the current app icon and capture workflow. The observed issues do not call for a new window architecture or custom glass surfaces.

**Verification to plan.** Build with the current CI toolchain and Xcode 27. Inspect the menu and changed views in light and dark appearances plus Increase Contrast and Reduce Transparency. Verify VoiceOver labels and Full Keyboard Access, including opening the correct Settings pane from both a closed and an open window, recording while a prior job processes, and cancelling a destructive prompt. Use disposable model and recording data for removal checks. Check incomplete setup, long labels and empty Storage. This audit verified source behavior and toolchain versions. Live inspection of the menu-bar-only app timed out, so rendered appearance and accessibility still need verification.

## Parakeet on recordings with long pauses · 10 December 2026

The signed app recorded both 44-second channels and exported Markdown, but both Parakeet transcripts were empty. The direct offline replay returned the same empty output for both full 16 kHz tracks. On excerpts from the same files, the model recovered the blue-notebook decision and Friday action item on system audio and the green-tea marker on the microphone. The same pinned model transcribed the 7.42-second reference. Adding 22 seconds of digital silence before or after it produced an empty transcript. Approximately 30 seconds of repeated speech still decoded, so duration alone does not explain the failure.

The shipping adapter calls the pinned mlx-audio-swift Parakeet decoder once for each channel. Its default chunk size is 1,200 seconds, so each test file reached the model as one window. The frontend computes log-mel normalization over every frame in that window. This may explain the sensitivity to quiet padding. The experiments establish the input-dependent failure without isolating an internal decoder step. The existing microphone energy analysis serves speaker attribution and uses a gate relative to the loudest window. Reusing that gate for transcription would risk cutting quiet speakers.

A local experiment measured RMS in 50 ms windows and split at quiet intervals of at least two seconds, retaining context on each side. At a −60 dBFS gate and 400 ms context, both full tracks recovered their distinctive phrases with offsets on the original timeline. The blue-notebook decision appeared around 23.8 s, and the microphone marker around 37.2 s. The leading- and trailing-silence controls recovered the decision and action item. Tests with two speech islands and an attenuated reference also recovered speech. The experiment used disposable excerpts. The shipping preprocessing code has yet to change.

The system channel reproduced the test reference around 21.20 s with 0.979 correlation in 10 ms RMS envelopes. It also contains a separate short blip around 19.15 s. The mic has a floor of roughly −73 dBFS median short-window RMS and brief peaks before the clip and during playback. Neither channel clipped. The captured files show what the microphone and system mix received, with no per-app identity for the system blip. A notification or UI sound fits the system blip. Room or handling sounds, and possible speaker bleed, fit the mic peaks. The source of those sounds is unconfirmed. The display capture filter excludes Tatlin itself and includes other applications. [Apple ScreenCaptureKit audio configuration](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)

## Personal release findings · 9 December 2026

At merged main `097b8d7`, the Release app built, 94 Swift tests passed and the real offline engines exported a note from two fixture WAVs. Three additional checks reproduced loss of a user edit on same-title export, exclusion of a playable unfinalized session from Resume, and a failed default merged run with a silent remote channel. Source review also identified discarded writer errors, Stop/restart races, independent channel clocks, presence-only model readiness, partial resample reuse, nonchronological series context and an unreported vault fallback. The [repair plan](plan.md#personal-release-repair-series) ties each to a regression or acceptance test.

Signing preflight on 9 December found one valid Apple Development identity, zero valid Developer ID Application identities and no keychain item for the configured `tatlin-notary` profile. The release script on main expects Developer ID. It submits a ZIP containing the app, creates the DMG afterward and treats failed DMG stapling as a warning. A release must verify the final disk image. Local self-signing work is on a different branch. [Apple Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) · [Apple distribution packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

## Multilingual speech evidence · 9 December 2026

The current meeting summarizer stays in place. For the larger speech trial, InCroMin supplies time-synchronized, deidentified participant tracks from cross-lingual remote calls. Four inspected calls have corrected source-language text on both tracks: Czech–Russian, Czech–Italian, Czech–Brazilian Portuguese and French–Slovak. A mono mix of a single call preserves its original interruptions and waits. The authors asked each person to use a primary language and used live translation. Their corrections cover text, while segment timestamps remain automatic. A transcript span can contain a long pause. Confirm overlapping speech on the original channels before scoring word timing or attributing a simultaneous word to a speaker. [InCroMin data and annotation conventions](https://github.com/ELITR/incromin-test-calls/tree/0948c13c4071b17ab145958042c65168c52c45f5) · [Collection and synchronization](https://arxiv.org/html/2512.20204v1)

The Bangor Miami *herring1* recording adds spontaneous English–Spanish switches within a speaker’s utterance. Its CHAT transcript marks overlapping utterances. This is a conversational control for the meeting trial. For German–English, VoxPopuli has original European Parliament session audio and speaker-linked ASR metadata. The published ASR clips can concatenate VAD regions. Use the continuous original floor recording and inspect actual language changes and interruptions before accepting a session. An English/German/Russian workplace meeting with checked overlap remains a coverage gap. [Bangor Miami and citation](https://talkbank.org/biling/access/Bangor/Miami.html) · [VoxPopuli extraction](https://github.com/facebookresearch/voxpopuli/blob/main/voxpopuli/get_asr_data.py)

## 1. Scope and evidence

Local inference, Swift-native application, M5 Pro with 64 GB, RU/DE/EN including code switching, remote/in-person meetings up to two hours. Evaluate transcription, speaker attribution, faithful notes, processing time and memory.

Read engine selection and adapters; transcript/session schemas; pipeline, model lifecycle, storage/downloads; word alignment, speaker resolution, summary prompting/parsing/chunking; WER/DER/reporting and relevant tests. Librarian consultation checked primary sources and speech APIs. Oracle consultation challenged experiment order, isolation, scoring and candidate eligibility.

In September, `swift test --skip-update` passed 94 tests in 16 suites on the baseline. The December review inspected source, package pins and upstream releases. No candidate was loaded, downloaded or benchmarked. No frontend parity test has run. Root/docs `ARCHITECTURE.md` and `LIBRARIAN.md` were not found.

## 2. Actual workload mapping

| Workload | Selection | Implementation |
|---|---|---|
| ASR | `mlx-community/parakeet-tdt-0.6b-v3` | `Tatlin/Tatlin/AppModel.swift:314`, `Sources/TatlinML/MLEngineFactory.swift` |
| Offline diarization | FluidAudio Community-1-style segmentation + WeSpeaker + VBx | `Sources/TatlinML/FluidDiarizer.swift` |
| Recurring speaker identity | WeSpeaker vector cosine matching, threshold 0.7 | `Sources/TatlinKit/SpeakerID/EnrollmentStore.swift` |
| Notes and name proposals | `lmstudio-community/Qwen3-30B-A3B-Instruct-2507-MLX-8bit` | `Sources/TatlinML/QwenSummarizer.swift` |
| Series-state update | Same Qwen, separate completion | `Sources/TatlinKit/Pipeline/BatchPipeline.swift` |
| Owner speech detection | RMS gate, 100 ms windows | `BatchPipeline.ownerVAD` |

Voxtral Realtime and WhisperKit large-v3 adapters are not automatic fallbacks. Optional factory paths can substitute a Parakeet directory when the requested directory is missing. Also, `tatlin transcribe --model-key` changes the directory but always constructs ParakeetEngine. Neither behavior can be used for valid model comparison.

The manifest diarizer key is `speaker-diarization-coreml`; the factory looks up the old `speaker-diarization-community-1`, yielding nil and FluidAudio-managed cache provisioning. Its empty manifest file list is intentional, not proof of installed weights. Record actual managed assets separately.

## 3. Dependency baseline

`Package.resolved`: FluidAudio 0.15.4, mlx-audio-swift 0.1.2, mlx-swift 0.31.4, mlx-swift-lm 2.31.3, WhisperKit 1.0.0. Xcode has a second lockfile at `Tatlin/Tatlin.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

Both resolved files still pin the September versions. The host reported Xcode 27.2 (27B52). Tatlin’s pinned audio 0.1.2 constrains MLX LM to 2.x. The pinned LM already has Qwen3.5-family text loaders. The ability to instantiate the exact Qwen3.8 checkpoint, render its template and stop cleanly still needs an offline test.

The December audio comparison can run on those pins. A later speech migration would target a materially different graph from September’s proposed commit: mlx-audio-swift v0.2.1 requires Swift tools 6.3, MLX from 0.33.0, swift-transformers from 1.4.0 and swift-huggingface from 1.0.1. It has no direct mlx-swift-lm dependency. The toolchain and transitive pins still need resolution and build checks if Tatlin adopts it. [Tagged audio package](https://raw.githubusercontent.com/Neywa-Labs/mlx-audio-swift/v0.2.1/Package.swift)

For the summary pilot, mlx-swift-lm 3.33.0 is a candidate for an isolated text runner if the current graph fails. Its factory registers Qwen3.8 text architectures. A baseline run of the current summarizer on each runtime would expose runtime effects before comparing checkpoints on the common runtime. [Tagged text factory](https://raw.githubusercontent.com/ml-explore/mlx-swift-lm/3.33.0/Libraries/MLXLLM/LLMModelFactory.swift) · [Swift LM release](https://github.com/ml-explore/mlx-swift-lm/releases/tag/3.33.0)

## 4. Speech timing and candidate APIs

WordAligner consumes `Transcript.segments[].words`. Merged mode transcribes each channel, attributes mic words to Owner and aligns system words with diarizer turns. In-person mic mode excludes the owner-only assumption.

Parakeet internally creates typed tokens with start/duration. `ParakeetAlignedResult.segments` discards them when serializing sentence dictionaries; public generate returns that reduced output. Tatlin creates one Word per sentence. The newer MLX audio v0.2.1 batch path still reduces typed results to sentence dictionaries. An MLX dependency patch remains a possible later route to word timing. [Tatlin adapter](Sources/TatlinML/ParakeetEngine.swift) · [Tagged upstream adapter](https://github.com/Neywa-Labs/mlx-audio-swift/blob/v0.2.1/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift)

**Standard Core ML Parakeet v3 is the first timing candidate.** At Tatlin’s FluidAudio 0.15.4 pin, offline `AsrManager.transcribe` returns `ASRResult`. Its implementation fills the optional `tokenTimings` with token text, ID, start/end seconds and confidence. Empty timing arrays are possible. The implementation normalizes SentencePiece boundaries to spaces, adjusts emission frames and can infer token ends from the next frame when a duration is unavailable. These are decoder estimates. Check reconstructed words against decoded text and hand-timed anchors, especially at speaker boundaries. [Pinned result types](https://github.com/FluidInference/FluidAudio/blob/b9d43724cbdb5a980e441fd54180964e94d470f7/Sources/FluidAudio/ASR/Parakeet/AsrTypes.swift) · [Result construction](https://github.com/FluidInference/FluidAudio/blob/b9d43724cbdb5a980e441fd54180964e94d470f7/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager%2BTranscription.swift) · [Timing calculation](https://github.com/FluidInference/FluidAudio/blob/b9d43724cbdb5a980e441fd54180964e94d470f7/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager%2BTokenProcessing.swift)

The MLX and Core ML conversions and decoders can disagree on words and segmentation. A direct comparison measures the combined backend and timing effect. Replaying a single Core ML decode with fine and coarse timing, identical diarization turns and identical word IDs isolates the contribution of timing granularity to speaker assignment. Sentence spans support speaker-label scoring but cannot supply observed word boundaries for timing-error scoring.

### Follow-up speech candidates

Qwen3-ASR-1.7B and Qwen3-ForcedAligner-0.6B cover RU/DE/EN. The following API sketch comes from the September candidate revision `bf14ae0`. Verify signatures against the selected tag if this experiment proceeds.

```swift
let asr = try await Qwen3ASRModel.fromModelDirectory(asrDirectory)
let result = asr.generate(
    audio: chunk16k, maxTokens: chunkTokenLimit,
    temperature: 0, context: "", language: nil,
    chunkDuration: chunkDurationSeconds
)
let aligner = try await Qwen3ForcedAlignerModel.fromModelDirectory(alignerDirectory)
let aligned = aligner.generate(
    audio: chunk16k, text: result.text, language: "English"
)
```

Audio is MLXArray; chunk duration is Float. The aligner returns items with text/startTime/endTime, in input-relative seconds. Tokenizer assets must be provisioned because loaders may otherwise generate tokenizer.json in the model directory.

Important differences and unresolved checks:

- The September Qwen ASR revision shared a token budget across chunks. In v0.2.1 batch generation passes the maximum per chunk, removing the original reason for a Tatlin budget workaround. Still verify token-cap termination, tail coverage and offsets. [Tagged Qwen ASR](https://github.com/Neywa-Labs/mlx-audio-swift/blob/v0.2.1/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ASR.swift)
- The aligner has no chunker and a five-minute input ceiling. Proposed windows are at most 240 seconds, with full-file offsets maintained by Tatlin.
- There is no aligner auto-language mode. At the inspected revision, language selects Chinese versus space-separated tokenization, not a language prompt. RU/DE/EN share the latter; passing English is a tokenizer-mode convention, not a language-identification claim. Do not invent per-word language labels.
- The aligner strips punctuation. Reconcile its units to original surface-word spans and preserve ASR text, including names and punctuation.
- The September ASR fix specifies Slaney mel scale and periodic Hann. The aligner still calls preprocessing without those explicit options. Verify its frontend against the official Qwen processor; timestamp eligibility is blocked until parity and a real alignment smoke test pass. Transcript-only WER can proceed separately. [Tagged aligner](https://github.com/Neywa-Labs/mlx-audio-swift/blob/v0.2.1/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ForcedAligner.swift)
- Alignment fits supplied text to audio. It does not prove the words were spoken; silence hallucinations need independent checks.

Other December options have different eligibility limits.

| Speech option | Implication for Tatlin |
|---|---|
| Parakeet Ultra int8 | FluidAudio 0.17.3 adds an efficiency candidate. Upstream speed and WER claims need a separate comparison against standard Core ML v3 on Tatlin audio. [FluidAudio release](https://github.com/FluidInference/FluidAudio/releases/tag/v0.17.3) |
| Cohere Transcribe 2 Nano | FluidAudio 0.18.6 adds a word-timed path, but the published language set excludes Russian. [FluidAudio release](https://github.com/FluidInference/FluidAudio/releases/tag/v0.18.6) |
| Nemotron 3.5 Transcribe 30B-A4B | The official model covers RU/DE/EN, code switching, multiple speakers and CTC word timestamps up to one hour. The documented mere.run Swift/MLX INT4 path has a 25.09 GB download, was tested on an M5 Max with 128 GB and lacks timed output. Revisit when a Swift path exposes timings and can be evaluated on the target machine. [NVIDIA model](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B) · [Swift runtime](https://docs.mere.run/runtime/nemotron-transcribe) |
| TranscribePsy and Qwen-Audio-3.1-ASR | TranscribePsy’s full EU model includes Russian, while the verified Core ML EU-sub build excludes it. The Qwen-Audio-3.1 review found hosted ASR and no verified downloadable local checkpoint. [Full EU model](https://huggingface.co/qvac/TranscribePsy-250M-EU) · [Core ML subset](https://huggingface.co/qvac/TranscribePsy-250M-EU-sub-coreml) · [Qwen-Audio project](https://qwenaudio.github.io/qwen-audio-3.1-asr/) |

## 5. Summary integration and alternatives

QwenSummarizer loads a local model directory with a hardcoded model ID. It uses ChatSession; generation defaults are temperature 0.3, top-p 0.9, max 3000 tokens. Series updates use 1500. Thinking is not explicitly disabled; ChatSession has additionalContext support. Candidate templates and stopping behavior need verification, particularly because reasoning could consume the visible-answer budget.

BatchPipeline's private summary driver combines chunk planning, prompting, generation, one validation/repair pass, parsing and series update. Single-pass threshold is about 28k estimated tokens; chunks are 9k with 500 overlap. Estimation uses characters, not the model tokenizer. Reserve series context and preserve this behavior during initial comparisons.

An invalid repair currently falls back to the first invalid answer. Evaluation must expose invalid outputs, repair attempts, generation stop reasons and truncation. The short pilot can replay a frozen single-pass prompt and use the existing validation/repair policy in scratch storage. A shared service extraction belongs to a later integrated evaluation.

All three LLM workloads require separate scores: notes; proposed/applied speaker identities; series-state updates. SpeakerResolver uses confidence and roster membership but does not validate the evidence string's substance. Human reference scoring must assess whether proposed identities are supported. Changing identity policy is a separate product decision.

| Candidate | 8-bit MLX download | Evaluation role |
|---|---:|---|
| Qwen3.8-27B | 29.5 GB | First challenger, dense 8-bit, text-only evaluation |
| Qwen3.6-35B-A3B | 37.7 GB | Optional sparse speed comparator, ~3B active |
| Qwen3.6-27B | 29.5 GB | Optional dense quality/latency comparison |
| Gemma 4 31B IT | 33.8 GB | Optional independent family |

Qwen3.8’s card documents thinking enabled by default. The checkpoint uses the Qwen3.5 architecture family and the tagged Swift LM factory also registers Qwen3.8 aliases. Record the exact model/config/template and verify direct-answer mode, stopping and parsing locally. The 29.5 GB figure describes stored files. Peak process memory, decoding speed and multilingual note fidelity remain open. [Model and template controls](https://huggingface.co/Qwen/Qwen3.8-27B) · [8-bit files](https://huggingface.co/mlx-community/Qwen3.8-27B-8bit/tree/main) · [Checkpoint config](https://huggingface.co/mlx-community/Qwen3.8-27B-8bit/blob/main/config.json)

Qwen4-35B-A3B, released December 4, adds n-gram embeddings and multi-token prediction. The checked Swift LM 3.33.0 factory has no Qwen4 entry. Revisit when a tagged native loader supports the checkpoint. [Official card](https://huggingface.co/Qwen/Qwen4-35B-A3B) · [Swift registry](https://raw.githubusercontent.com/ml-explore/mlx-swift-lm/3.33.0/Libraries/MLXLLM/LLMModelFactory.swift)

## 6. Diarization and VAD

FluidAudio still recommends offline VBx for offline quality. LS-EEND targets streaming; Sortformer has a four-speaker ceiling. Retain the current pipeline and embedding space for the first comparison. CAM++ would need a separate enrollment migration.

Silero is a plausible optional alternative to RMS gating. It detects speech, not the owner. In merged mode mic ASR already supplies canonical owner words, so VAD does not replace that path or suppress remote words.

Source-read FluidAudio 0.15.6 APIs allow injecting a locally loaded CoreML model into VadManager, then calling segmentSpeech on 16 kHz float samples. No explicit unload API exists; release all references. File helpers materialize samples and make chunk copies, so constant-memory streaming is not established.

## 7. Evaluation correctness gaps

- DER uses a per-reference greedy map without one-to-one constraints. It can map two real speakers to one hypothesis and report them correct. It also collapses overlapping speakers. Existing tests accommodate these limitations. Replace the scorer before using its results for model decisions.
- Correct DER needs a recording-wide optimal assignment over declared scored regions, followed by overlap-aware missed/false-alarm/confusion speaker-time. Fix input validation and explicitly define collars, silence behavior and normalization.
- WER preserves tabs/newlines but splits only on spaces. Normalize all whitespace and version the policy; do not silently normalize away RU/DE distinctions.
- EvalReport calls summed-count aggregation macro-average; it is pooled/micro. Show both correctly and separately record zero-reference insertion/false-alarm counts.
- CLI currently exposes only WER. There is no corpus, controlled runner, DER verb, human scorecard, profiling report or candidate selection.
- Hand-checked words, speaker turns and decisions/actions are missing. Generated summaries are not ground truth. Missing fixtures remain explicit external inputs.

The pyannote metrics reference uses global Hungarian assignment and evaluates overlap by default. Use hand-calculated cases and fixed reference outputs for compatibility; Python need not ship in the app.

## 8. Isolation and lifecycle

SessionStore accepts an injected root; model storage is independently constructible. Use distinct per-run scratch sessions, copied audio/enrollment seeds and frozen previous notes/state. Never evaluate through live app/CLI stores or a user's vault.

Production from-stage reuse lacks model/profile provenance. Summary resume can regenerate output. Series context can select a later session when reprocessing an old meeting. Evaluation should use fresh run IDs and explicit context, not those resume semantics. Sidecar provenance avoids a general session-schema migration.

ModelHost retains its last engine, evicts on model-key change and body error, and is actor-isolated but reentrant. Keep evaluation serial; never overlap withModel calls. Explicitly await eviction after success/failure/cancellation. Qwen ASR must release before forced-alignment loading.

ModelDownloader already provides storage injection, streaming SHA-256, retries and trust-on-first-use records. Reuse it; immutable candidate URLs and recorded checksums make comparisons reproducible. A computed local hash alone is not authenticated upstream provenance.

## 9. Decisions and unverified items

The first milestone is the paired MLX/Core ML Parakeet timing comparison and the independent current-Qwen/Qwen3.8-27B notes comparison. Both fit on a small labeled set with one corrected transcript. Keep fixed offline VBx turns, provenance, isolation, per-metric coverage and human review. The existing DER implementation cannot qualify a diarizer. Frozen turns and hand-checked word/speaker labels are sufficient to test the timing hypothesis.

Larger scoring infrastructure, ASR/aligner changes, an MLX timing patch, an app-wide dependency migration, two-hour audio and rolling series state depend on what the pilot finds. The pilot recovered lexical timings on all 405 Core ML words. Against the AMI forced alignment, median absolute boundary discrepancies were 70–95 ms across the two excerpts. Human timing and speaker checks are still required.

Use identical corrected transcripts for summary-only comparisons; separate full-pipeline comparisons measure accumulated errors. Frozen-context and chronological-series evaluations answer different questions. Failures, exclusions, truncation and missing human scores must remain visible; compare identical fixture subsets.

No evidence yet supports promotion. Genuine code-switch alignment, two-hour completeness, multilingual notes quality and human review remain open.

## 10. September source record

These links support the original 9 September investigation. December evidence is linked beside the updated findings above. Pin immutable revisions and asset hashes for each future measured run.

- [Qwen ASR](https://huggingface.co/Qwen/Qwen3-ASR-1.7B), [forced aligner](https://huggingface.co/Qwen/Qwen3-ForcedAligner-0.6B).
- [MLX audio frontend fix](https://github.com/Blaizzy/mlx-audio-swift/commit/bf14ae0c26e4e85553dd989571cae29d70fa6735), [pinned Package.swift](https://raw.githubusercontent.com/Blaizzy/mlx-audio-swift/bf14ae0c26e4e85553dd989571cae29d70fa6735/Package.swift).
- [Pinned Qwen ASR source](https://raw.githubusercontent.com/Blaizzy/mlx-audio-swift/bf14ae0c26e4e85553dd989571cae29d70fa6735/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ASR.swift), [aligner source](https://raw.githubusercontent.com/Blaizzy/mlx-audio-swift/bf14ae0c26e4e85553dd989571cae29d70fa6735/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ForcedAligner.swift).
- [Qwen3.6 model/thinking controls](https://huggingface.co/Qwen/Qwen3.6-35B-A3B), [35B 8-bit files](https://huggingface.co/mlx-community/Qwen3.6-35B-A3B-8bit/tree/main), [27B 8-bit files](https://huggingface.co/mlx-community/Qwen3.6-27B-8bit/tree/main).
- [Gemma 4 model](https://huggingface.co/google/gemma-4-31B-it), [31B IT 8-bit files](https://huggingface.co/mlx-community/gemma-4-31b-it-8bit/tree/main).
- [MLX LM migration](https://github.com/ml-explore/mlx-swift-lm/releases/tag/3.31.3), [3.31.4](https://github.com/ml-explore/mlx-swift-lm/releases/tag/3.31.4).
- [FluidAudio diarization guidance](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Diarization/GettingStarted.md), [VAD guide](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/VAD/GettingStarted.md), [releases](https://github.com/FluidInference/FluidAudio/releases).
- [Silero manager source](https://raw.githubusercontent.com/FluidInference/FluidAudio/v0.15.6/Sources/FluidAudio/VAD/VadManager.swift), [0.15.6 package](https://raw.githubusercontent.com/FluidInference/FluidAudio/v0.15.6/Package.swift).
- [Reference DER implementation](https://github.com/pyannote/pyannote-metrics/blob/develop/src/pyannote/metrics/diarization.py).
- [Yams 6.2.2](https://github.com/jpsim/Yams/releases/tag/6.2.2), proposed CLI-only YAML decoder.
