# Kairo iOS Instant Cold-Launch & Zero-Wait Conversation Experience

- **Status**: Approved for Implementation
- **Target Surface**: `apps/ios/EmberApp` (Kairo iOS Live Cloud)
- **Related Contracts**: ADR-0006 (Experience-First Device-Powered Runtime V2), `IOS_L2_LIVE_CONVERSATION_IMPLEMENTATION.md`, `apps/api/src/conversation/message-read-routes.ts`

---

## 1. Problem Statement

On every cold launch of Kairo iOS, the conversation window opens blank with a bare `ProgressView` spinner while waiting for multiple sequential network round trips to finish.

### Measured Root Causes in the Previous Implementation

1. **No local read-only transcript cache**:
   - `LiveConversationHostModel` initializes `profile = nil` and `snapshot = nil`.
   - `LiveConversationJournal` persists only the durable send outbox (`pending`, `turn`, `rejected`) and `consumerID`; no history messages or web evidence are stored on disk.
   - HTTP transport sets `cachePolicy = .reloadIgnoringLocalCacheData` everywhere.
2. **Serial full-history cold-start waterfall**:
   - `.task { await model.start() }` executes strictly in sequence:
     1. `bootstrap()` → Keychain read → optional `POST /v1/auth/session/refresh` → `GET /v1/me`
     2. `recoverAfterRelaunch()` → optional pending reconciliation / active turn poll → `load()`
     3. `load()` always paginates `GET /v1/conversations/{id}/messages?after=0&limit=100` from sequence `0` to the end of history (`O(N)` pages)
     4. `load()` then serially paginates `GET /v2/conversations/{id}/web-evidence?after=0&limit=100` before returning `ConversationSnapshot`
   - Until every single request completes, `snapshot` stays `nil`.
3. **Blocking UI and harsh loading transition**:
   - `ConversationTimelineView` renders a blank screen with a lone `ProgressView()` when `isLoading && timeline.isEmpty`.
   - The header briefly falls back to `"Kairo Cloud"` before `profile` resolves.
   - `isLoading == true` marks the composer busy, preventing immediate drafting/attachment interaction even though `send()` already awaits `startupReadinessTask`.
   - On transient offline cold start, the screen shows an empty canvas with an error card instead of letting the user read prior history.

---

## 2. Design Goals & Non-Negotiable Safety Invariants

### Product Experience Goals

- **Warm-cache cold launch (99% of daily opens)**: Frame 0 displays the user's conversation history anchored directly at the bottom, with the partner's real name and an interactive composer. Zero spinner, zero white flash, zero jump from top to bottom.
- **Fast delta reconciliation**: Revalidation fetches only messages and web evidence strictly newer than the cached cursor (`after = highestSequence`).
- **Apple-caliber motion choreography**: Any residual network latency is masked behind calm, organic visual cues—never a stark spinner.
- **Offline resilience**: Transient network/offline errors during cold launch preserve the readable cached transcript with a non-destructive top refresh banner.

### V2 Safety & Security Invariants (Unchanged)

1. **Cloud-authoritative identity & epoch fencing**: The local cache is strictly a read-only presentation cache. It never mints IDs, never modifies `LiveConversationJournal` outbox semantics, and never suppresses `transcript_epoch` fencing. If `GET /v1/me` reports a changed `conversationID` or `transcriptEpoch`, the cache is immediately discarded and replaced by a clean full fetch.
2. **Strict tenant/consumer isolation**: Every cached envelope is bound to `consumerID`. Synchronous cold-start hydration is **gated on an unfenced Keychain session** (`!fence.isArmed` and `storedSession.consumerID == cached.consumerID`). If no stored session exists, or the recovery fence is armed, or the consumer ID does not match, zero cached data is displayed.
3. **Complete logout & revocation erasure**: Explicit sign-out (`signOutCleanupHooks` + `clearOnLogout()`) and server-driven auth revocation (`401` / `403` / `requiresNewSignIn`) immediately remove the disk cache file, clear in-memory repository caches (`clearSnapshotCache()`), bump the repository's monotonic `cacheGeneration` fence (preventing any in-flight `await` from resurrecting cached data), and cancel startup hydration tasks.
4. **At-rest protection & backup exclusion**: Stored at `Application Support/<target.journalSubdirectory>/transcript-cache-v1.json` (preserving staging/custom-cloud isolation), written with `[.atomic, .completeFileProtectionUnlessOpen]` and `isExcludedFromBackup = true`.
5. **Fail-open cache corruption handling**: Unlike `LiveConversationJournal` (which fails closed to prevent duplicate POSTs), a corrupt or unreadable transcript cache file is safely discarded and treated as a cache miss.

---

## 3. Architecture (Three-Layer Solution)

### Layer 1: Encrypted Local Snapshot Cache (`LiveConversationSnapshotCache`)

- **File**: `apps/ios/EmberApp/Persistence/LiveConversationSnapshotCache.swift`
- **Schema (`schemaVersion = 1`)**:
  - `consumerID: UUID`
  - `agentID: UUID`, `agentDisplayName: String`
  - `conversationID: UUID`, `transcriptEpoch: Int`
  - `conversationCreatedAt: Date`, `conversationUpdatedAt: Date`
  - `highestSequence: Int`
  - `messages: [CachedMessage]` (bounded to latest **400** messages, sorted ascending by `sequence`, preserving all 6 `ConversationMessageKind` variants; if any cached message fails domain validation on load, the entire envelope fails open as a cache miss rather than leaving a sequence hole)
  - _Alpha scope trade-off_: Because warm delta sync resumes from `after = highestSequence`, messages older than the 400-message tail window are intentionally not re-fetched on subsequent warm launches until backward history pagination is introduced in a follow-up.
  - `webEvidenceByMessageID: [UUID: CachedWebEvidence]` (pruned to cached messages, re-validated via `WebSource.init` / `EmberInAppBrowserPolicy` on load)
  - `webEvidenceScannedThroughSequence: Int`
  - `hasConfirmedWebEvidenceEndpoint: Bool`
- **Synchronous warm-start path**:
  - During `LiveComposition.make(target:)`, if `!fence.isArmed` and `let session = try? store.load()`, call `snapshotCache.loadWarmStartSynchronously(for: session.consumerID)`.
  - Pass the resulting `LiveConversationWarmStart` into `LiveConversationHostModel.init`.
  - On Frame 0, `profile` and `snapshot` are already populated, `isLoading = false`, and the composer is immediately ready.

### Layer 2: Incremental Delta Sync & Non-Blocking Web Evidence Hydration

- **Incremental message cursor (`after = highestSequence`)**:
  - Backend `GET /v1/conversations/{id}/messages?after=<cursor>&limit=100` already enforces `sequence > after` in a single SQLite transaction and returns `next_after = lastMsg?.sequence ?? after`.
  - In `LiveConversationRepository`, maintain a bounded transcript cache state keyed by `(consumerID, conversationID, transcriptEpoch)`.
  - On `load()` / `recoverAfterRelaunch()`:
    - When `(consumerID, conversationID, transcriptEpoch)` matches the cached state, start pagination from `after = cached.highestSequence` instead of `0`, merge new messages monotonically, and persist the updated tail cache.
    - When `conversationID` or `transcriptEpoch` changes (or no cache exists), reset and paginate from `after = 0`.
- **Non-blocking Web Evidence hydration on startup**:
  - Split cold-start message loading from web-evidence hydration in `LiveConversationHostModel.start()`:
    1. Resolve `bootstrap()` + pending/turn reconciliation + delta messages (`recoverAfterRelaunch(includeWebEvidence: false)`), immediately updating `self.snapshot` and ending initial `isLoading`.
    2. Run `hydrateWebEvidence()` in parallel (`async let`) alongside `syncTasksFromCloud`, `syncCloudDeviceExecutorState`, and `refreshSchedulesAndMemoryCapabilities`.
    3. Persist the merged web evidence back into `LiveConversationSnapshotCache` so the next cold launch renders source cards at Frame 0 as well.

### Layer 3: Apple-Caliber Cold-Launch UI/UX Choreography

1. **Zero-jump bottom anchoring (`ConversationTimelineView`)**:
   - On iOS 18+, apply `.defaultScrollAnchor(.bottom, for: .initialOffset)` to the conversation `ScrollView`. Short conversations and empty states stay aligned naturally at the top, while multi-screen cached transcripts open directly at the newest message on Frame 0 with zero jump from top to bottom.
2. **Delayed subtle mascot sync breathing (Warm Launch)**:
   - Track `isSyncingInBackground` separately from `isLoading` (which now applies only when no transcript is available yet).
   - Apply a **300ms anti-flash threshold**: if background revalidation finishes in `< 300ms`, no sync indicator appears at all.
   - If sync exceeds `300ms`, pass `isSyncing: true` to `EmberCompanionAvatarView`, rendering a calm, slow luminous breathing aura (distinct from `isThinking`'s lively bounce) with zero blocking banners or spinners.
   - Timeline loading-to-content transitions animate smoothly via `.spring(response: 0.36, dampingFraction: 0.88)` keyed on `state.isLoading` (preserving `LazyVStack` scroll stability during streaming and incremental appends).
3. **Silky bubble shimmer skeleton (Cold Launch without Cache)**:
   - Replace the bare `ProgressView()` with `ConversationColdLaunchSkeletonView`:
     - **150ms anti-flash delay** so fast responses reveal real messages directly without flashing placeholders.
     - 4 softly rounded alternating user/Kairo bubble silhouettes with a gentle diagonal shimmer sweep (falling back to static soft opacity when `accessibilityReduceMotion` is enabled).
     - Smooth crossfade + subtle rise transition into the real timeline or empty state.
4. **Non-blocking composer & offline cache preservation**:
   - When cached history is visible, the composer stays fully usable immediately; submitting before background `bootstrap()` completes automatically awaits `startupReadinessTask`.
   - If cold-start revalidation fails transiently while cached history is displayed (and no unresolved pending outbox exists), retain the cached transcript and show a non-destructive top `refreshErrorMessage` banner with a Retry action.

---

## 4. Verification Plan

- **Unit Tests (L1/L2)**:
  - `LiveConversationSnapshotCacheTests`: round-trip all 6 message kinds + web evidence, consumer isolation mismatch rejection, bounded 400-message truncation, corrupt file fail-open recovery, `clear()` erasure, and file backup-exclusion metadata.
  - `LiveConversationInstantColdLaunchTests`:
    - Warm-start preloads `profile` + `snapshot` at `init` with `isLoading == false` before `start()` runs.
    - Cold launch with matching cache issues **delta** `GET /messages?after=<cachedSeq>` (never `after=0`) and merges newly arrived messages cleanly.
    - `transcript_epoch` change invalidates stale cache and performs full reload from `after=0`.
    - Offline/transient cold-start error preserves cached transcript and surfaces non-destructive `refreshErrorMessage`.
    - `401` / `accessDenied` / explicit `signOut()` wipes both memory and disk cache.
    - Unauthenticated / fenced session refuses to hydrate cached transcript.
- **Regression Verification**:
  - Run targeted existing suites (`LiveConversationRecoveryTests`, `LiveConversationSignOutAndCancellationTests`, `WebEvidenceSourcesTests`, `LiveConversationJournalTests`, `LiveV2StreamingConversationTests`, `LiveConversationHostTasksTests`, `ConversationTimelineScrollStateTests`, `ConversationInteractionRulesTests`) plus iOS build verification.
