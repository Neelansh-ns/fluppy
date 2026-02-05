# Fix Cancel-During-Upload Dangling Exception

| Field | Value |
|-------|-------|
| **Created** | 2026-02-05 |
| **Last Updated** | 2026-02-05 |
| **Status** | Draft |
| **Related PR** | [#13](https://github.com/Neelansh-ns/fluppy/pull/13) — identified the bug, but proposed fix breaks pause/resume |

## Overview

Fix an unhandled async error ("dangling exception") that occurs when `cancel()` is called
during an active multipart upload. The root cause is a Dart `Completer` timing issue where
`_completer.completeError()` fires before any listener is attached to `_completer.future`.

## Bug Discovery & Analysis

### Origin

PR #13 by **akshay-v9** identified that cancelling an upload produces a dangling exception.
Their proposed fix (removing `await` from `_startUpload()`) solves the cancel issue but
**breaks the pause/resume mechanism** entirely. This plan provides a correct fix that
addresses the root cause without introducing regressions.

### Root Cause — Dart Completer Timing

The `MultipartUploadController` uses a `Completer<UploadResponse>` to track upload
completion. The bug is a race condition between error delivery and listener attachment:

```
Timeline (current buggy code):

1. start() calls  →  await _startUpload()     [start() is blocked here]
2. External call  →  cancel()
3. cancel() runs:
   - _state = cancelled
   - _cancelToken.cancel()
   - _completer.completeError(CancelledException())  ← schedules microtask M1
4. Microtask M1:  error delivered to _completer.future
                  NO listener attached  →  UNHANDLED ASYNC ERROR  ← THE BUG
5. _startUpload() catches cancel, returns
6. await _startUpload() unblocks in start()
7. start() returns _completer.future  →  listener attached (too late!)
```

The error is delivered to the Completer's future at step 4, but the listener (the caller
awaiting `start()`) isn't attached until step 7. Dart reports this as an unhandled error
to the current Zone.

### Why Option A (Moving completeError to _startUpload) Also Fails

Simply moving `_completer.completeError()` from `cancel()` into `_startUpload()`'s catch
block does NOT fix the timing:

```
1. _startUpload() catch block calls _completer.completeError(e)  ← schedules microtask M1
2. _startUpload() returns                                         ← schedules microtask M2
3. Microtask M1: error delivered, NO listener  →  UNHANDLED ERROR  ← SAME BUG
4. Microtask M2: await _startUpload() unblocks
5. start() returns _completer.future → listener attached (still too late)
```

The `completeError` microtask is always scheduled BEFORE the `await` unblock microtask.

### Why PR #13's Fix (Removing await) Breaks Pause

Without `await _startUpload()`, `start()` returns `_completer.future` immediately. This
means:

1. The pause check at lines 100-102 becomes **dead code** (`_state` is always `running`)
2. If paused, `_startUpload()` catches the pause error and returns — but `_completer`
   is **never completed** (not with success, not with error)
3. The caller awaits `_completer.future` which **hangs forever**
4. `PausedException` is **never thrown**, breaking the entire pause/resume lifecycle

## Current State Analysis

### What Exists

- `MultipartUploadController` (`lib/src/s3/multipart_upload_controller.dart`)
  - Uses `Completer<UploadResponse>` for BOTH success and error delivery
  - `cancel()` completes the completer with error directly (line 143-145)
  - `_startUpload()` catches errors and completes the completer (lines 178-181)
  - `_resumeUpload()` catches errors and completes the completer (lines 229-232)

### What's Broken

- `cancel()` during first `_startUpload()` produces unhandled async error
- `cancel()` during `_resumeUpload()` has the same timing issue
- Any `_completer.completeError()` called from within `_startUpload()`/`_resumeUpload()`
  has the same timing issue (error delivered before listener attached)

### Key Discoveries

- `_completer.future` is ONLY returned at `start():105` — on the success/completion path
- For errors, `start()` currently returns `_completer.future` (already errored), but the
  error was delivered before the return, causing the unhandled error
- Nobody outside `start()` ever directly awaits `_completer.future`
- The completer is only needed for **success delivery** — errors can propagate through
  the normal `await` chain via rethrow

### Regression Test (Already Added)

A test has been added that reproduces the bug:
`test/s3_uploader_test.dart` — "cancel during first start does not produce unhandled async errors"

```
$ dart test --name "cancel during first start"
Expected: empty
  Actual: [CancelledException:CancelledException: Operation was cancelled]
```

## Desired End State

Error propagation uses the normal Dart `await`/`throw` chain instead of the Completer.
The Completer is reserved exclusively for success delivery. Cancel and error exceptions
propagate through `rethrow` from `_startUpload()`/`_resumeUpload()` → `start()` → caller.

**Success Criteria:**
- [ ] Test "cancel during first start does not produce unhandled async errors" passes
- [ ] All existing tests pass (including pause/resume, cancel, controller lifecycle)
- [ ] No unhandled async errors in any cancel scenario
- [ ] Pause/resume behavior unchanged
- [ ] `dart analyze` clean
- [ ] `dart test` all pass

## Fix Design

### Principle: Separate Success and Error Delivery Channels

| Outcome | Current (Buggy) | Fixed |
|---------|-----------------|-------|
| **Success** | `_completer.complete(response)` | `_completer.complete(response)` (unchanged) |
| **Cancel** | `_completer.completeError(CancelledException())` | `rethrow` through `await` chain |
| **Error** | `_completer.completeError(e)` | `rethrow` through `await` chain |
| **Pause** | return normally / throw `PausedException` | unchanged |

### Error Flow After Fix

```
Cancel during first start:
1. start() calls await _startUpload()
2. cancel() sets state + cancels token (does NOT touch completer)
3. _startUpload() catches cancel → rethrows CancelledException
4. await _startUpload() in start() throws CancelledException
5. start() propagates error to caller (upload())
6. upload() catches, removes controller, rethrows to user code
7. Completer stays incomplete (GC'd with controller) — NO dangling error

Cancel during resume:
1. start() calls await _resumeUpload()
2. cancel() sets state + cancels token
3. _resumeUpload() catches cancel → rethrows CancelledException
4. Same propagation as above

Error during upload:
1. _startUpload() catches network error → sets state to error → rethrows
2. start() propagates via await chain → caller gets the error
3. Completer stays incomplete (available for retry via resume)

Cancel while paused (no operation running):
1. cancel() sets state only (no operation to catch it)
2. Nobody is awaiting anything — no issue
3. Next start() call checks _state == cancelled → throws immediately
```

## What We're NOT Doing

- Not changing the pause mechanism (it works correctly via return + state check)
- Not changing the success path (Completer.complete still used for success)
- Not changing `_throwIfCancelled()` or `_isPausingError()` logic
- Not changing the `S3Uploader` layer — error propagation is transparent
- Not changing the `Completer` type (no `Completer.sync()`)

## Implementation

### Files to Modify

#### 1. `lib/src/s3/multipart_upload_controller.dart`

Three methods need changes:

##### `cancel()` — Remove completer error completion

**Before:**
```dart
void cancel() {
  if (_state == UploadState.completed) {
    return;
  }

  _state = UploadState.cancelled;
  _cancelToken?.cancel();

  if (!_completer.isCompleted) {
    _completer.completeError(CancelledException());  // ← REMOVE
  }
}
```

**After:**
```dart
void cancel() {
  if (_state == UploadState.completed) {
    return;
  }

  _state = UploadState.cancelled;
  _cancelToken?.cancel();

  // Don't complete the completer here. The running async operation
  // (_startUpload/_resumeUpload) will detect the cancellation via
  // _throwIfCancelled() and rethrow CancelledException through the
  // normal await chain in start().
}
```

##### `_startUpload()` catch block — Rethrow instead of completing completer

**Before:**
```dart
} catch (e) {
  if (_isPausingError(e)) {
    // This is a pause, not an error - wait for resume
    return;
  }

  _state = UploadState.error;
  if (!_completer.isCompleted) {
    _completer.completeError(e);
  }
}
```

**After:**
```dart
} catch (e) {
  if (_isPausingError(e)) {
    // This is a pause, not an error - wait for resume
    return;
  }

  // For cancel: state was already set by cancel().
  // For other errors: set state to error.
  if (_state != UploadState.cancelled) {
    _state = UploadState.error;
  }

  // Rethrow so the error propagates through the await chain in start()
  // to the caller. This avoids the Completer timing issue where
  // completeError() delivers the error before any listener is attached.
  rethrow;
}
```

##### `_resumeUpload()` catch block — Rethrow instead of completing completer

**Before:**
```dart
} catch (e) {
  if (_isPausingError(e)) {
    _state = UploadState.paused;
    throw PausedException();
  }

  _state = UploadState.error;
  if (!_completer.isCompleted) {
    _completer.completeError(e);
  }
}
```

**After:**
```dart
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
```

### Files NOT Modified

- `start()` — No changes needed. Errors from `await _startUpload()`/`await _resumeUpload()`
  propagate naturally through the async method. `return _completer.future` is only reached
  on success.
- `S3Uploader.upload()` / `S3Uploader.resume()` — Already has try/catch for all error types.
  The error propagation is transparent to this layer.
- `pause()` / `resume()` — Unchanged.

## Testing Strategy

### Regression Test (Already Added)

```
test: 'cancel during first start does not produce unhandled async errors'
file: test/s3_uploader_test.dart (Controller Lifecycle group)
```

This test:
1. Starts a multipart upload with slow `createMultipartUpload` (200ms)
2. Cancels at 50ms (while `_startUpload` is awaiting)
3. Uses `runZonedGuarded` to capture zone errors
4. Asserts `CancelledException` propagates through normal `await` chain
5. Asserts NO errors leak to the zone

**Currently fails** (proves the bug). Must pass after the fix.

### Existing Tests to Verify

All these must continue to pass:

| Test | What it verifies |
|------|-----------------|
| `pause stops upload and waits for resume` | Pause/resume lifecycle |
| `resume continues from where it left off` | Resume with S3 state |
| `controller persists during pause and is removed on completion` | Controller lifecycle |
| `controller removed on cancel` | Cancel cleanup |
| `controller removed on error` | Error cleanup |
| `distinguishes pause from real cancellation` | Pause vs cancel distinction |
| `resume throws PausedException if paused again during resume` | Double-pause handling |
| `cancel aborts multipart upload` | Server-side abort |
| All single-part and multipart upload tests | No regressions |

### Verification Command

```bash
dart test test/s3_uploader_test.dart
dart test test/fluppy_test.dart
```

## References

- **PR #13**: https://github.com/Neelansh-ns/fluppy/pull/13
- **Dart Completer docs**: https://api.dart.dev/stable/dart-async/Completer-class.html
- **Dart microtask scheduling**: Errors from `Completer.completeError()` are delivered
  asynchronously via microtask. If no listener is attached when delivered, the error is
  reported as unhandled to the current Zone.
