# Tatlin implementation plan

## Resume or finalise unfinished sessions · 14 December 2026

**Approved.** Add **Sessions → [recording title and start time] → Resume / Finalise** for sessions with saved audio that still need attention. Today’s **Resume** processes the audio already saved. That action becomes **Finalise**, and **Resume** continues capturing into the same session.

| Action | Behaviour |
|---|---|
| **Resume** | Start recording immediately on an interrupted session. Keep its title, original start time and calendar choice. Add new audio after the saved audio on both tracks and skip the time spent between recordings. **Stop Recording** then processes and exports one note for the whole session. |
| **Finalise** | Process and export the saved audio as it stands. If Calendar still needs a choice, open the picker and continue automatically once the user chooses. Preserve the recorded end time if known. This is also the retry action for an earlier processing or export failure. |

List the newest unfinished sessions first. Exclude active, queued, processing, empty and exported sessions. Keep **Resume** available only for interrupted captures while the recorder is idle. If capture already stopped normally or the note was written and only export bookkeeping failed, offer **Finalise**. Update the interruption message to point to **Sessions**.

The current WAV writer replaces an existing file when it opens that path for writing. A disposable macOS test confirmed that writing 240 frames after reopening a 480-frame file left 240 frames total. Record the continuation to a fresh pair of WAVs and keep the original pair available until the new pair is committed. [WAV writer](Sources/TatlinKit/Capture/AudioFileWriter.swift) · [Session recovery](Sources/TatlinKit/Session/SessionStore.swift) · [Current menu](Tatlin/Tatlin/MenuContentView.swift)

- [x] Use the session’s existing lock to prevent capture and export for the same session at the same time. Give each recording attempt its own ID so delayed callbacks from an earlier attempt cannot affect a resumed recording. Keep both tracks on one timeline by starting the new audio at the longer saved track’s end and padding the shorter track to that boundary. Combine the audio in bounded chunks and publish both new paths in one session update. Recover staged audio after a crash without appending it twice. If capture fails to start or joining fails, keep the saved audio available for retry. Include retained audio in existing storage management.
- [x] Reuse the current processing, calendar naming and export flow for **Finalise**. Keep the requested action through a calendar choice and validate the session again before processing. Allow a fresh recording while another session is being exported.
- [x] Verify that Finalise preserves both track checksums, and that Resume joins both tracks at the correct frame even after a long pause or multiple interruptions. The fixtures cover a missing original mic track, unequal tracks, an unfinalised WAV header, a failed join, competing capture and export, a calendar choice and one retryable Markdown export. The package suite, synthetic replay and arm64 Release build passed.
- [ ] Exercise the menu on a signed app with live capture. Check repeated clicks, a failed device start and starting another session while Finalise is running.

## Unattended recording and capture recovery · 14 December 2026

**Approved.** Preserve any audio Tatlin has saved, return to a usable menu after capture fails, and make it easier to notice a recording left running after a meeting. Keep manual Stop as the normal way to end a recording. See the [14 December incident](research.md#unattended-recording-incident--14-december-2026).

- [x] **Recover cleanly when capture is lost.** Keep the existing short route-recovery attempts. Show **Reconnecting** after a stream failure and preserve the original ScreenCaptureKit error. Start with a 90-second deadline for sustained capture loss, measured with a monotonic clock. Reset the deadline only when capture delivers fresh audio again. A quiet or absent remote channel by itself remains normal when the microphone stream is healthy. Use the same session-scoped finalization for manual Stop and terminal capture failure. Verify what was saved, release the writers and sleep assertion, and show **Resume** for usable interrupted audio. Keep an explicit Resume request through a required calendar choice so a second Resume click is unnecessary.
- [x] **Remind when it gets quiet.** Track delivered audio activity separately from buffer delivery and exclude padding inserted by Tatlin. Start with a reminder after five minutes of sustained quiet across the inputs selected for that recording. Activity on either selected input in merged mode resets the timer. Show a persistent menu status and use a notification when available. Keep silence-based auto-stop off by default. If enabled, allow two more minutes for input to resume or for **Keep Recording** to reset the timer, then use the normal Stop and export path. Calendar times stay advisory and never stop capture. The initial PCM threshold is −50 dBFS RMS.
- [ ] **Verify and ship in one PR.** Use a fake clock and synthetic buffers for silence, one-channel activity, missing buffers, recovery with and without new samples, and overlapping Stop and failure. Test the interrupted-session and calendar-choice recovery paths, verify both WAVs and note export, and exercise a brief audio route change and display-off interruption on a signed test build. Confirm a fresh recording can start after each outcome. Run the package suite, synthetic replay, and arm64 Release build.

The fake-clock and PCM fixtures cover delivery loss, quiet audio, the two-minute grace period and recovery from a fresh buffer. The interrupted replay verifies both eight-second WAVs, waits for a calendar choice, generates separate transcripts, and checks the Markdown export digest. A separate Developer ID-signed fixture process was killed with both WAV writers open. It recovered all 384,000 frames per track and verified the exported Markdown against its saved digest. Signed hardware acceptance remains pending.

## Calendar Settings and recording acceptance test · 13 December 2026

**Approved.** Implement macOS Calendar and asynchronous naming in the first PR, followed by direct Google Calendar in a separate PR. Calendar supplies the meeting title and invitee hints for a manually started recording. The recorder owns the start and stop times. See [the calendar research](research.md#calendar-sources-and-recording-boundaries--13-december-2026).

### Behaviour to approve

| At manual Start | Tatlin behaviour |
|---|---|
| Zero checked calendars, zero matches, or no usable calendar title | Use the recording's timestamp as its initial title and show an optional **Name Recording** window. Start, Stop, processing, and export proceed independently of the window. |
| Exactly one match and all checked sources responded | Attach that event's title and invitees to this session. |
| Two or more distinct events match | Show the choice with title, scheduled time, provider and calendar name. Include **Custom Name** and **Use Default Name**. Require an explicit choice before generating notes. |
| A checked source fails or times out | Show the unavailable source and offer the optional title field if lookup cannot establish a reliable title. In this case a lone partial match supplies no automatic title or invitee roster. If two distinct eligible events are already known, show the conflict choice with the unavailable source identified. |
| A selected event ends or another event starts while recording | Keep the original meeting's title and invitees for the whole recording, including audio after the selected event's scheduled end. A new Start performs its own lookup. |
| Manual Stop while a choice or lookup is pending | Save the full audio immediately and allow another recording. Resolve against the earlier session's original start time within the same bounded lookup. Wait for a decision only for a known event conflict. An unanswered optional title field never holds a processing job or export. |

Use the existing session-start timestamp, taken after any low-space confirmation and before the recorder starts. Apply one exact interval rule to both providers so adjacent meetings do not create a conflict at the handoff.

```swift
event.startDate <= recordingStart && recordingStart < event.endDate
```

For example, A is scheduled 10:00–10:30 and B 10:25–11:00. Start at 10:20 and Stop at 10:35 gives one complete recording labeled A. Start at 10:27 gives a choice between A and B. Start at 10:30 gives B only. If a transcribed segment occurs at 10:33 in the first case, it remains in A's transcript. The calendar's scheduled end stays separate from the actual capture end.

### Optional recording title

Show **Name Recording** as a nonmodal window with an empty text field, the recording's start time, and **Done**. A blank or whitespace-only submission keeps the existing timestamp title. Closing the window also leaves the timestamp title in place and the name field can be reopened for that session. Treat an event with a missing or blank title as unusable for automatic naming.

Bind the field to the recording's session ID. If the title arrives before the pipeline loads the session, save it in time for the first export. If the pipeline is already running, let it finish and apply the rename as soon as its export is safe to update. If the export already exists, rename it as soon as it is safe to write. A pending rename survives relaunch and can be retried if the destination is temporarily inaccessible. The optional title adds no calendar invitees.

### Calendar pane layout

The supplied Things 3 screenshot is a reference for the macOS interaction. Use Tatlin's native grouped Settings layout with a checkbox above a scrollable list of calendar checkboxes. Display a small calendar color swatch when available and show the account or source name when calendar names repeat.

- **macOS Calendar** has a **Use macOS Calendar for meeting details** checkbox above the calendars listed by macOS, including calendars synced through Internet Accounts. Turning it off pauses lookups and remembers the checked rows.
- **Google Calendar** has its own connection controls and a separate scrollable checklist populated by the directly connected Google account. Changing a checkbox in either list affects only that list, even when the same Google calendar is visible through both integrations.

### Implementation checklist

- [ ] **Settings and macOS Calendar.** Add `.calendar` to `SettingsPane` in `Tatlin/Tatlin/SettingsView.swift` and implement the Calendar pane layout above. macOS Calendar offers **Connect** or an action to open System Settings when permission is denied. Google offers **Connect**, **Reconnect**, and **Disconnect**. Use native checkboxes with an accessible label for each calendar and a refresh action for list changes. Move the current skip-list editor here and retain its stored value. Start with all calendar rows unchecked, including on upgrade. Reuse an existing EventKit permission grant. Inform existing users in the pane that they need to select calendars. Link the optional Calendar step in `Tatlin/Tatlin/OnboardingView.swift` to this pane.
- [ ] **Selected-calendar lookup.** In `Sources/TatlinKit/Calendar/CalendarService.swift` and an app-specific lookup coordinator, use distinct provider/account/calendar IDs, pass selected EventKit calendars explicitly, and query only checked Google IDs. Snapshot the selection at Start for that recording. Handle deleted or inaccessible identifiers, permission changes and empty selections without widening the lookup. Refresh and reselect when EventKit invalidates a local ID. Preserve the app's non-meeting filters and equivalent Google exclusions for all-day, cancelled, free, focus, out-of-office and working-location blocks. Handle self-declined events where reliably reported and keep tentative meetings eligible. Qualify picker identity by provider, account/calendar, and occurrence. Treat two source copies as candidates unless identity is proven. Preserve the CLI path and existing macOS series keys.
- [ ] **Google read-only pilot.** Add a provider under `Sources/TatlinKit/Calendar/` and an app-owned connection and credential flow under `Tatlin/Tatlin/`. Use one directly connected Google account for the first pass, independently of the macOS accounts. Before integrating, smoke-test Google Personal audience with a Desktop client in a signed sandbox build. Enable Calendar API for an authorized test project and scope access to `calendar.calendarlist.readonly` and `calendar.events.readonly`. Use the system browser, PKCE S256 and state, and an ephemeral loopback-only callback. If using the listener, verify the incoming-network entitlement in both the project and `scripts/release.sh` checks, then verify the signed export. Store refresh credentials in Keychain, clear locally and attempt revocation on Disconnect, and handle cancellation, revoked access, and refresh failures. Page through calendar and event results, expand recurring events, and apply the interval rule above. Keep the Cloud project and OAuth values out of the repository. Treat separate testing users, Workspace policy and public distribution as separate setup.
- [ ] **Matching and capture lifecycle.** In `Tatlin/Tatlin/AppModel.swift` and `EventPickerView.swift`, start capture before launching a bounded metadata lookup. Use a five-second initial lookup deadline, including Google authentication refresh and paging, and report a partial lookup explicitly. Serialize metadata changes on the main actor. Bind each result and picker action to both the session ID and its request token. Show which recording needs a decision if another has already started. A stale picker action or provider response for A must never update B. Dismissing the picker leaves the choice pending with a menu action to reopen it. Leave capture failure and recovery under the existing recorder rules.
- [ ] **Persist unresolved calendar conflicts.** Add optional, backward-compatible per-session metadata state in `Sources/TatlinKit/Session/Session.swift` and update `SessionStore.swift` and AppModel's enqueue/Resume paths. Keep unresolved conflicts outside the processing queue so they cannot block other recordings. Coordinate session metadata writes with recorder finalization. A decision arriving while Stop finalizes is merged into the latest session record after finalization. Persist match candidates until the conflict is resolved, then atomically save the selected event or custom/default name and clear the candidates. Resume routes known conflicts back to the choice and can process other recovered sessions under their timestamp title. An interrupted lookup may be retried explicitly against its saved start time with sources still allowed. Reject stale results after a decision. Keep scheduled event times separate from the capture timestamps. Retain the selected event's title, invitee hints, and IDs and times needed for display and grouping. Omit descriptions, locations, and join URLs from new app snapshots. Use the roster as a speaker-labeling hint and require audio evidence for attribution.
- [ ] **Apply late titles safely.** Reuse the meeting name input in `Tatlin/Tatlin/EventPickerView.swift` and coordinate accepted titles with capture finalization and the session's pipeline lease in `AppModel.swift`, `SessionStore.swift`, and `Sources/TatlinKit/Pipeline/BatchPipeline.swift`. Record a pending title before moving a file and make the operation retryable if interrupted. Stable session IDs, session directories, WAV names, and processing artifacts keep their existing paths. Rename title-bearing Markdown exports in place using the existing filename sanitizer and session ID suffix in `MarkdownComposer.swift`. Keep the assigned series folder and published series identity once the pipeline has assigned them. For an unchanged Tatlin-owned export, update the generated heading and title front matter without rerunning transcription or summarization. Use the existing destination coordination and export digest to protect externally edited notes and occupied filenames. If ownership, edits, or access prevent a safe rename, keep the existing file and surface the pending status. Update the export path and digest together and refresh Finder and Obsidian actions when they refer to that session, even if the rename finishes after a newer recording.

### Acceptance test

The macOS Calendar pane, selected-calendar lookup, session-specific naming and late Markdown rename are implemented for the first PR. Local arm64 Release build and all 116 package tests passed, including independent pending names and protection of an externally edited note. Signed live acceptance and Google-specific rows remain open.

The separate Google PR adds the direct API client, independent checklist, browser authorization, Keychain storage, and a loopback callback. The stacked branch passed the local arm64 Release build and all 118 package tests, including paginated lists, cancellation and time-boundary filters. Live Google consent, signed sandbox callback and Keychain acceptance require the pilot's Desktop OAuth client and account.

Run the deterministic cases first with a fixed clock, mocked Google responses and a disposable session store. Then use a signed sandbox build and temporary calendars with fake titles and synthetic invitee metadata. Use a short recording with identifiable audio markers and an isolated notes destination. Compress the example event times to minute-sized intervals for the live run. Authorize Google with the chosen pilot account and avoid sending invitations to real participants.

| Case | Expected result |
|---|---|
| Independent provider controls | Both lists scroll and their checkboxes work with the keyboard. Disabling macOS Calendar pauses its lookups and re-enabling it restores the prior selection. Checking or unchecking a Google calendar in one list leaves its counterpart in the other list as it was. |
| Empty selection, checked vs unchecked conflicts, and persistence | An unchecked meeting never appears in the picker or export. No event requests when every calendar is unchecked. Equal names in different accounts stay distinct. Relaunch preserves checked IDs; a disappearing ID does not select a replacement. |
| Single match per provider | Title, invitee hints, and scheduled times match the intended source. Shared read-access calendars can contribute visible event details. |
| Real conflict and boundary | Exercise both events in one calendar, two selected calendars, and across macOS and Google. Test the A/B example above at 10:20, 10:27 and 10:30. When the same calendar is exposed through two integrations, show source labels and require a choice if the copies cannot be safely identified as one. |
| Stop, another Start, and restart | Stop with a lookup in flight and with a picker open. Confirm audio finalizes at once and B can start while A awaits a choice. Delay A's response until B is recording. Exercise stale picker clicks and Quit/relaunch. Verify A and B have independent recordings, choices and notes. |
| Source failure and auth | Deny or revoke macOS permission, disconnect Google, expire an access token, simulate offline and slow Google, and return a visible match from only one enabled source. Verify the optional title field and that capture, processing, and export continue. No calendar sign-in prompt appears when starting recording. Verify Keychain persistence and reconnect in the signed sandbox. |
| Event shape and API response | Check recurring instances, moved exceptions, cancelled events, filtering, private/missing details, pagination and timezone offsets. Ensure timed events spanning the anchor match once and an event ending exactly at the anchor is excluded. |
| Audio and Markdown | For the overlap test, place markers before and after A's scheduled end and before Stop. Verify both recorded tracks, actual capture bounds and all markers. Check the exported title, scheduled times, and selected invitee hints. Verify no unselected invitee or calendar description leaks into the note, and no note is exported for an unresolved conflict. Confirm custom/default export has no roster. |
| Optional name and late rename | Leave the window open through Stop and confirm the timestamped note exports. Submit blank or whitespace and verify the timestamp remains. Submit real titles during recording, during processing, and after export. Check the final filename, heading, title front matter, receipt and Finder/Obsidian actions. Verify the audio, transcript, and generated notes body are preserved. Test a destination collision, a user-edited note, loss of vault access, relaunch during a pending rename, and naming recording A after recording B has exported. |

- [ ] Extend `Tests/TatlinKitTests/CalendarServiceTests.swift`, `SessionStoreTests.swift`, and `BatchPipelineTests.swift` for the decision table, race and recovery state, and export. Use fixtures for OAuth, pagination and calendar lookup so CI needs no real credentials.
- [ ] Open a PR for the Settings, macOS integration and shared matching flow, followed by a PR for direct Google integration. Run pinned package tests, synthetic audio replay and the arm64 Release build for both. Run the signed live acceptance test after both changes are integrated and record the results against the installed commit.

## Native macOS interface update · 13 December 2026

**Implementation plan approved.** Apply the [UI audit](research.md#tatlins-interface-on-macos-27--13-december-2026) in one focused PR. Target macOS 26.5 and use the native menu, Settings scene, grouped forms, and existing Tatlin icon. Test the refreshed appearance with Xcode 27 on macOS 27. The update covers presentation and the safety of UI actions. Device-independent capture and echo cleanup remain separate work.

### Implementation checklist

- [x] **Menu bar** — `Tatlin/Tatlin/MenuContentView.swift` and `Tatlin/Tatlin/TatlinApp.swift`. Keep the recording toggle, checkmark, and existing shortcuts. Give the menu-bar item a stable **Tatlin** accessible name with a state value. Use explicit status text for starting, recording, stopping, and notes ready. Show processing separately when a recording is active. Put the recording action first among enabled commands and let macOS choose which menu-item icons to display. Use the existing capture and queue state. Verify that Stop remains available after readiness changes and that a person can start a new recording while an earlier one processes.
- [x] **Settings navigation** — `Tatlin/Tatlin/SettingsView.swift`, `Tatlin/Tatlin/MenuContentView.swift`, and `Tatlin/Tatlin/OnboardingView.swift`. Define a typed selection for General, Models, Storage, and About, backed by one app preference. Ordinary Settings opens use the last pane. **Open Models…** selects Models, and **Open Vault Settings…** selects General, including when the window is already open. Use the existing Settings scene and the native open action. Give vault controls enough room for larger text and provide the full path as help and accessibility text when it truncates.

  ```swift
  @AppStorage("settingsPane") private var settingsPane: SettingsPane = .general
  @Environment(\.openSettings) private var openSettings

  Button("Open Models…") {
      settingsPane = .models
      openSettings()
  }
  ```

- [x] **Model readiness and removal** — `Tatlin/Tatlin/SettingsView.swift` and `Tatlin/Tatlin/ModelCatalog.swift`. Group rows by the existing required keys. Reuse catalog status and byte counts for labeled progress and give retryable errors room to wrap. Confirm **Remove Model…** in a native alert. Name the selected model and explain when removal blocks recording and requires another download. Keep Cancel as the safe choice. Disable removal during capture or queued and active processing, and recheck when the user confirms. Keep the existing download and deletion methods as the filesystem entry points.
- [x] **Recording storage** — `Tatlin/Tatlin/RecordingStorageView.swift` and `Sources/TatlinKit/Session/RecordingStorage.swift`. Expose the stored session date in the row and display it with localized formatting. Use a labeled low-space warning, a native empty state, and accessible names that identify the recording for Finder and removal actions. Keep the existing destructive confirmation and file eligibility checks. An I/O error should display as an error even if the list has no rows.
- [x] **First-run guide and supporting windows** — `Tatlin/Tatlin/OnboardingView.swift`, `Tatlin/Tatlin/EventPickerView.swift`, `Tatlin/Tatlin/SpeakerNamingView.swift`, and `Tatlin/Tatlin/AboutView.swift`. Derive the completion message from the catalog and the required permission states. If setup is incomplete, point to the missing permission or model and keep the guide dismissible and available in Settings. Calendar access remains optional. Check focus and wrapping in the meeting and speaker windows and fix issues found in those checks. Give each About link a name that identifies its destination.

### Verification checklist

- [ ] Run the existing package tests and arm64 Release build in hosted CI with Xcode 26.5. Build locally with Xcode 27.2 and smoke-test the updated native controls. Make a separate macOS 26.5 runtime check when that environment is available. Report build coverage and live coverage separately.
- [ ] Inspect light and dark appearances, Increase Contrast, Reduce Transparency, and larger system text. Verify Full Keyboard Access and VoiceOver for recording, opening each targeted Settings pane, setup, and row actions. Check long meeting names and vault paths, empty Storage, and missing, downloading, failed, and installed model states.
- [ ] Verify menu behavior while capture and processing overlap. Use disposable inputs and storage to exercise removal, cancellation with Escape, and the active-processing guard. Verify that the normal note export and Finder actions still reach the existing destination.
- [ ] Open a dedicated PR with before-and-after views and verification evidence. Record any runtime or accessibility checks that could not be exercised.

**Local verification, 13 December 2026.** The 114 package tests and the arm64 Release build passed with Xcode 27.2. On macOS 27.2.1, sandboxed copies with separate bundle identifiers showed the before and after setup completion screens and Models panes. The updated build reported incomplete setup, opened Models from setup while General was already open, reopened the last Settings pane via Command-Comma, displayed the empty Storage state, and exposed named About links in the accessibility tree. A blocked download showed labeled progress followed by Retry. The hosted check, macOS 26.5 runtime, alternate accessibility and appearance settings, installed-model removal, live capture overlap and real export still need verification.

## Recover speech across long pauses · 10 December 2026

Approved 10 December 2026. Use one PR based on current GitHub main. The [December repro](research.md#parakeet-on-recordings-with-long-pauses--10-december-2026) recovered speech on both original tracks after splitting at quiet intervals.

1. [x] In the Parakeet adapter, split its existing 16 kHz mono input at quiet gaps of at least two seconds, including long silence at the ends. Start with 50 ms RMS windows, a −60 dBFS gate and 400 ms of context. Keep short pauses within a decode range. Keep unbroken recordings on the existing decode path. If no active range is found in a nonzero file, preserve full-file decoding. Exact digital silence can yield an empty transcript without inference. Limit the change to ASR preprocessing.
2. [x] Keep the range planner independent of MLX so package tests can exercise it with synthetic samples. Use original sample indices to position each result for the existing microphone and system alignment. Preserve timestamp bounds and ordered results. Check cancellation between decoded ranges.

   ```swift
   let offset = Double(range.lowerBound) / Double(sampleRate)
   // Convert both sentence and word times to the original recording timeline.
   let start = offset + localStart
   let end = offset + localEnd
   ```

3. [x] In `Transcript.swift` and `BatchPipeline.swift`, version Parakeet's preprocessing in the transcription checkpoint separately from the model revision. On retry of prior sessions, regenerate transcription and dependent artifacts. Keep the existing rules protecting user-edited exports.
4. [x] Verify with synthetic tests for leading and trailing silence, two separated utterances, short pauses, a low-level signal and exact silence. Replay both complete December 10 tracks with the updated production adapter, then run the merged pipeline with a disposable copy of the session. Check the original time positions, the microphone and system labels, the blue-notebook decision, the Friday action item and the note checksum. Use the same Parakeet weights and summarizer. Keep recordings and transcripts local.
5. [x] Run the package suite and arm64 Release build. All 114 tests passed. The full offline replay regenerated both transcripts, preserved their source positions and speaker labels, and exported the expected decision and action item. The checksum matched.
6. [ ] Push a dedicated PR and merge once hosted checks pass. Archive and export from the merged commit with the Developer ID Application certificate. Verify the timestamp, hardened runtime, entitlements and installed signature. Replace the existing Tatlin bundle using a staged copy and keep the prior signed bundle for rollback. Launch the replacement.

## Personal release repair series

**Approved 9 December 2026.** Base each fix on current GitHub main after its predecessor lands. Use a separate branch, regression check and PR per row. Keep the approved summarizer and shipping Parakeet backend. Use the existing pilot to evaluate recognition separately. The deliverable is a Developer ID–signed Tatlin.app built from the integrated fixes and installed in /Applications.

| Order | Fix and primary code | Acceptance before integration |
|---|---|---|
| 1 | **Preserve vault notes.** In `MarkdownComposer` and `BatchPipeline.outputURL`, persist a session-specific destination and disambiguate series by stable identity. Leave legacy exports in place. On retry, compare the previously exported digest and preserve externally edited content, including when ownership of an old path is unknown. | Two dates with one title and two different series with colliding titles produce distinct notes. Re-run a session after editing its export. The edit survives. |
| 2 | **Recover interrupted capture.** In `SCStreamRecorder`, `SessionStore`, `AppModel` and the Quit path, persist interruption and discover usable partial audio on launch, including legacy sessions without a capture marker. Distinguish active recordings, empty sessions and repairable files. | Normal Quit drains the writer. Forced termination with readable audio offers recovery after relaunch. An empty file is never reported as a successful recording. |
| 3 | **Surface audio write failure.** Propagate write/conversion failures from the stream callbacks to the recorder; update write health only after successful appends. Finalize what was saved and expose an actionable error in the menu. | Inject a failing writer for each channel. A continued callback stream cannot leave a failed recording showing healthy. |
| 4 | **Serialize Stop and stream restarts.** Add a stopping state to `AppModel`; bind recorder callbacks and post-await state changes to their session/generation in `SCStreamRecorder`. | Repeated Stop, Start during Stop, and Stop during an in-flight route restart cannot discard the next session or restart the old one. |
| 5 | **Align mic and system capture clocks.** In `SCStreamRecorder` and `AudioFileWriter`, use one presentation-time origin, preserve delayed starts and gaps, and handle discontinuities on device changes. Keep earlier recordings readable. | Inject delayed first buffers, gaps and a route restart. Compare marker positions in both resulting WAVs to the input timeline. Repeat the marker test on the laptop. |
| 6 | **Handle silence in merged mode.** In `BatchPipeline` and the FluidAudio adapter, distinguish a no-speech result from a decoder or I/O failure. Preserve a usable single channel and explain missing audio. | Real-engine replay for mic-only and remote-only speech, both active and both silent. Preserve owner attribution and avoid invented notes on silence. |
| 7 | **Verify model downloads.** Pin production snapshots and digests in `ModelManifest`, complete the optional Voxtral tokenizer inventory, and update `ModelDownloader`, `ModelStore` and the CLI verification path. Reuse matching legacy files after verification. | Check missing, corrupt and valid assets. A valid installation can verify offline without downloading duplicate weights. |
| 8 | **Make readiness match actual engines.** Use the selected Parakeet, FluidAudio and Qwen configuration consistently in `ModelCatalog`, `MLEngineFactory` and onboarding. Prepare the diarizer in its intended cache and smoke-test actual loading. | A Voxtral-only ASR install stays incomplete. A fresh required-model installation and a disconnected relaunch can process the short replay without fetching anything. |
| 9 | **Publish resampling output atomically.** In `AudioResampler` and `BatchPipeline.resampled`, use a sibling temporary file and verify completeness/source identity before reuse. | Interrupt conversion and retry. The full audio survives, including when a partial legacy cache already exists. |
| 10 | **Resume from valid checkpoints.** In `SessionStore`, `BatchPipeline` and the menu Resume path, retain the earliest safe restart stage and the processing configuration. Invalidate dependent stages when input or settings change. | Interrupt each stage and compare with a fresh replay. Earlier sessions lacking provenance take a conservative restart path. |
| 11 | **Keep recurring-meeting state chronological.** In `BatchPipeline.loadSeriesContext` and state persistence, use prior sessions valid for that date and prevent an older retry from advancing or rolling back newer state. Surface state-write failures. | Process meetings out of order and rerun the oldest. Each receives only earlier context and the latest valid state survives. |
| 12 | **Expose the actual export destination.** Update `VaultBookmark` and `AppModel` to distinguish a chosen vault losing access from a session-only configuration. Offer the saved file and folder re-selection. | Revoke/move the selected folder and relaunch. Local data survives, and the UI explains exactly where it went. |
| 13 | **Manage recording storage.** In session settings, show actual on-disk usage, reveal session files, warn on low capacity and offer explicit cleanup with scope and confirmation. Default to keeping recordings. Document backup of raw audio, session metadata and edited exports. | Test low-space handling and cleanup in a disposable store. Active/recoverable sessions, models and external vault notes are protected from accidental deletion. |
| 14 | **Automate regression checks.** Add macOS CI for the pinned package tests, Release app build and a disposable fixture replay. Use local verified weights for the full offline acceptance run. | A fresh checkout reproduces checks; PRs expose build and regression failures. No credentials, real meetings or large weights enter CI artifacts. |
| 15 | **Sign and verify the actual distributable.** Update `scripts/release.sh`, its configuration and `BRINGUP.md`. Archive/export Release with the team's Developer ID Application identity, hardened runtime, timestamp and production entitlements. Verify the signed app, install it in /Applications and verify the installed copy. | Record source SHA, build version, signing identity, signature verification and installed app path. |

- [x] Fix 1 passed the full 95-test package suite, including a vault replay that retains a human edit and legacy note and separates meeting dates and series.

- [x] Fix 2 passed 96 package tests and the arm64 Release build. An abrupt writer exit reproduced a zero-length WAV header with samples on disk. Recovery tests check the repaired frame count, original bytes, active-session exclusion and empty-file handling. Live capture and Quit remain part of the laptop acceptance run.

- [x] Fix 3. Injected disk-full errors on each channel stop healthy write ticks, suppress subsequent writes, and surface the original error after finalization.

- [x] Fix 4. A shared Stop task drains the recorder once. Session and stream identity guard restart completion and callbacks. The stale-stream regression, 98 package tests and arm64 Release build passed.

- [x] Fix 5. All 99 tests and the arm64 Release build passed. Two real WAVs matched the expected sample positions after reversed delivery, gaps, overlap and a replacement timebase. The live laptop test captured three chirps. Matched-filter onsets were 4.55100, 5.50108 and 6.80158 seconds on system audio and 4.61358, 5.56067 and 6.86083 seconds on the microphone. The acoustic path lagged by 59–63 ms with a 3.3 ms spread. This checks relative timing over the short playback on the active route. A physical Bluetooth route change remains part of final laptop acceptance.

- [x] Fix 6 passed 101 tests and the arm64 Release build. Offline MLX Parakeet, FluidAudio and Qwen replay produced 9 owner spans for mic-only speech, 11 remote spans for system-only speech, and 20 spans with both active. Both-silent yielded zero spans, no action items, and no series state update. Regression tests also covered a missing channel and malformed audio.

- [x] Fix 7. Verified the existing 3 Parakeet files and 17 Qwen assets offline without downloading weights. Tests cover missing bytes, same-size corruption, verification receipts and valid legacy reuse. The optional Voxtral inventory includes its required tokenizer and loader-compatible fp16 conversion.

- [x] Fix 8. Downloaded the pinned diarizer into a disposable installation alongside the verified Parakeet and Qwen files. Two fresh processes with outbound TCP and UDP blocked each produced 20 aligned spans and exported notes through all seven stages. The readiness regression rejects a Voxtral-only install.

- [x] Fix 9. Cancellation preserved the previous output and a retry produced the full frame count. A pipeline replay replaced a legacy partial cache and regenerated it after the raw recording changed. All 105 package tests and the arm64 Release build passed.

- [x] Fix 10. Simulated a restart at every processing stage and compared the notes with a fresh replay. Output-only retries reused structured notes. Changed output language reran summarization, and a damaged merged-channel transcript or missing legacy provenance restarted transcription. All 107 tests passed.

- [x] Fix 11. Processed three meetings newest-first and retried the oldest. Each summary used only prior published context, and the latest vault state survived. A failed state write left output retryable without another summarization. All 109 tests passed.

- [x] Fix 12. A two-process macOS bookmark check detected a removed disposable vault after relaunch and retained its display path. The app persists the last output and fallback notice, offers Finder reveal and folder selection, and requests app-scoped bookmark access. All 109 tests and the arm64 Release build passed.

- [x] Fix 13. Verified low-space detection and scoped cleanup in a disposable store. Cleanup refused an unfinished meeting and a locked session, then removed only the selected completed meeting audio. Notes, model files and a symlink to an external file survived. All 110 tests and the arm64 Release build passed.

- [x] Fix 14. The workflow checks the pinned package tests, runs a disposable synthetic dual-channel fixture, and builds the arm64 Release app on macOS. Local validation passed 110 tests, the isolated fixture command and the Release build.

- [x] Fix 15. A local Release archive and Developer ID export produced Tatlin 1.0 (1). Strict signature verification passed for team 6TAUQFD29R, a secure timestamp, hardened runtime, sandbox, microphone, calendar, outgoing network, user-selected files and app-scoped bookmarks. The final installed copy will be built from the merged commit.

For export compatibility, the write decision should behave like `existingDigest == lastExportedDigest` before replacing a previous generated note. An unknown or changed digest preserves the existing file. For restart safety, the recorder rechecks the equivalent of `guard generation == activeGeneration else { ... }` after each suspended stream operation, releasing any obsolete stream.

### Signed-build acceptance

- [ ] On the integrated commit, run the full package suite, clean Release build, offline fixture replay and the regression cases above.
- [ ] Verify the Developer ID Application signing identity and its private key.
- [ ] Install the signed app in /Applications, verify the installed app and exercise signed-app permissions, offline onboarding, vault access after relaunch and two same-title exports in a disposable vault.
- [ ] On the meeting laptop, verify a real remote call with distinct mic and remote speech, delayed playback and overlap. Check interruption recovery, an AirPods route change and the end of one representative long meeting. Record which checks required the user’s actual hardware or meeting and their outcome.

## Model evaluation plan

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
