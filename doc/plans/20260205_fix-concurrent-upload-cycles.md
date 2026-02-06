# Fix: Concurrent Upload Cycles from Rapid Pause/Resume

| Field | Value |
|-------|-------|
| **Created** | 2026-02-05 |
| **Status** | Complete |
| **Affects** | `MultipartUploadController` |

## Problem

Rapid pause/resume ("monkey testing") caused two critical bugs:

1. **Multiple UploadProgress 100% events** after the final resume
2. **404 errors** minutes after the upload URL was received — S3 returned "status code 404" on part uploads that happened after `completeMultipartUpload` had already been called

## Root Cause 1: Concurrent Upload Cycles

When the user pressed pause then resume quickly:

1. `upload()` calls `controller.start()` which runs `_startUpload()` → `_uploadParts()` → `Future.wait(futures)` — **cycle 1**
2. User pauses → `pause()` cancels `_cancelToken` and creates a **fresh** token
3. User resumes → `resume()` calls `controller.start()` which runs `_resumeUpload()` — **cycle 2**

Both cycles ran concurrently because `start()` didn't wait for the old cycle to finish. The old cycle's queued futures (waiting in the semaphore) would wake up, read the **new** non-cancelled `_cancelToken` field and `_state == running`, and proceed to upload — becoming zombie operations.

After cycle 2 called `completeMultipartUpload`, cycle 1's zombie futures tried uploading parts to URLs that no longer existed → **404**.

### Fix

Three changes in `MultipartUploadController`:

**a) Serialize `start()` calls with `_activeOperation` tracking**

```dart
Future<UploadResponse>? _activeOperation;

Future<UploadResponse> start() async {
  // ...
  if (_activeOperation != null) {
    // Cancel old token and wait for old cycle to fully settle
    if (_cancelToken != null && !_cancelToken!.isCancelled) {
      _cancelToken!.cancel(_pausingReason);
    }
    try { await _activeOperation; } catch (_) {}
    _activeOperation = null;
    // Re-check state...
  }
  _cancelToken = CancelToken(); // fresh token for new cycle
  _activeOperation = _uploadStarted ? _resumeUpload() : _startUpload();
  return await _activeOperation!;
}
```

**b) Don't create a fresh `CancelToken` in `pause()`**

Previously `pause()` replaced `_cancelToken` with a fresh one. This meant old futures that checked `_cancelToken?.isCancelled` would see the new non-cancelled token and continue running. Now `pause()` only cancels the existing token — old futures always detect it.

**c) Use `break` instead of `throw` in `_uploadParts()` for-loop**

The for-loop that spawns futures used to `throw` when it detected a pause. This bypassed `Future.wait(futures)`, orphaning already-spawned futures (unhandled async errors). Changed to `break` so we always reach `Future.wait` and cleanly await all spawned futures.

## Root Cause 2: Lost Pause During `await _activeOperation`

After fixing the concurrent cycles, a second bug emerged: pausing while `start()` was blocked on `await _activeOperation` was silently lost.

The sequence:

1. Upload running (cycle 1, token A)
2. User pauses → token A cancelled, `_state = paused`
3. User resumes → `resume()` sets `_state = running`, calls `start()`
4. `start()` sees `_activeOperation != null`, tries to cancel token A → **already cancelled, skipped**
5. `start()` blocks on `await _activeOperation` (waiting for cycle 1 to settle)
6. **User pauses again** → `pause()` sets `_state = paused`, tries to cancel token A → **already cancelled, skipped!**
7. `_activeOperation` settles. `start()` re-checks state for `completed` and `cancelled`... **but not `paused`**
8. Creates fresh token B, starts `_resumeUpload()` which sets `_state = running`
9. Upload runs to 100% — the pause from step 6 was completely lost

### Fix

Added paused state check after awaiting `_activeOperation`:

```dart
// Re-check state after old operation settled
if (_state == UploadState.completed && _result != null) return _result!;
if (_state == UploadState.cancelled) throw CancelledException();
if (_state == UploadState.paused) throw PausedException(); // <-- NEW
```

Also added a guard in `_emitAggregatedProgress()` to suppress straggling `onSendProgress` callbacks from Dio that fire between the cancel request and actual abort:

```dart
void _emitAggregatedProgress() {
  if (_state != UploadState.running) return; // <-- NEW
  // ...
}
```

## Files Changed

- `lib/src/s3/multipart_upload_controller.dart` — all fixes
- `test/s3_uploader_test.dart` — updated pause/resume tests for new contract (pause throws `PausedException` through the upload future)
- `test/integration/s3_integration_test.dart` — updated integration test for new pause contract

## Key Design Decisions

- **Pause throws `PausedException`** through the upload future's await chain. Resume creates a new future. This is cleaner than the old Completer approach where pause silently held the future open.
- **`_activeOperation` serialization** ensures at most one upload cycle runs at a time. No generation counters or per-cycle token passing needed.
- **`pause()` does not create a fresh token** — this is critical. If it did, old futures would read the new non-cancelled token via the shared `_cancelToken` field and continue as zombies.
