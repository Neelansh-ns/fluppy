library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'types.dart';
import 'events.dart';
import 'uploader.dart';

part 'fluppy_file.dart';

/// How a queued file starts once it gets a slot.
enum _Start {
  /// Call [Uploader.upload]: a new upload, an upload(id), a retry, or a
  /// restart when the uploader cannot resume.
  upload,

  /// Call [Uploader.resume]: continue a paused upload.
  resume,
}

/// One request to start a file, from the moment it is queued until it is
/// withdrawn or its run ends. Callers asking for the file meanwhile share it.
final class _Entry extends LinkedListEntry<_Entry> {
  _Entry(this.fileId, this.start, {required this.restart, required this.fromResume, this.ready = true});

  /// The file this request is for.
  final String fileId;

  /// Which uploader call starts the file.
  final _Start start;

  /// The file ran before (retry, resume, or upload(id) of a paused file), so
  /// the uploader may hold state that removing the file should abort.
  final bool restart;

  /// Queued by resume(): pause() puts the file back to paused.
  final bool fromResume;

  /// False while resume() resets the uploader's state for a restart.
  bool ready;

  final Completer<void> _done = Completer<void>();

  /// Completes, normally and once, when the entry is withdrawn or its run ends.
  Future<void> get done => _done.future;

  void settle() {
    if (!_done.isCompleted) _done.complete();
  }
}

/// The main Fluppy class that orchestrates file uploads.
///
/// Example usage:
/// ```dart
/// final fluppy = Fluppy(uploader: S3Uploader(options: ...));
///
/// // Add files
/// final file = fluppy.addFile(FluppyFile.fromPath('/path/to/file.mp4'));
///
/// // Listen to events
/// fluppy.events.listen((event) => print(event));
///
/// // Upload
/// await fluppy.upload();
/// ```
///
/// ## Concurrency
///
/// Each instance owns one first-in, first-out queue. [upload], [retry] and
/// [resume] put files on it; a file starts when fewer than [maxConcurrent]
/// files are in flight. You can call [upload] as often as you like, for
/// example once after every [addFile], and the limit still holds.
class Fluppy {
  /// The uploader implementation to use.
  final Uploader uploader;

  /// The most files this instance uploads at once.
  ///
  /// A file counts from the moment its [Uploader.upload] or [Uploader.resume]
  /// call starts until the future it returned settles, however the upload
  /// was started: [upload], `upload(fileId)`, [retry] or [resume]. Other
  /// files wait in a first-in, first-out queue for a slot.
  ///
  /// The limit is per instance. Parts within a file are limited by the
  /// uploader (for example `S3UploaderOptions.maxConcurrentParts`), so the
  /// most requests in flight is `maxConcurrent` times the per-file limit.
  ///
  /// Pausing, cancelling or removing a file frees its slot once the
  /// uploader's future settles, so uploaders must settle that future
  /// after [Uploader.pause] or [Uploader.cancel].
  ///
  /// Must be at least 1. Defaults to 6.
  final int maxConcurrent;

  /// Files in the upload queue.
  final Map<String, FluppyFile> _files = {};

  /// Cancellation tokens for running uploads.
  final Map<String, CancellationToken> _cancellationTokens = {};

  /// Files waiting for a slot, oldest first.
  ///
  /// A map literal keeps insertion order, so this is the FIFO queue, and
  /// keying by file id makes repeated requests for a file share one entry.
  final Map<String, _Entry> _queue = {};

  /// The entries of [_queue], oldest first. A linked list, because the
  /// pump takes from the front: a map would leave a run of removed slots
  /// there that every pump scans again, quadratic in the batch size.
  final LinkedList<_Entry> _order = LinkedList<_Entry>();

  /// Files with an [Uploader.upload] or [Uploader.resume] call in flight.
  ///
  /// Never holds more than [maxConcurrent] files.
  final Map<String, _Entry> _running = {};

  /// Event stream controller.
  final StreamController<FluppyEvent> _eventController = StreamController<FluppyEvent>.broadcast();

  /// Whether [_pump] is on the stack (an uploader that throws synchronously
  /// releases its slot from inside the pump's loop).
  bool _pumping = false;

  /// Whether the instance had unfinished files (uploading, waiting or
  /// paused) at the end of the last pump.
  bool _busy = false;

  /// The attempt each file is on: a number from [_attemptSeq], new each
  /// time the file is put on the queue. [cancel] and [pause] compare it
  /// across their await, to leave a newer attempt alone. Numbers are never
  /// reused, so a removed file's entry can go.
  final Map<String, int> _attempts = {};
  int _attemptSeq = 0;

  /// Set by [dispose]: nothing new starts.
  bool _disposed = false;

  /// Creates a new Fluppy instance.
  ///
  /// [uploader] - The uploader implementation (e.g., S3Uploader).
  /// [maxConcurrent] - The most files uploaded at once by this instance
  /// (default: 6). See [maxConcurrent]. Throws a [RangeError] if below 1.
  Fluppy({
    required this.uploader,
    this.maxConcurrent = 6,
  }) {
    if (maxConcurrent < 1) {
      throw RangeError.range(maxConcurrent, 1, null, 'maxConcurrent', 'must be at least 1');
    }
  }

  /// Stream of upload events.
  ///
  /// Listen to this stream to receive notifications about upload progress,
  /// completion, errors, etc.
  Stream<FluppyEvent> get events => _eventController.stream;

  /// All files in the queue.
  List<FluppyFile> get files => _files.values.toList();

  /// Files waiting to be uploaded, including files waiting for a slot.
  List<FluppyFile> get pendingFiles => _files.values.where((f) => f.status == FileStatus.pending).toList();

  /// Files currently being uploaded.
  List<FluppyFile> get uploadingFiles => _files.values.where((f) => f.status == FileStatus.uploading).toList();

  /// Files that completed successfully.
  List<FluppyFile> get completedFiles => _files.values.where((f) => f.status == FileStatus.complete).toList();

  /// Files that failed.
  List<FluppyFile> get failedFiles => _files.values.where((f) => f.status == FileStatus.error).toList();

  /// Files that are paused.
  List<FluppyFile> get pausedFiles => _files.values.where((f) => f.status == FileStatus.paused).toList();

  /// Whether any file is uploading or waiting for a slot.
  bool get isUploading => _running.isNotEmpty || _queue.isNotEmpty;

  /// Gets a file by ID.
  FluppyFile? getFile(String id) => _files[id];

  /// Adds a file to the upload queue.
  ///
  /// Returns the file with a unique ID assigned. The file does not start
  /// until [upload] is called.
  FluppyFile addFile(FluppyFile file) {
    _files[file.id] = file;
    _emit(FileAdded(file));
    return file;
  }

  /// Adds multiple files to the upload queue.
  List<FluppyFile> addFiles(List<FluppyFile> files) {
    return files.map(addFile).toList();
  }

  /// Removes a file from the queue.
  ///
  /// If the file is uploading, it is cancelled first. If it is waiting for
  /// a slot, it never starts. Either way, its slot passes to the next file.
  Future<void> removeFile(String fileId) async {
    final file = _files[fileId];
    if (file == null) return;

    final queued = _queue[fileId];
    if (file.status == FileStatus.uploading || (queued != null && queued.restart)) {
      // Abort the upload, or what an earlier attempt left with the uploader.
      await cancel(fileId);
      // Another removeFile() finished during the await.
      if (_files[fileId] != file) return;
    }

    _files.remove(fileId);
    _attempts.remove(fileId);
    _unqueue(fileId)?.settle();
    _emit(FileRemoved(file));
    _pump();
  }

  /// Starts uploading files, at most [maxConcurrent] at a time.
  ///
  /// Without [fileId], queues every pending file. With [fileId], queues that
  /// file if it is pending or paused (a paused file restarts with
  /// [Uploader.upload]; use [resume] to continue it).
  ///
  /// Files join this instance's one first-in, first-out queue, so calls can
  /// overlap: calling `upload()` after each [addFile], while other files
  /// are uploading, is fine. A file already waiting or uploading is not
  /// started twice.
  ///
  /// Returns when every file this call covers has settled: completed,
  /// failed, paused, cancelled or removed.
  ///
  /// ```dart
  /// fluppy.addFile(first);
  /// final batch = fluppy.upload();
  ///
  /// // Later, while `first` is still uploading:
  /// fluppy.addFile(second);
  /// await fluppy.upload(); // `second` waits for a slot, then uploads
  /// ```
  Future<void> upload([String? fileId]) {
    if (_disposed) return Future.value();
    if (fileId != null) {
      final file = _files[fileId];
      if (file == null) return Future.value();
      final queued = _queue[fileId];
      if (queued != null) return queued.done;
      if (file.status == FileStatus.pending || file.status == FileStatus.paused) {
        return _request(fileId, _Start.upload, restart: file.status == FileStatus.paused);
      }
      // Uploading: settle with the running upload.
      return _running[fileId]?.done ?? Future.value();
    }

    final pending = pendingFiles;
    if (pending.isEmpty) {
      // Nothing to start. As in 0.4.0, an idle instance reports that
      // everything is done: once, if this is also the moment it became idle
      // (a cancel() of the last paused file has not pumped yet).
      if (!isUploading && !_checkIdle()) _emitAllUploadsComplete();
      return Future.value();
    }
    // Queue them all, then start: one pump sees the whole batch, so the
    // instance cannot look idle between two of its files.
    final entries = [
      for (final file in pending) _enqueue(file, _Start.upload, restart: false, fromResume: false),
    ];
    _pump();
    return Future.wait([for (final entry in entries) entry.done]);
  }

  /// Pauses an upload.
  ///
  /// Works on an uploading file, and on a file whose [resume] is still
  /// waiting for a slot: that file goes back to paused without starting.
  /// A file waiting for a slot after [upload] or [retry] is not paused
  /// (returns false); use [cancel] or [removeFile] for it.
  ///
  /// The paused file's slot passes to the next file once the uploader's
  /// future settles.
  ///
  /// Returns true if the file is now paused, false otherwise.
  Future<bool> pause(String fileId) async {
    final file = _files[fileId];
    if (file == null) return false;

    // Only a resume() can be paused before it starts: it goes back to
    // paused. A file waiting for its upload has nothing to pause.
    if (_queue.containsKey(fileId)) return _pauseQueuedResume(fileId);

    if (file.status != FileStatus.uploading) return false;

    if (!uploader.supportsPause) return false;

    // The attempt this call pauses. One queued while the uploader is
    // pausing (by a retry() after this run failed) is newer, not this one.
    final attempt = _attempts[fileId];

    // First, mark the file as paused in the uploader
    final paused = await uploader.pause(file);
    if (!paused) return false;

    if (_attempts[fileId] != attempt) return false;

    if (file.status == FileStatus.uploading) {
      // Cancel the token to abort in-flight operations
      _cancellationTokens[fileId]?.cancel();
      _updateStatus(file, FileStatus.paused);
      _emit(UploadPaused(file));
    }

    return file.status == FileStatus.paused;
  }

  /// Puts a file whose [resume] is waiting for a slot back to paused.
  /// Returns false if the file is waiting for anything else.
  bool _pauseQueuedResume(String fileId) {
    final queued = _queue[fileId];
    final file = _files[fileId];
    if (queued == null || file == null || !queued.fromResume) return false;
    _unqueue(fileId);
    _updateStatus(file, FileStatus.paused);
    queued.settle();
    _pump();
    return true;
  }

  /// Resumes a paused upload.
  ///
  /// Queues the file to continue with [Uploader.resume] and returns. It
  /// starts at once if a slot is free, otherwise it waits (status
  /// [FileStatus.pending]) like any other queued file.
  ///
  /// If the uploader cannot resume, the file restarts from the beginning
  /// with [Uploader.upload], and the returned future completes when that
  /// upload settles. If [Uploader.resetFileState] throws first, the file
  /// stays paused and this rethrows the error.
  Future<void> resume(String fileId) async {
    final file = _files[fileId];
    if (file == null || _disposed) return;

    // Don't resume if already complete or not paused
    if (file.status != FileStatus.paused) return;

    // A file that already has a response is complete
    if (file.response != null) return;

    if (!uploader.supportsResume) {
      // If resume not supported, restart from beginning. Queue the file
      // before the await, so cancel(), pause() or removeFile() during the
      // reset withdraw it; it cannot start until the reset is done.
      final entry = _enqueue(file, _Start.upload, restart: true, fromResume: true, ready: false);
      try {
        await uploader.resetFileState(file);
      } catch (_) {
        if (identical(_queue[fileId], entry)) {
          _unqueue(fileId);
          _updateStatus(file, FileStatus.paused);
          entry.settle();
          _pump();
        }
        rethrow;
      }
      if (identical(_queue[fileId], entry)) {
        file.reset();
        entry.ready = true;
        _pump();
      }
      await entry.done;
      return;
    }

    unawaited(_request(fileId, _Start.resume, restart: true, fromResume: true));
  }

  /// Retries a failed or cancelled upload.
  ///
  /// The file joins the queue like any other and waits for a slot.
  /// Returns when it settles.
  ///
  /// [attempt] is used internally for retry counting.
  Future<void> retry(String fileId, {int attempt = 1}) async {
    final file = _files[fileId];
    if (file == null || _disposed) return;

    if (file.status != FileStatus.error && file.status != FileStatus.cancelled) {
      return;
    }

    _emit(UploadRetry(file, attempt));

    // Reset for retry but keep multipart state. The file is pending from
    // now on, even while it waits for a slot.
    final previous = file.status;
    file.reset();
    _emit(StateChanged(file, previous, FileStatus.pending));
    await _request(fileId, _Start.upload, restart: true);
  }

  /// Cancels an upload.
  ///
  /// Works on an uploading file, on a paused file, and on a file waiting
  /// for a slot after [upload], [retry] or [resume]. A paused or waiting
  /// file is marked cancelled at once and never starts. A pending file
  /// nobody asked to upload is left as it is.
  ///
  /// Only the upload in progress when this is called is cancelled: a
  /// [retry] that starts while the uploader is still cancelling goes on.
  ///
  /// [Uploader.cancel] is always called, so the uploader can release what
  /// an earlier attempt left behind.
  Future<void> cancel(String fileId) async {
    final file = _files[fileId];
    if (file == null) return;

    // A file waiting for a slot is withdrawn now, before any await, so
    // nothing can start it meanwhile.
    _cancelQueued(fileId);

    // So is a paused file: the uploader is about to abort its upload, so a
    // resume() made meanwhile must find nothing to resume.
    if (file.status == FileStatus.paused) _markCancelled(file);

    // The attempt this call cancels. One queued while the uploader is
    // cancelling (by a retry() made meanwhile) is newer, not this one.
    final attempt = _attempts[fileId];

    // Cancel the token
    _cancellationTokens[fileId]?.cancel();

    // Cancel in the uploader (always: it may hold state from an earlier attempt)
    await uploader.cancel(file);

    // Still this attempt: mark it cancelled unless it ended meanwhile
    // (a pause() made during the await is overridden: the upload is aborted).
    final sameAttempt = _attempts[fileId] == attempt;
    if (sameAttempt && (file.status == FileStatus.uploading || file.status == FileStatus.paused)) {
      _markCancelled(file);
    }
    _pump();
  }

  /// Cancels all uploads, including files waiting for a slot.
  Future<void> cancelAll() async {
    // Withdraw every waiting file first: the cancels below free slots, and
    // the pump must not start a file this call is about to cancel.
    _queue.keys.toList().forEach(_cancelQueued);
    for (final fileId in _files.keys.toList()) {
      await cancel(fileId);
    }
  }

  /// Pauses all uploads.
  ///
  /// Pauses every uploading file, and puts every file whose [resume] is
  /// waiting for a slot back to paused. Files waiting after [upload] or
  /// [retry] keep waiting and start as the paused files free their slots,
  /// as they did within one [upload] call in 0.4.0. To stop them too, use
  /// [cancelAll] or [removeFile].
  Future<void> pauseAll() async {
    // First, so the slots the pauses below free cannot start them.
    for (final fileId in [
      for (final MapEntry(key: id, value: entry) in _queue.entries)
        if (entry.fromResume) id,
    ]) {
      _pauseQueuedResume(fileId);
    }
    for (final file in uploadingFiles) {
      await pause(file.id);
    }
  }

  /// Resumes all paused uploads.
  Future<void> resumeAll() async {
    for (final file in pausedFiles) {
      await resume(file.id);
    }
  }

  /// Retries all failed uploads.
  Future<void> retryAll() async {
    for (final file in failedFiles) {
      await retry(file.id);
    }
  }

  /// Clears completed and failed files from the queue.
  void clearCompleted() {
    _files.removeWhere((fileId, file) {
      final done =
          file.status == FileStatus.complete || file.status == FileStatus.error || file.status == FileStatus.cancelled;
      if (done) _attempts.remove(fileId);
      return done;
    });
  }

  /// Clears all files from the queue.
  ///
  /// Will cancel any active uploads first.
  Future<void> clearAll() async {
    await cancelAll();
    _files.clear();
    _attempts.clear();
  }

  /// Gets overall progress across all files.
  UploadProgressInfo get overallProgress {
    var totalBytes = 0;
    var uploadedBytes = 0;

    for (final file in _files.values) {
      totalBytes += file.size;
      uploadedBytes += file.progress?.bytesUploaded ?? 0;
    }

    return UploadProgressInfo(
      bytesUploaded: uploadedBytes,
      bytesTotal: totalBytes,
    );
  }

  /// Queues [fileId] and starts files if slots are free. Returns a future
  /// that completes when the file's entry settles.
  Future<void> _request(String fileId, _Start start, {bool restart = false, bool fromResume = false}) {
    final file = _files[fileId];
    if (file == null || _disposed) return Future.value();
    final entry = _enqueue(file, start, restart: restart, fromResume: fromResume);
    _pump();
    return entry.done;
  }

  /// Puts [file] on the queue as `pending`, or returns its queued entry.
  _Entry _enqueue(FluppyFile file, _Start start, {required bool restart, required bool fromResume, bool ready = true}) {
    final queued = _queue[file.id];
    if (queued != null) return queued;
    final entry = _Entry(file.id, start, restart: restart, fromResume: fromResume, ready: ready);
    if (_disposed) {
      entry.settle();
      return entry;
    }
    if (file.status != FileStatus.pending) {
      _updateStatus(file, FileStatus.pending);
    }
    _attempts[file.id] = ++_attemptSeq;
    _queue[file.id] = entry;
    _order.add(entry);
    return entry;
  }

  /// Takes [fileId]'s entry off the queue and returns it, if it has one.
  _Entry? _unqueue(String fileId) {
    final entry = _queue.remove(fileId);
    entry?.unlink();
    return entry;
  }

  /// Withdraws a file waiting for a slot and marks it cancelled. Runs
  /// synchronously, so neither the pump nor another call can start it.
  void _cancelQueued(String fileId) {
    final entry = _unqueue(fileId);
    if (entry == null) return;
    final file = _files[fileId];
    if (file != null) _markCancelled(file);
    entry.settle();
  }

  void _markCancelled(FluppyFile file) {
    _updateStatus(file, FileStatus.cancelled);
    _emit(UploadCancelled(file));
  }

  /// Starts queued files, oldest first, while fewer than [maxConcurrent]
  /// are running.
  ///
  /// Called after every change that can free a slot or add work.
  void _pump() {
    // A task that failed synchronously released its slot from inside the
    // loop below; the loop sees the free slot on its next check.
    if (_pumping) return;
    _pumping = true;
    try {
      while (!_disposed && _running.length < maxConcurrent) {
        final fileId = _nextStartable();
        if (fileId == null) break;
        final entry = _unqueue(fileId)!;
        _running[fileId] = entry;
        // Busy from here: a run that fails synchronously ends before this
        // pump does, and the idle check below must still see the change.
        _busy = true;
        _run(fileId, entry).ignore();
      }
    } finally {
      _pumping = false;
    }
    _checkIdle();
  }

  /// The oldest queued file that can start now. Drops entries that can no
  /// longer start (removed files, files no longer pending).
  String? _nextStartable() {
    String? next;
    final stale = <String>[];
    for (final entry in _order) {
      final fileId = entry.fileId;
      // Its previous run is still settling, or resume() is still resetting
      // it: it starts later.
      if (_running.containsKey(fileId) || !entry.ready) continue;
      final file = _files[fileId];
      if (file == null || file.status != FileStatus.pending) {
        stale.add(fileId);
        continue;
      }
      next = fileId;
      break;
    }
    for (final fileId in stale) {
      _unqueue(fileId)?.settle();
    }
    return next;
  }

  /// Runs one file in its slot and releases the slot when the uploader's
  /// future settles, however it settles.
  Future<void> _run(String fileId, _Entry entry) async {
    final file = _files[fileId]!;
    final start = entry.start;
    final token = CancellationToken();
    _cancellationTokens[fileId] = token;

    void onProgress(UploadProgressInfo progress) {
      file.progress = progress;
      _emit(UploadProgress(file, progress));
    }

    try {
      // A resume whose parts are all uploaded only needs completing:
      // it does not announce UploadResumed.
      final quietResume = start == _Start.resume && _allUploaded(file.progress);

      _updateStatus(file, FileStatus.uploading);
      if (start == _Start.upload) {
        _emit(UploadStarted(file));
      } else if (!quietResume) {
        _emit(UploadResumed(file));
      }

      final response = start == _Start.upload
          ? await uploader.upload(file, onProgress: onProgress, emitEvent: _emit, cancellationToken: token)
          : await uploader.resume(file, onProgress: onProgress, emitEvent: _emit, cancellationToken: token);

      file.response = response;
      // The bytes are uploaded: a resume or retry asked for meanwhile has
      // nothing to do, and its caller's future completes now.
      _unqueue(fileId)?.settle();
      _updateStatus(file, FileStatus.complete);
      _emit(UploadComplete(file, response));
    } on PausedException {
      // pause() normally sets this first; only fill in what it has not.
      if (file.status == FileStatus.uploading) {
        _updateStatus(file, FileStatus.paused);
        _emit(UploadPaused(file));
      }
    } on CancelledException {
      if (file.status == FileStatus.uploading) {
        _updateStatus(file, FileStatus.cancelled);
        _emit(UploadCancelled(file));
      }
    } catch (e) {
      // After a pause, cancel, or a new request for this file, the error is
      // the aborted call's, not the file's.
      if (file.status == FileStatus.uploading) {
        final message = e.toString();
        file._updateStatusInternal(FileStatus.error, errorMsg: message, err: e);
        _emit(StateChanged(file, FileStatus.uploading, FileStatus.error));
        _emit(UploadError(file, e, message));
      }
    } finally {
      if (identical(_cancellationTokens[fileId], token)) {
        _cancellationTokens.remove(fileId);
      }
      _running.remove(fileId);
      entry.settle();
      _pump();
    }
  }

  /// Whether [progress] shows every byte (or, for multipart, every part) uploaded.
  static bool _allUploaded(UploadProgressInfo? progress) {
    if (progress == null) return false;
    if (progress.partsTotal != null) {
      return progress.partsUploaded != null && progress.partsUploaded == progress.partsTotal;
    }
    return progress.bytesUploaded == progress.bytesTotal;
  }

  /// Updates file status and emits state change event.
  void _updateStatus(FluppyFile file, FileStatus newStatus) {
    final previousStatus = file.status;
    file._setStatusInternal(newStatus);
    _emit(StateChanged(file, previousStatus, newStatus));
  }

  /// Emits [AllUploadsComplete] once each time the instance runs out of
  /// unfinished files: nothing queued, running or paused. A paused file
  /// holds the event back until it finishes after [resume], or until it is
  /// cancelled or removed.
  ///
  /// Returns whether the instance went idle just now.
  bool _checkIdle() {
    final busy = isUploading || _files.values.any((f) => f.status == FileStatus.paused);
    final wentIdle = _busy && !busy;
    _busy = busy;
    if (wentIdle) _emitAllUploadsComplete();
    return wentIdle;
  }

  /// Emits [AllUploadsComplete], unless the instance is disposed or a file
  /// is paused.
  void _emitAllUploadsComplete() {
    if (_disposed) return;
    if (_files.values.any((f) => f.status == FileStatus.paused)) return;
    _emit(AllUploadsComplete(completedFiles, failedFiles));
  }

  /// Emits an event.
  void _emit(FluppyEvent event) {
    if (!_eventController.isClosed) {
      _eventController.add(event);
    }
  }

  /// Disposes of resources.
  ///
  /// Files waiting for a slot are cancelled without starting, and every
  /// pending `upload()`, `retry()` or `resume()` future completes.
  Future<void> dispose() async {
    _disposed = true;
    await cancelAll();
    await _eventController.close();
    await uploader.dispose();
  }
}
