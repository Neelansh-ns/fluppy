# Documentation Updates: Pause/Resume Contract Change

| Field | Value |
|-------|-------|
| **Created** | 2026-02-05 |
| **Status** | Complete |
| **Affects** | `example/example.dart`, `lib/src/core/fluppy.dart`, `CHANGELOG.md` |
| **Related PR** | #15 (serialize upload cycles & fix pause detection) |

## Overview

PR #15 changed the pause/resume contract: pausing now throws `PausedException` through the upload future's await chain, and resuming creates a new future. Three documentation files need updating to reflect this breaking change.

## What's NOT Changing

- No code logic changes — purely documentation and example updates
- No test changes
- No pubspec version bump (that happens at release time)

---

## Phase 1: Fix `pauseResumeExample()` in example/example.dart

### File: `example/example.dart` (lines 224–240)

**Current** (broken with new contract):
```dart
Future<void> pauseResumeExample(Fluppy fluppy, String fileId) async {
  final uploadFuture = fluppy.upload(fileId);
  await Future.delayed(const Duration(seconds: 2));
  await fluppy.pause(fileId);
  print('Upload paused');
  await Future.delayed(const Duration(seconds: 1));
  await fluppy.resume(fileId);
  print('Upload resumed');
  await uploadFuture; // <-- throws PausedException now!
}
```

**Updated**:
```dart
Future<void> pauseResumeExample(Fluppy fluppy, String fileId) async {
  // Start upload — this future will throw PausedException if paused
  try {
    final uploadFuture = fluppy.upload(fileId);

    // Wait a bit then pause
    await Future.delayed(const Duration(seconds: 2));
    await fluppy.pause(fileId);
    print('Upload paused');

    // The original upload future throws PausedException
    await uploadFuture;
  } on PausedException {
    print('Upload paused — original future completed');
  }

  // Wait then resume — creates a new upload future
  await Future.delayed(const Duration(seconds: 1));
  await fluppy.resume(fileId);
  print('Upload resumed and completed');
}
```

---

## Phase 2: Update `resume()` dartdoc in fluppy.dart

### File: `lib/src/core/fluppy.dart` (line 241)

**Current**:
```dart
/// Resumes a paused upload.
Future<void> resume(String fileId) async {
```

**Updated**:
```dart
/// Resumes a paused upload.
///
/// When an upload is paused, the original upload future throws
/// [PausedException]. Calling resume starts a new upload cycle
/// that continues from where the previous one left off.
Future<void> resume(String fileId) async {
```

---

## Phase 3: Add CHANGELOG entry

### File: `CHANGELOG.md`

Add a new entry at the top for the upcoming version:

```markdown
## 0.3.1 - 2026-02-05

### Fixed

**Concurrent Upload Cycles from Rapid Pause/Resume**

- Serialized `start()` calls with `_activeOperation` tracking to prevent concurrent upload cycles
- Fixed `pause()` creating a fresh `CancelToken` that let zombie futures bypass cancellation
- Changed `_uploadParts()` for-loop to use `break` instead of `throw` to prevent orphaned futures
- Added paused state detection in `_throwIfCancelled()` and after `_activeOperation` await
- Added progress event guard to suppress straggling callbacks after pause/cancel

### Breaking

- Pausing an upload now throws `PausedException` through the upload future's await chain
- Resuming creates a new upload future (the original future is settled on pause)
- Code that awaits the upload future after pause must catch `PausedException`
```

---

## Success Criteria

- [ ] `example/example.dart` compiles and demonstrates correct pause/resume pattern
- [ ] `resume()` dartdoc explains the new contract
- [ ] CHANGELOG documents the breaking change and fixes
- [ ] `dart analyze` passes with no warnings
