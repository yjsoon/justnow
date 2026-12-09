# Test Retention Policy

JustNow prunes its XCTest suite with the [minimal-risk-tests](https://github.com/gauravmm/g9k-skills/blob/master/skills/minimal-risk-tests/SKILL.md) method. This note holds the project-specific facts that method asks for. The payoff is maintenance cost: the full suite already runs in about 2.5 minutes in CI.

## Protected failure classes

Do not remove the only detection of these without listing the loss for the maintainer's approval:

- **Privacy:** owner-only storage permissions, backup exclusion, and no-content diagnostics (no query text, OCR text, frame IDs, or paths in logs).
- **Stored history:** loss or corruption of durable frames, metadata, or OCR data, including retention or pruning running while the overlay holds a snapshot.
- **Capture liveness and permission recovery:** capture must resume after the overlay, memory-pressure handling, and transient failures; recovery must not mistake every failure for revoked permission.
- **First-launch permission behavior:** the native TCC prompt resolves before app guidance appears.

Other classes, such as overlay presentation, navigation feel, copy, and prefetch performance, may be accepted as risks when the lost detection is named.

## Local rules

- Tests are app-hosted (`AppDelegate` skips normal startup under XCTest). They use synthetic images, injected temporary directories for `FrameStore`, `TextCache`, and `FrameBuffer`, and isolated or restored preferences. Never point a test at the live Application Support store.
- Pruning stays paused, and the overlay's payload lease stays held, while the overlay is open (see `JustNow/AGENTS.md`). Overlay lifecycle tests around the lease, pruning pause, and capture resume are protected under stored history and capture liveness.
- Validate on a Mac with Xcode: the affected test class with `-only-testing`, then the full suite, using the commands in [local development](local-development.md).

## Cross-file witnesses

Removed tests rely on these retained tests in other files. Do not prune or weaken them without rechecking the original removal.

| Witness | Covers removed test | Contract |
|---|---|---|
| `NativeSwiftUIValidationTests.testSearchCaretScrubRefocusAndSubmitWithoutActivatingWindow` | `OverlayTimelineTests.testRefocusingSearchPreservesItsFilterAndSelectedResult` | `focusSearch()` while searching re-requests focus and keeps the selection, query, scope and results. |
| `TimelineScrollDirectionTests.testNonFiniteDirectionInputIsRejected` | `OverlayTimelineTests.testScrollIgnoresNonFiniteDelta` | Non-finite scroll deltas never reach `OverlayViewModel.scrollBy`. |
| `FrameBufferTests.testHybridMissingActivePayloadReplacementReconcilesProjectionAndOCR`, `FrameBufferTests.testHybridMissingActivePayloadFailedReplacementReconcilesCommittedDeletion` | `HybridFrameRepositoryTests.testMissingDurableOnlyActivePayloadIsInvalidatedBeforeFreshCapture` | A missing durable-only active payload is caught as `fileNotFound`, its span is pruned and invalidated (also when the replacement insert fails), and capture continues. |
| `FrameBufferTests.testHybridClearFailureRetainsKnownStateAndNextCaptureSucceeds` | `HybridFrameRepositoryTests.testClearFailureKeepsSessionAndRAMUsableForNextCapture` | A durable clear failure leaves the hybrid repository's session and RAM state usable for the next capture. |
| `FrameBufferTests.testHybridPostJPEGFailureIsPublishedByLaterSessionCloseWithoutRewritingPayload` | `HybridFrameRepositoryTests.testNonTerminationCloseRetriesFirstAnchorAfterPostJPEGFailure` (close) | A non-termination close completes a pending promotion left by a post-JPEG failure, reuses the written payload, and publishes it to the timeline. |
| `FrameRepositoryTests.testPromotionRetriesAfterPostPayloadPreDatabaseFailureWithoutPhantomTimeline` | `HybridFrameRepositoryTests.testNonTerminationCloseRetriesFirstAnchorAfterPostJPEGFailure` (durable state) | Retrying a promotion whose JPEG was written but whose database step failed inserts the durable row and reuses the payload, without a phantom timeline entry before the retry. |
| `SearchTextLayoutTests.testDiacriticInsensitiveSearchResultsHighlightTheirMatchingWords` | `TextCacheTests.testDiacriticInsensitiveSearch`, `TextCacheTests.testSearchMatchesTokenPrefixes` | An all-ASCII query with a trailing prefix token (`"CAFE res"`) matches accented indexed text through the FTS path. |
| `ImageEncoderTests.testGenerateThumbnailPreservesAspectRatioWhenDownscaling`, `ImageEncoderTests.testGenerateThumbnailHandlesExtremeAspectRatios`, `FrameStoreTests.testSymlinkedThumbnailIsReplacedWithoutReadingExternalTarget` | `OverlayBackdropPerformanceTests.testBackdropThumbnailGenerationCapsImageSize` | Generated thumbnails remain capped at `ImageEncoder.thumbnailMaxSize`. (`testBackdropThumbnailGenerationPerformance` had no `.xcbaselines` and asserted nothing.) |

## Accepted losses

Removed tests whose narrow contract is not witnessed elsewhere, accepted by the maintainer:

- `SettingsContextTests.testRelaunchCallsInjectedAction`: one-line closure forwarder (`onRelaunch()`), trivial wiring outside protected failure classes.

## Candidate rules

Rules 1–5 came out of the OverlayTimelineTests pilot and were revised after its independent review. Rules 6–10 came out of round 2 (FrameBufferTests, FrameStoreTests, HybridFrameRepositoryTests). All are still candidates.

1. **In-app validation boundary.** A validation boundary's test can witness a callee's defensive guard only when a search confirms that the caller is the callee's sole caller, the input is produced in-process, and the guard protects no protected class. Guards on data read from disk, SQLite, ScreenCaptureKit, restored state or a legacy manifest keep their own witness. Example: the scroll monitor passes deltas through `TimelineScrollDirection.navigationDelta` and `TimelineScrollAccumulator.navigationStep` before `OverlayViewModel.scrollBy`, so the view model's NaN test was removed.
2. **Hosted native tests as witnesses.** A hosted AppKit/SwiftUI test counts as a witness when it cannot be skipped and asserts the same state after the same view-model call. Any assertion of the removed test that the witness does not cover is listed as an accepted loss, or added to the witness. Do not use this rule to claim durability or crash safety unless the witness reopens the store; in-process calls do not prove either.
3. **Clock-rollback normalisation (retired).** Reversed spans (`observedThroughAt < startedAt`) are rejected at the storage boundary (`CHECK(observed_through_at >= started_at)` in SQLite and `FrameRepositoryTests.testPromotionRejectsInvalidIdentityBoundsAndObservationCount`), so defensive `timelineSpanBounds` normalisation and its reversed-span consumer tests were removed.
4. **Performance-only contracts.** Only latency optimisations with a bounded fallback qualify as performance-only accepted losses. Example: image prefetch into the cost-limited full-image cache, where images still load on demand. This rule excludes memory bounds (cache costs, ring capacity, pressure trimming), disk growth and compaction, capture cadence and throttling, and anything that fails as unbounded growth or a stall. Keep a deliberate performance design that has a unique witness against an easy refactor, such as cached timeline decoration not being re-observed while scrubbing.
5. **Mutation evidence for redundancy.** From round 2 on, every redundancy claim needs a mutation that the named witness kills, run against the full suite so cross-file witnesses show up.
6. **Delegation fan-out tests.** A test that only checks that several calls are passed through (prune, flush, clear) can be removed when each call has its own witness. That witness goes through the same public entry point and asserts the effect, or the delegation call when the effect is internal to the repository. If one call has none, add a one-line assertion to an existing test on the same path instead of keeping the fan-out test. Example: `FrameBufferTests.testRepositoryReceivesRetentionPruneFlushAndClearDelegation`. Prune is witnessed through `updateRetentionPolicy`, and flush gained a call-count assertion in `testTerminationFlushRetriesPendingCloseWithOriginalReason`.
7. **Reopen tests witness live projections, not the reverse.** A test that reopens the store and asserts a projection can witness the live-only version only when both read the same projection over the same state. A live-only test never witnesses a reopen. Live-only ordering inputs, such as insertion order and tie-breaks between equal timestamps, keep their own witness (for example `testEqualTimestampLiveOrderMatchesReopenedDurableOrder`). Example: `testKnownDisplaysOrdersMostRecentFirst` → `testReopenPreservesLogicalRecencyDisplaysAndSearchTimestampForExtendedSpan`, since `knownDisplays` reads the same frames either way.
8. **Folding independent startup damage.** Tests that each damage one row of a store and expect the same startup reaction may be folded into one reopen. The folded test asserts on every damaged row and keeps one untouched control row. Each startup check must have at least one row that fails only that check, and the fold must still kill each original test's mutation. Example: the four `testStartupQuarantines…` tests became `testStartupQuarantinesInvalidPayloads`. Its corrupt and zero-length rows fail only decoding, and its length-mismatch row fails only the length check.
9. **Extreme input as the representative case.** A test that only swaps in an extreme input (such as a payload above a size budget) on an identical path may be folded by making the main test use that input, provided normal-size input is still covered elsewhere. Example: `testExactJPEGLargerThanObserverBudgetStillExtendsSpan` folded into `testExactJPEGExtendsActiveSameDisplaySpanWithoutAnotherPayload`.
10. **Layer witnesses must see the same failure.** A FrameBuffer-level test witnesses a repository-level failure test only when the failure is visible at the buffer level. If a stale copy stays readable from disk (a mirrored frame), the buffer test cannot detect RAM-side mistakes, so the repository test stays. Example: `HybridFrameRepositoryTests.testPruneFailureRetainsAndResolvesVolatileTimeline` was kept against `FrameBufferTests.testHybridPruneFailureLeavesFrameBufferTimelineAndRAMResolvable`.
