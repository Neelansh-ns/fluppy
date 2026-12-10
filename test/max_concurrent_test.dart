// Tests for the maxConcurrent contract:
//
//   maxConcurrent is the number of files with an uploader.upload() or
//   uploader.resume() in flight on one Fluppy instance, however the uploads
//   were started (upload(), upload(id), retry(), resume()).
//
// Everything here is deterministic: the uploader holds each file on a
// Completer until the test releases it, and time only moves by draining
// microtasks. No timers, no sleeps.
import 'dart:async';
import 'dart:typed_data';

import 'package:fluppy/fluppy.dart';
import 'package:test/test.dart';

/// An uploader that holds every upload/resume until the test settles it,
/// and records how many are in flight at once.
class HeldUploader extends Uploader {
  HeldUploader({this.resumable = true});

  final bool resumable;

  /// Files with an upload() or resume() call in flight right now.
  int running = 0;

  /// The highest [running] has been.
  int peak = 0;

  /// File ids in the order upload() was called.
  final List<String> uploads = [];

  /// File ids in the order resume() was called.
  final List<String> resumes = [];

  /// File ids in the order either was called.
  final List<String> starts = [];

  /// Files whose upload() throws synchronously, before returning a future.
  final Set<String> throwSyncOnStart = {};

  /// File ids in the order cancel() was called.
  final List<String> cancels = [];

  /// When set, resetFileState() waits for it.
  Completer<void>? resetGate;

  final Map<String, Completer<UploadResponse>> _held = {};

  bool isHeld(String id) => _held.containsKey(id);

  /// The ids currently held, in start order.
  List<String> get held => starts.where(_held.containsKey).toSet().toList();

  void finish(String id) {
    final c = _held.remove(id);
    if (c == null) throw StateError('$id is not in flight');
    c.complete(UploadResponse(location: 'https://example.com/$id'));
  }

  void fail(String id) {
    final c = _held.remove(id);
    if (c == null) throw StateError('$id is not in flight');
    c.completeError(Exception('upload of $id failed'));
  }

  Future<UploadResponse> _run(FluppyFile file, CancellationToken? token) async {
    running++;
    if (running > peak) peak = running;
    final c = Completer<UploadResponse>();
    _held[file.id] = c;
    token?.onCancel(() {
      if (_held[file.id] == c) _held.remove(file.id);
      if (!c.isCompleted) c.completeError(CancelledException());
    });
    try {
      return await c.future;
    } finally {
      running--;
    }
  }

  @override
  Future<UploadResponse> upload(
    FluppyFile file, {
    required ProgressCallback onProgress,
    required EventEmitter emitEvent,
    CancellationToken? cancellationToken,
  }) {
    uploads.add(file.id);
    starts.add(file.id);
    if (throwSyncOnStart.contains(file.id)) {
      throw StateError('uploader threw synchronously for ${file.id}');
    }
    return _run(file, cancellationToken);
  }

  @override
  Future<UploadResponse> resume(
    FluppyFile file, {
    required ProgressCallback onProgress,
    required EventEmitter emitEvent,
    CancellationToken? cancellationToken,
  }) {
    resumes.add(file.id);
    starts.add(file.id);
    return _run(file, cancellationToken);
  }

  @override
  Future<bool> pause(FluppyFile file) async {
    final c = _held.remove(file.id);
    if (c == null) return false;
    c.completeError(PausedException());
    return true;
  }

  @override
  Future<void> resetFileState(FluppyFile file) async {
    await resetGate?.future;
  }

  @override
  Future<void> cancel(FluppyFile file) async {
    cancels.add(file.id);
    final c = _held.remove(file.id);
    if (c != null && !c.isCompleted) c.completeError(CancelledException());
  }

  @override
  bool get supportsPause => true;

  @override
  bool get supportsResume => resumable;

  @override
  Future<void> dispose() async {}
}

/// Drains the microtask queue enough times for every chained await to run.
Future<void> settle() async {
  for (var i = 0; i < 100; i++) {
    await Future<void>.microtask(() {});
  }
}

FluppyFile fileNamed(String id) => FluppyFile.fromBytes(Uint8List(8), name: '$id.bin', id: id);

List<String> ids(String prefix, int n) => [for (var i = 0; i < n; i++) '$prefix$i'];

/// Records how a Fluppy future ends: it must complete, normally, once.
class Tracked {
  Tracked(Future<void> future) {
    future.then<void>(
      (_) {
        completions++;
      },
      onError: (Object e) {
        errors.add(e);
      },
    );
  }

  int completions = 0;
  final List<Object> errors = [];

  bool get done => completions == 1 && errors.isEmpty;
  bool get waiting => completions == 0 && errors.isEmpty;
}

/// Every event a Fluppy instance emits, in order.
class EventLog {
  EventLog(Fluppy fluppy) {
    fluppy.events.listen(events.add);
  }

  final List<FluppyEvent> events = [];

  /// Events of type [T] about [fileId].
  int count<T extends FluppyEvent>(String fileId) =>
      events.whereType<T>().where((e) => e is! AllUploadsComplete && e.file.id == fileId).length;

  /// The types of the events about [fileId], in order.
  List<Type> about(String fileId) => [
        for (final e in events)
          if (e is! AllUploadsComplete && e.file.id == fileId) e.runtimeType,
      ];
}

void main() {
  late HeldUploader uploader;

  setUp(() {
    uploader = HeldUploader();
  });

  group('maxConcurrent', () {
    test('rejects values below 1', () {
      expect(() => Fluppy(uploader: uploader, maxConcurrent: 0), throwsArgumentError);
      expect(() => Fluppy(uploader: uploader, maxConcurrent: -1), throwsArgumentError);
    });

    test('35 files, one upload() per addFile: peak is 5 and starts are FIFO', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 5);
      final names = ids('f', 35);
      final calls = <Future<void>>[];

      // The app's pattern: add a file, then call upload() for it.
      for (final id in names) {
        fluppy.addFile(fileNamed(id));
        calls.add(fluppy.upload());
        await settle();
      }

      expect(uploader.running, 5, reason: 'after 35 adds');
      expect(uploader.peak, 5, reason: 'after 35 adds');

      // Finish them one at a time, oldest first.
      for (var done = 0; done < names.length; done++) {
        uploader.finish(uploader.held.first);
        await settle();
        final remaining = names.length - done - 1;
        expect(uploader.running, remaining < 5 ? remaining : 5, reason: 'after completion #${done + 1}');
        expect(uploader.peak, 5, reason: 'after completion #${done + 1}');
      }

      await Future.wait(calls);
      expect(uploader.uploads, names, reason: 'each file starts once, in the order it was added');
      expect(fluppy.completedFiles.length, 35);
      await fluppy.dispose();
    });

    test('addFile + upload() while a batch is running joins the same queue', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 2);
      for (final id in ids('a', 3)) {
        fluppy.addFile(fileNamed(id));
      }
      var firstDone = false;
      final first = fluppy.upload().then((_) => firstDone = true);
      await settle();
      expect(uploader.held, ['a0', 'a1']);

      for (final id in ids('b', 2)) {
        fluppy.addFile(fileNamed(id));
      }
      var secondDone = false;
      final second = fluppy.upload().then((_) => secondDone = true);
      await settle();
      expect(uploader.held, ['a0', 'a1'], reason: 'the second call waits for a slot');

      uploader.finish('a0');
      await settle();
      uploader.finish('a1');
      await settle();
      uploader.finish('a2');
      await settle();
      expect(firstDone, isTrue, reason: 'the first upload() returns once its own files settle');
      expect(secondDone, isFalse);
      expect(uploader.held, ['b0', 'b1']);

      uploader.finish('b0');
      uploader.finish('b1');
      await settle();
      await Future.wait([first, second]);
      expect(secondDone, isTrue);
      expect(uploader.peak, 2);
      expect(uploader.uploads, ['a0', 'a1', 'a2', 'b0', 'b1']);
      await fluppy.dispose();
    });

    test('upload(id) and retry() wait for a slot when saturated', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);

      // e fails first, so it can be retried later.
      fluppy.addFile(fileNamed('e'));
      final eFirst = fluppy.upload('e');
      await settle();
      uploader.fail('e');
      await eFirst;
      expect(fluppy.getFile('e')!.status, FileStatus.error);

      fluppy.addFile(fileNamed('a'));
      fluppy.addFile(fileNamed('b'));
      final aCall = fluppy.upload('a');
      await settle();
      expect(uploader.held, ['a']);

      final bCall = fluppy.upload('b');
      final eRetry = fluppy.retry('e');
      await settle();
      expect(uploader.held, ['a'], reason: 'upload(id) and retry() must not exceed the limit');
      expect(uploader.peak, 1);

      uploader.finish('a');
      await settle();
      expect(uploader.held, ['b'], reason: 'FIFO: b was asked for before e');
      uploader.finish('b');
      await settle();
      expect(uploader.held, ['e']);
      uploader.finish('e');
      await Future.wait([aCall, bCall, eRetry]);

      expect(uploader.peak, 1);
      expect(uploader.uploads, ['e', 'a', 'b', 'e']);
      expect(fluppy.completedFiles.length, 3);
      await fluppy.dispose();
    });

    test('pause frees a slot; resume while saturated waits for one', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 2);
      for (final id in ids('f', 3)) {
        fluppy.addFile(fileNamed(id));
      }
      final call = fluppy.upload();
      await settle();
      expect(uploader.held, ['f0', 'f1']);

      expect(await fluppy.pause('f0'), isTrue);
      await settle();
      expect(fluppy.getFile('f0')!.status, FileStatus.paused);
      expect(uploader.held, ['f1', 'f2'], reason: 'a paused file holds no slot');

      await fluppy.resume('f0');
      await settle();
      expect(uploader.resumes, isEmpty, reason: 'resume() must wait while 2 files are in flight');
      expect(uploader.running, 2);

      uploader.finish('f1');
      await settle();
      expect(uploader.resumes, ['f0'], reason: 'the resumed file takes the freed slot');
      expect(uploader.running, 2);

      uploader.finish('f0');
      uploader.finish('f2');
      await settle();
      await call;
      expect(uploader.peak, 2);
      expect(fluppy.completedFiles.length, 3);
      await fluppy.dispose();
    });

    test('resume without uploader resume support also waits for a slot', () async {
      uploader = HeldUploader(resumable: false);
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      fluppy.addFile(fileNamed('p'));
      fluppy.addFile(fileNamed('q'));
      final call = fluppy.upload();
      await settle();
      expect(await fluppy.pause('p'), isTrue);
      await settle();
      expect(uploader.held, ['q']);

      // Without resume support, resume() restarts the file and (as in 0.4.0)
      // returns when that upload settles.
      var resumed = false;
      final resumeCall = fluppy.resume('p').then((_) => resumed = true);
      await settle();
      expect(uploader.held, ['q'], reason: 'the restarted upload must wait for q');
      expect(uploader.peak, 1);
      expect(fluppy.getFile('p')!.status, FileStatus.pending);

      uploader.finish('q');
      await settle();
      expect(uploader.held, ['p']);
      expect(resumed, isFalse);
      uploader.finish('p');
      await settle();
      await resumeCall;
      await call;
      expect(uploader.peak, 1);
      expect(uploader.uploads, ['p', 'q', 'p']);
      await fluppy.dispose();
    });

    test('an uploader that throws (sync or async) releases its slot', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      uploader.throwSyncOnStart.add('s');
      for (final id in ['s', 'x', 'y']) {
        fluppy.addFile(fileNamed(id));
      }
      final call = fluppy.upload();
      await settle();
      expect(fluppy.getFile('s')!.status, FileStatus.error);
      expect(uploader.held, ['x'], reason: 'a synchronous throw frees the slot');

      uploader.fail('x');
      await settle();
      expect(fluppy.getFile('x')!.status, FileStatus.error);
      expect(uploader.held, ['y'], reason: 'an async failure frees the slot');

      uploader.finish('y');
      await call;
      expect(uploader.peak, 1);
      expect(uploader.uploads, ['s', 'x', 'y']);
      await fluppy.dispose();
    });

    test('cancel or remove a running file starts the next; a removed queued file never starts', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      for (final id in ids('f', 4)) {
        fluppy.addFile(fileNamed(id));
      }
      final call = fluppy.upload();
      await settle();
      expect(uploader.held, ['f0']);

      await fluppy.cancel('f0');
      await settle();
      expect(fluppy.getFile('f0')!.status, FileStatus.cancelled);
      expect(uploader.held, ['f1'], reason: 'cancel frees the slot');

      await fluppy.removeFile('f1');
      await settle();
      expect(uploader.held, ['f2'], reason: 'removing a running file frees the slot');

      await fluppy.removeFile('f3');
      await settle();
      uploader.finish('f2');
      await settle();
      await call;

      expect(uploader.uploads, ['f0', 'f1', 'f2'], reason: 'f3 was removed while queued');
      expect(uploader.peak, 1);
      await fluppy.dispose();
    });

    test('duplicate upload() and upload(id) calls start each file once', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      for (final id in ids('f', 3)) {
        fluppy.addFile(fileNamed(id));
      }
      final calls = [
        fluppy.upload(),
        fluppy.upload(),
        fluppy.upload('f2'),
        fluppy.upload(),
        fluppy.upload('f2'),
      ];
      await settle();
      expect(uploader.held, ['f0']);

      for (final id in ids('f', 3)) {
        uploader.finish(id);
        await settle();
      }
      await Future.wait(calls);
      expect(uploader.uploads, ['f0', 'f1', 'f2']);
      expect(uploader.peak, 1);
      await fluppy.dispose();
    });

    test('isUploading stays true and AllUploadsComplete fires once, when the queue goes idle', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 2);
      final allComplete = <AllUploadsComplete>[];
      final sub =
          fluppy.events.where((e) => e is AllUploadsComplete).cast<AllUploadsComplete>().listen(allComplete.add);

      final names = ids('f', 6);
      final calls = <Future<void>>[];
      for (final id in names) {
        fluppy.addFile(fileNamed(id));
        calls.add(fluppy.upload());
        await settle();
      }

      for (final id in names) {
        expect(fluppy.isUploading, isTrue, reason: 'before $id finishes');
        uploader.finish(uploader.held.first);
        await settle();
        if (id != names.last) {
          expect(allComplete, isEmpty, reason: 'files are still queued after ${uploader.uploads.length} starts');
        }
      }

      await Future.wait(calls);
      await settle();
      expect(fluppy.isUploading, isFalse);
      expect(allComplete, hasLength(1));
      expect(allComplete.single.successful, hasLength(6));
      await sub.cancel();
      await fluppy.dispose();
    });
  });

  group('waiting files: cancel, pause, remove', () {
    test('cancel(id) then removeFile(id) un-awaited: one settle, one UploadCancelled, one uploader.cancel', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      final log = EventLog(fluppy);

      // e fails, so it can be retried while saturated.
      fluppy.addFile(fileNamed('e'));
      final eFirst = fluppy.upload('e');
      await settle();
      uploader.fail('e');
      await eFirst;

      for (final id in ['blk', 'n']) {
        fluppy.addFile(fileNamed(id));
      }
      final blk = Tracked(fluppy.upload('blk'));
      final n = Tracked(fluppy.upload('n'));
      final e = Tracked(fluppy.retry('e'));
      await settle();
      expect(uploader.held, ['blk']);

      // The app's pattern (cancel, then remove, neither awaited), for a fresh
      // waiting file and a waiting retry.
      for (final id in ['n', 'e']) {
        fluppy.cancel(id).ignore();
        fluppy.removeFile(id).ignore();
      }
      await settle();

      for (final id in ['n', 'e']) {
        expect(log.count<UploadCancelled>(id), 1, reason: id);
        expect(log.count<FileRemoved>(id), 1, reason: id);
        expect(uploader.cancels.where((c) => c == id), hasLength(1), reason: id);
        expect(fluppy.getFile(id), isNull, reason: id);
      }
      expect(n.done, isTrue);
      expect(e.done, isTrue);

      uploader.finish('blk');
      await settle();
      expect(blk.done, isTrue);
      expect(uploader.uploads, ['e', 'blk'], reason: 'neither waiting file started');
      await fluppy.dispose();
    });

    for (final op in ['cancelAll', 'clearAll', 'dispose']) {
      test('$op withdraws every waiting file before cancelling: nothing new starts', () async {
        final fluppy = Fluppy(uploader: uploader, maxConcurrent: 2);
        final log = EventLog(fluppy);
        final names = ids('f', 6);
        for (final id in names) {
          fluppy.addFile(fileNamed(id));
        }
        final call = Tracked(fluppy.upload());
        await settle();
        expect(uploader.held, ['f0', 'f1']);

        switch (op) {
          case 'cancelAll':
            await fluppy.cancelAll();
          case 'clearAll':
            await fluppy.clearAll();
          case 'dispose':
            await fluppy.dispose();
        }
        await settle();

        expect(uploader.uploads, ['f0', 'f1'], reason: 'freed slots must not start waiting files');
        expect(uploader.running, 0);
        expect(call.done, isTrue);
        expect(fluppy.isUploading, isFalse);
        for (final id in names) {
          expect(log.count<UploadStarted>(id), id == 'f0' || id == 'f1' ? 1 : 0, reason: id);
          expect(log.count<UploadCancelled>(id), 1, reason: id);
        }
        if (op != 'dispose') await fluppy.dispose();
      });
    }

    test('removeFile of a waiting retry or resume aborts it; a fresh waiting file is only removed', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      final log = EventLog(fluppy);

      // e fails; p is paused; then blk holds the only slot.
      fluppy.addFile(fileNamed('e'));
      final eFirst = fluppy.upload('e');
      await settle();
      uploader.fail('e');
      await eFirst;
      fluppy.addFile(fileNamed('p'));
      final pFirst = fluppy.upload('p');
      await settle();
      expect(await fluppy.pause('p'), isTrue);
      await pFirst;
      for (final id in ['blk', 'n']) {
        fluppy.addFile(fileNamed(id));
      }
      final blk = Tracked(fluppy.upload('blk'));
      await settle();

      final n = Tracked(fluppy.upload('n'));
      final e = Tracked(fluppy.retry('e'));
      final p = Tracked(fluppy.resume('p'));
      await settle();
      expect(uploader.held, ['blk']);
      expect(p.done, isTrue, reason: 'resume() returns once queued');

      for (final id in ['n', 'e', 'p']) {
        await fluppy.removeFile(id);
      }
      await settle();

      expect(log.about('n').where((t) => t != StateChanged), [FileAdded, FileRemoved]);
      expect(uploader.cancels, isNot(contains('n')), reason: 'a fresh file has nothing to abort');
      for (final id in ['e', 'p']) {
        expect(uploader.cancels, contains(id), reason: '$id has an earlier attempt to abort');
        expect(log.count<UploadCancelled>(id), 1, reason: id);
        expect(log.count<FileRemoved>(id), 1, reason: id);
      }
      expect(n.done, isTrue);
      expect(e.done, isTrue);

      uploader.finish('blk');
      await settle();
      expect(blk.done, isTrue);
      expect(uploader.uploads, ['e', 'p', 'blk']);
      expect(uploader.resumes, isEmpty);
      await fluppy.dispose();
    });

    test('pause() of a file waiting after upload(), upload(id) or retry() returns false and it still starts', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      fluppy.addFile(fileNamed('e'));
      final eFirst = fluppy.upload('e');
      await settle();
      uploader.fail('e');
      await eFirst;

      fluppy.addFile(fileNamed('blk'));
      final blk = Tracked(fluppy.upload('blk'));
      await settle();
      fluppy.addFile(fileNamed('a'));
      final a = Tracked(fluppy.upload());
      fluppy.addFile(fileNamed('b'));
      final b = Tracked(fluppy.upload('b'));
      final e = Tracked(fluppy.retry('e'));
      await settle();

      for (final id in ['a', 'b', 'e']) {
        expect(await fluppy.pause(id), isFalse, reason: id);
        expect(fluppy.getFile(id)!.status, FileStatus.pending, reason: id);
      }

      for (final id in ['blk', 'a', 'b', 'e']) {
        await settle();
        uploader.finish(id);
      }
      await settle();
      expect([blk, a, b, e].every((t) => t.done), isTrue);
      expect(uploader.uploads, ['e', 'blk', 'a', 'b', 'e']);
      await fluppy.dispose();
    });

    test('pause() of a waiting resume() puts it back to paused without calling the uploader', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      final log = EventLog(fluppy);
      fluppy.addFile(fileNamed('p'));
      final pFirst = fluppy.upload('p');
      await settle();
      expect(await fluppy.pause('p'), isTrue);
      await pFirst;
      fluppy.addFile(fileNamed('blk'));
      final blk = Tracked(fluppy.upload('blk'));
      await settle();

      await fluppy.resume('p');
      expect(fluppy.getFile('p')!.status, FileStatus.pending);
      final pausedBefore = log.count<UploadPaused>('p');
      expect(await fluppy.pause('p'), isTrue);
      await settle();
      expect(fluppy.getFile('p')!.status, FileStatus.paused);
      expect(log.count<UploadPaused>('p'), pausedBefore, reason: 'UploadResumed was never emitted');
      expect(log.count<UploadResumed>('p'), 0);

      uploader.finish('blk');
      await settle();
      expect(blk.done, isTrue);
      expect(uploader.resumes, isEmpty);
      expect(fluppy.isUploading, isFalse);
      await fluppy.dispose();
    });

    test('cancel in the same turn a slot frees: the waiting file never uploads, at any interleaving', () async {
      for (var hops = 0; hops < 40; hops++) {
        final held = HeldUploader();
        final fluppy = Fluppy(uploader: held, maxConcurrent: 1);
        for (final id in ['f0', 'f1']) {
          fluppy.addFile(fileNamed(id));
        }
        final call = Tracked(fluppy.upload());
        await settle();

        held.finish('f0');
        for (var i = 0; i < hops; i++) {
          await Future<void>.microtask(() {});
          // Never observable: off the queue but not yet started.
          final f1 = fluppy.getFile('f1')!;
          expect(
            f1.status == FileStatus.pending || (f1.status == FileStatus.uploading && held.isHeld('f1')),
            isTrue,
            reason: 'after $hops hops: ${f1.status}',
          );
        }
        await fluppy.cancel('f1');
        await settle();

        expect(fluppy.getFile('f1')!.status, FileStatus.cancelled, reason: 'after $hops hops');
        expect(held.running, 0, reason: 'after $hops hops');
        expect(call.done, isTrue, reason: 'after $hops hops');
        await fluppy.dispose();
      }
    });

    for (final op in ['cancel', 'pause', 'removeFile']) {
      test('$op during resume()\'s resetFileState (no resume support) withdraws it; resume() settles', () async {
        uploader = HeldUploader(resumable: false);
        final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
        fluppy.addFile(fileNamed('p'));
        final pFirst = fluppy.upload('p');
        await settle();
        expect(await fluppy.pause('p'), isTrue);
        await pFirst;

        uploader.resetGate = Completer<void>();
        final resume = Tracked(fluppy.resume('p'));
        await settle();
        expect(fluppy.getFile('p')!.status, FileStatus.pending, reason: 'queued during the reset');

        switch (op) {
          case 'cancel':
            await fluppy.cancel('p');
          case 'pause':
            expect(await fluppy.pause('p'), isTrue);
          case 'removeFile':
            await fluppy.removeFile('p');
        }
        uploader.resetGate!.complete();
        await settle();

        expect(resume.done, isTrue);
        expect(uploader.uploads, ['p'], reason: 'the restart never started');
        expect(fluppy.isUploading, isFalse);
        switch (op) {
          case 'cancel':
            expect(fluppy.getFile('p')!.status, FileStatus.cancelled);
          case 'pause':
            expect(fluppy.getFile('p')!.status, FileStatus.paused);
          case 'removeFile':
            expect(fluppy.getFile('p'), isNull);
            expect(uploader.cancels, contains('p'));
        }
        await fluppy.dispose();
      });
    }

    test('cancel then retry() in the same tick: the old future settles, the new one is independent', () async {
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      for (final id in ['blk', 'f']) {
        fluppy.addFile(fileNamed(id));
      }
      final blk = Tracked(fluppy.upload('blk'));
      final first = Tracked(fluppy.upload('f'));
      await settle();

      fluppy.cancel('f').ignore();
      final again = Tracked(fluppy.retry('f'));
      await settle();
      expect(first.done, isTrue);
      expect(again.waiting, isTrue);
      expect(fluppy.getFile('f')!.status, FileStatus.pending);

      uploader.finish('blk');
      await settle();
      expect(uploader.held, ['f']);
      uploader.finish('f');
      await settle();
      expect(blk.done, isTrue);
      expect(first.done, isTrue, reason: 'still exactly once');
      expect(again.done, isTrue);
      expect(fluppy.getFile('f')!.status, FileStatus.complete);
      await fluppy.dispose();
    });

    test('cancel of a non-resumable resume() waiting for a slot settles its future', () async {
      uploader = HeldUploader(resumable: false);
      final fluppy = Fluppy(uploader: uploader, maxConcurrent: 1);
      fluppy.addFile(fileNamed('p'));
      final pFirst = fluppy.upload('p');
      await settle();
      expect(await fluppy.pause('p'), isTrue);
      await pFirst;
      fluppy.addFile(fileNamed('blk'));
      final blk = Tracked(fluppy.upload('blk'));
      await settle();

      final resume = Tracked(fluppy.resume('p'));
      await settle();
      expect(resume.waiting, isTrue, reason: 'it waits for the restarted upload');

      await fluppy.cancel('p');
      await settle();
      expect(resume.done, isTrue);
      expect(fluppy.getFile('p')!.status, FileStatus.cancelled);

      uploader.finish('blk');
      await settle();
      expect(blk.done, isTrue);
      expect(uploader.uploads, ['p', 'blk']);
      await fluppy.dispose();
    });
  });
}
