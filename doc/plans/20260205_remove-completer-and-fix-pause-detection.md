# Remove Completer & Fix Pause Detection in MultipartUploadController

| Field | Value |
|-------|-------|
| **Created** | 2026-02-05 |
| **Last Updated** | 2026-02-05 |
| **Status** | Draft |
| **Related PRs** | [#14](https://github.com/Neelansh-ns/fluppy/pull/14) (merged — fixed dangling exception via rethrow), [#12](https://github.com/Neelansh-ns/fluppy/pull/12) (open — removes Completer entirely) |

## Overview

After merging PR #14, the `Completer<UploadResponse>` in `MultipartUploadController` is now only used for success delivery — errors propagate through `rethrow`. This makes the Completer redundant indirection. This plan removes it entirely and fixes a pre-existing bug where `_throwIfCancelled()` can't detect paused state after `pause()` replaces the cancel token.

This plan cherry-picks the best ideas from PR #12 (by therohansanap), adapts them to work cleanly on top of the merged PR #14 fix, and makes deliberate decisions about the pause/resume API contract.

## Current State Analysis

### What Exists (main, post PR #14)

- `MultipartUploadController` uses `Completer<UploadResponse>` but only for success:
  - `_startUpload()` / `_resumeUpload()` call `_completer.complete(response)` on success
  - Errors propagate via `rethrow` (the PR #14 fix)
  - `cancel()` no longer touches the completer (the PR #14 fix)
- `start()` structure:
  ```dart
  await _startUpload();           // throws on error/cancel, returns on pause/success
  if (_state == UploadState.paused) throw PausedException();
  return _completer.future;       // only reached on success
  ```

### What's Redundant

The Completer only serves as a cache for the success response. After `_startUpload()` succeeds and calls `_completer.complete(response)`, `start()` returns `_completer.future` which immediately resolves. This can be replaced by:
1. Having `_startUpload()` return `UploadResponse` directly
2. Caching in a simple `UploadResponse? _result` field (for the "already completed" early return)

### Pre-Existing Bug: `_throwIfCancelled()` Can't Detect Pause

When `pause()` is called:
1. It sets `_state = UploadState.paused`
2. Cancels the current `_cancelToken` with `_pausingReason`
3. **Replaces** `_cancelToken` with a fresh `CancelToken()` for future resume

After step 3, `_throwIfCancelled()` checks the **new** token (not cancelled) and `_state` for cancelled only — it never checks for `paused`. This means any `_throwIfCancelled()` checkpoint hit between `pause()` and the DioException propagation won't detect the pause.

Currently masked because:
- DioException fires quickly from the cancelled HTTP request
- `_isPausingError()` catches it before `_throwIfCancelled()` matters

But it's a latent bug — if a non-HTTP operation (e.g., `createMultipartUpload` callback, `signPart` callback) is executing when pause happens, `_throwIfCancelled()` after it returns won't detect the pause.

### Key Discovery: `uploadFuture` Carry-Through is NOT Used by Fluppy Core

The `Fluppy.resume()` method creates a completely independent future chain via `uploader.resume().then().catchError()`. It does **not** rely on the original `uploadFuture` from `Fluppy._uploadFile()` carrying through pause cycles. The "carry-through" behavior is only tested at the `S3Uploader` level in tests.

## Desired End State

- No `Completer` in `MultipartUploadController`
- `_startUpload()` / `_resumeUpload()` return `UploadResponse` directly
- `start()` returns `UploadResponse` via direct `return await`
- `_throwIfCancelled()` detects paused state
- Clear pause contract: pause throws `PausedException`, resume starts a new future
- All existing tests pass (with minimal test updates for the new pause contract)
- `dart analyze` clean
- `dart test` all pass

**Success Criteria:**
- [ ] Completer removed, replaced with `UploadResponse? _result`
- [ ] `_startUpload()` and `_resumeUpload()` return `UploadResponse`
- [ ] `_throwIfCancelled()` detects paused state
- [ ] "cancel during first start" regression test still passes
- [ ] All existing tests pass
- [ ] `dart analyze` clean
- [ ] `dart test` all pass

## What We're NOT Doing

- Not changing `Fluppy` core (`lib/src/core/fluppy.dart`) — PR #12 adds an empty `catch (e)` in `upload()` which masks errors; we skip this
- Not changing `CancelledException` messages — cosmetic, out of scope
- Not changing `CancellationToken.throwIfCancelled()` in `types.dart` — cosmetic
- Not changing `s3_uploader.dart` — error propagation is transparent, no changes needed
- Not changing the pause/resume mechanism in `pause()` or `resume()` methods
- Not changing any retry logic

## Implementation

### Files to Modify

#### 1. `lib/src/s3/multipart_upload_controller.dart`

##### A. Replace Completer with `UploadResponse? _result`

**Before (line 38):**
```dart
final Completer<UploadResponse> _completer = Completer();
```

**After:**
```dart
UploadResponse? _result;
```

##### B. Simplify `start()` — direct return, no completer

**Before (lines 72-106):**
```dart
Future<UploadResponse> start() async {
  // If already completed, return the existing result
  if (_state == UploadState.completed && _completer.isCompleted) {
    return _completer.future;
  }

  if (_state == UploadState.cancelled) {
    throw CancelledException();
  }

  if (_uploadStarted) {
    // Resume: abort any pending operations and restart
    if (_cancelToken != null && !_cancelToken!.isCancelled) {
      _cancelToken!.cancel(_pausingReason);
    }
    _cancelToken = CancelToken();
    await _resumeUpload();

    // Check if paused after resume attempt
    if (_state == UploadState.paused) {
      throw PausedException();
    }
  } else {
    // First start
    _cancelToken = CancelToken();
    await _startUpload();

    // Check if paused after start attempt
    if (_state == UploadState.paused) {
      throw PausedException();
    }
  }

  return _completer.future;
}
```

**After:**
```dart
Future<UploadResponse> start() async {
  if (_state == UploadState.completed && _result != null) {
    return _result!;
  }

  if (_state == UploadState.cancelled) {
    throw CancelledException();
  }

  if (_uploadStarted) {
    if (_cancelToken != null && !_cancelToken!.isCancelled) {
      _cancelToken!.cancel(_pausingReason);
    }
    _cancelToken = CancelToken();
    return await _resumeUpload();
  } else {
    _cancelToken = CancelToken();
    return await _startUpload();
  }
}
```

**Why:** `_startUpload()` and `_resumeUpload()` now return `UploadResponse` directly (or throw). No need for post-await state checks — `PausedException` propagates naturally through the return type. No need for `_completer.future` — the response is returned directly.

##### C. Change `_startUpload()` return type and throw on pause

**Before (lines 152-192):**
```dart
Future<void> _startUpload() async {
  _state = UploadState.running;
  _uploadStarted = true;

  try {
    final result = await options.createMultipartUpload(file);
    // ... setup ...
    await _uploadParts();
    final response = await _completeUpload();

    _state = UploadState.completed;
    if (!_completer.isCompleted) {
      _completer.complete(response);
    }
  } catch (e) {
    if (_isPausingError(e)) {
      return;  // ← silent return on pause
    }
    if (_state != UploadState.cancelled) {
      _state = UploadState.error;
    }
    rethrow;
  }
}
```

**After:**
```dart
Future<UploadResponse> _startUpload() async {
  _state = UploadState.running;
  _uploadStarted = true;

  try {
    final result = await options.createMultipartUpload(file);

    file.s3Multipart.uploadId = result.uploadId;
    file.s3Multipart.key = result.key;
    file.s3Multipart.isMultipart = true;

    await _uploadParts();

    final response = await _completeUpload();
    _state = UploadState.completed;
    _result = response;
    return response;
  } catch (e) {
    if (_isPausingError(e)) {
      throw PausedException();  // ← explicit throw instead of silent return
    }
    if (_state != UploadState.cancelled) {
      _state = UploadState.error;
    }
    rethrow;
  }
}
```

**Why:**
- Returns `UploadResponse` directly — no completer indirection
- Caches in `_result` for the "already completed" early return in `start()`
- Throws `PausedException` on pause instead of returning silently. This is cleaner because:
  - `start()` no longer needs a post-await `if (_state == paused)` check
  - The pause exception propagates naturally through `return await _startUpload()`
  - The caller gets a clear signal that the operation was paused

##### D. Change `_resumeUpload()` return type

**Before (lines 195-244):**
```dart
Future<void> _resumeUpload() async {
  if (_state == UploadState.completed && _completer.isCompleted) {
    return;
  }
  // ... upload logic ...
  _state = UploadState.completed;
  if (!_completer.isCompleted) {
    _completer.complete(response);
  }
  // ... catch block ...
}
```

**After:**
```dart
Future<UploadResponse> _resumeUpload() async {
  if (_state == UploadState.completed && _result != null) {
    return _result!;
  }

  _state = UploadState.running;

  try {
    final existingParts = await options.listParts(
      file,
      ListPartsOptions(
        uploadId: file.s3Multipart.uploadId!,
        key: file.s3Multipart.key!,
        signal: _createCancellationToken(),
      ),
    );

    file.s3Multipart.uploadedParts.clear();
    file.s3Multipart.uploadedParts.addAll(existingParts);

    await _uploadParts();

    final response = await _completeUpload();
    _state = UploadState.completed;
    _result = response;
    return response;
  } catch (e) {
    if (_isPausingError(e)) {
      _state = UploadState.paused;
      throw PausedException();
    }
    if (_state != UploadState.cancelled) {
      _state = UploadState.error;
    }
    rethrow;
  }
}
```

##### E. Fix `_throwIfCancelled()` — add paused state detection

**Before (lines 644-657):**
```dart
void _throwIfCancelled() {
  if (_cancelToken?.isCancelled ?? false) {
    final error = _cancelToken!.cancelError;
    final errorString = error?.toString() ?? '';
    if (errorString == _pausingReason || errorString.contains(_pausingReason)) {
      throw CancelledException(_pausingReason);
    }
    throw CancelledException();
  }
  if (_state == UploadState.cancelled) {
    throw CancelledException();
  }
}
```

**After:**
```dart
void _throwIfCancelled() {
  if (_cancelToken?.isCancelled ?? false) {
    final error = _cancelToken!.cancelError;
    final errorString = error?.toString() ?? '';
    if (errorString == _pausingReason || errorString.contains(_pausingReason)) {
      throw CancelledException(_pausingReason);
    }
    throw CancelledException();
  }
  if (_state == UploadState.paused) {
    throw CancelledException(_pausingReason);
  }
  if (_state == UploadState.cancelled) {
    throw CancelledException();
  }
}
```

**Why:** After `pause()` replaces `_cancelToken` with a fresh one, the old token is gone. `_throwIfCancelled()` checks the new (non-cancelled) token and sees nothing. Adding `_state == UploadState.paused` catches this case. The thrown `CancelledException(_pausingReason)` will be detected by `_isPausingError()` and converted to `PausedException` in the catch block.

##### F. Remove `dart:async` import (if Completer was the only user)

Check if `Completer` was the only thing using the `dart:async` import. If so, remove it. (It may still be needed for other things — verify during implementation.)

#### 2. `test/s3_uploader_test.dart`

Two tests need updates to reflect the new pause contract:

##### A. "pause stops upload and waits for resume" (line 432)

The original `uploadFuture` will now throw `PausedException` instead of completing. The test needs to:
1. Expect `uploadFuture` to throw `PausedException`
2. `resumeFuture` still completes normally

**Before (line 484-486):**
```dart
// Both futures should complete successfully
await expectLater(uploadFuture, completes);
await expectLater(resumeFuture, completes);
```

**After:**
```dart
// Original upload future throws PausedException (pause = exception, resume = new future)
await expectLater(uploadFuture, throwsA(isA<PausedException>()));
await expectLater(resumeFuture, completes);
```

##### B. "resume throws PausedException if paused again during resume" (line 896)

The original `uploadFuture` now throws `PausedException` at the first pause, not at the end.

**Before (lines 930-961):**
```dart
final uploadFuture = uploader.upload(...);
await Future.delayed(const Duration(milliseconds: 50));
await uploader.pause(file);

// Start resume
final resumeFuture = uploader.resume(...);

// Pause again during resume
await Future.delayed(const Duration(milliseconds: 75));
await uploader.pause(file);

await expectLater(resumeFuture, throwsA(isA<PausedException>()));

final resumeFuture2 = uploader.resume(...);

await expectLater(resumeFuture2, completes);
await expectLater(uploadFuture, completes);  // ← this line
```

**After:**
```dart
final uploadFuture = uploader.upload(...);
await Future.delayed(const Duration(milliseconds: 50));
await uploader.pause(file);

// uploadFuture now throws PausedException immediately
await expectLater(uploadFuture, throwsA(isA<PausedException>()));

// Start resume (don't await — we'll pause during it)
final resumeFuture = uploader.resume(...);

// Pause again during resume
await Future.delayed(const Duration(milliseconds: 75));
await uploader.pause(file);

await expectLater(resumeFuture, throwsA(isA<PausedException>()));

final resumeFuture2 = uploader.resume(...);

await expectLater(resumeFuture2, completes);
// No uploadFuture expectation — it already threw PausedException above
```

Note: The `listParts` delay may need increasing from 150ms to 300ms to ensure reliable timing for the second pause.

##### C. "controller persists during pause and is removed on completion" (line 974)

**Before (lines 1025-1026):**
```dart
final uploadResponse = await uploadFuture;
final resumeResponse = await resumeFuture;
```

**After:**
```dart
// uploadFuture throws PausedException (pause = exception)
await expectLater(uploadFuture, throwsA(isA<PausedException>()));
final resumeResponse = await resumeFuture;
```

##### D. "distinguishes pause from real cancellation" (line 1251)

**Before (lines 1295-1296):**
```dart
await uploadFuture;
await resumeFuture;
```

**After:**
```dart
// uploadFuture throws PausedException, not CancelledException
await expectLater(uploadFuture, throwsA(isA<PausedException>()));
await resumeFuture;
```

### Files NOT Modified

- **`lib/src/core/fluppy.dart`** — PR #12 adds `catch (e) {}` in `upload()`. This is wrong — it would silently swallow errors from `_uploadFile()` which are already handled per-file. We skip this.
- **`lib/src/core/types.dart`** — PR #12 changes `CancelledException()` default message. Cosmetic, not needed.
- **`lib/src/s3/s3_uploader.dart`** — PR #12 changes `CancelledException()` messages in catch blocks. Cosmetic, not needed. Error propagation works the same regardless.

## Testing Strategy

### Updated Tests

| Test | Change |
|------|--------|
| `pause stops upload and waits for resume` | `uploadFuture` → `throwsA(PausedException)` |
| `resume throws PausedException if paused again during resume` | Await `uploadFuture` PausedException before starting resume |
| `controller persists during pause and is removed on completion` | `uploadFuture` → `throwsA(PausedException)` |
| `distinguishes pause from real cancellation` | `uploadFuture` → `throwsA(PausedException)` |

### Unchanged Tests (Must Still Pass)

| Test | What it verifies |
|------|-----------------|
| `cancel during first start does not produce unhandled async errors` | The PR #14 regression test |
| `controller removed on cancel` | Cancel cleanup |
| `controller removed on error` | Error cleanup |
| `resume continues from where it left off` | Resume with S3 state |
| `resume with all parts done skips upload` | Early exit |
| `resume creates new controller if lost` | App restart scenario |
| `prevents duplicate uploads from rapid pause/resume` | Race condition protection |
| All single-part upload tests | No regressions |
| All multipart upload tests | No regressions |
| All retry logic tests | No regressions |
| All temp credentials tests | No regressions |

### Verification Commands

```bash
dart analyze lib/src/s3/multipart_upload_controller.dart
dart test test/s3_uploader_test.dart
dart test test/fluppy_test.dart
dart test  # full suite
```

## Comparison: Our Plan vs PR #12

| Aspect | Our Plan | PR #12 |
|--------|----------|--------|
| Removes Completer | Yes | Yes |
| Adds `UploadResponse? _result` | Yes | Yes |
| `_startUpload()` returns `UploadResponse` | Yes | Yes |
| `_resumeUpload()` returns `UploadResponse` | Yes | Yes |
| Fixes `_throwIfCancelled()` pause detection | Yes | Yes |
| Changes `fluppy.dart` (adds empty catch) | **No** — masks errors | Yes |
| Changes `types.dart` CancelledException message | **No** — cosmetic | Yes |
| Changes `s3_uploader.dart` CancelledException messages | **No** — cosmetic | Yes |
| Based on PR #14 (merged fix) | Yes — built on top | No — predates it |
| `cancel()` touches completer | N/A (no completer) | N/A (no completer) |

## References

- **PR #14**: https://github.com/Neelansh-ns/fluppy/pull/14 (merged — the dangling exception fix)
- **PR #12**: https://github.com/Neelansh-ns/fluppy/pull/12 (open — Completer removal)
- **Dart Completer docs**: https://api.dart.dev/stable/dart-async/Completer-class.html
