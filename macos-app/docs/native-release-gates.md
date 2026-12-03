# Native release evidence (LC-017 / LC-020)

Default tests, dedicated pasteboard protocols, native target receipt, GUI/accessibility and performance are separate evidence levels.

Version tags trigger packaging and publication. The release workflow verifies the package checksums, signs the update manifest and checks the tag against the bundle version. Only the publishing job has write access and the update signing key.

Regression runs on pull requests to main or by manual dispatch. It uses a temporary store and a named pasteboard for the protocol suite, and uploads test results with passes, failures and skips.

## Authorized interactive Mac acceptance

Use an isolated build/data directory with synthetic text, rich text, transparent PNG, portrait image, multipage TIFF, file references and missing files. Do not use a maintainer's daily history. Record OS, architecture, build, display resolution/scaling and fixture identity.

Run report section 5.3's light/dark, standard/compact, 280/340/520-point matrix; hidden contents with Space/Command-I/VoiceOver and delayed OCR; deletion confirmation/cancel/Undo; queue replacement/retry/shortcut conflicts; Tab/Shift-Tab/IME; settings draft and permission round trips; file mutation/replacement/deletion and slow-volume previews. Validate actual target receipt separately from `commandSent`. This repository change does not provision or grant TCC access to an interactive machine.

## Performance cadence

When investigating performance, run the relevant B01–B09 scenarios on an authorized idle test Mac. Keep the same hardware/build/fixtures for comparisons; preserve raw samples and fixture scale. Existing `SystemBenchmarkTests` requires the complete fixture manifest/database and output variables documented in the review. Do not enable that gate with missing fixtures. `ThumbnailMemoryBenchmark` uses a hosted test process and must not be labeled as production-app RSS.

The new focused search sampler can be invoked with `LOCALCLIP_REVIEW_BENCHMARK=1`, `LOCALCLIP_REVIEW_BENCHMARK_OUTPUT=<absolute-json-path>` and `scripts/test.sh -c release --no-parallel --filter nativeSearchSamples`. It records 30 raw samples for 5,000 indexed and missing-index synthetic records. It is a storage-test-host benchmark, not GUI latency or a long-running memory test.

AX timing is opt-in through the existing timing setting: `ax_remember_focus`, `ax_focus_check`, and `show_history_submitted`. The last stage ends at window submission, not first-frame presentation. Use the GUI probe/Instruments for real first-frame p50/p95 and a controlled slow target before changing AX scheduling. Identity, focus and terminal safety checks remain intact.
