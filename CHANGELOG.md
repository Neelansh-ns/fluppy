## 0.4.1 - 2026-12-10

### Fixed

**`maxConcurrent` is enforced** ([#ISSUE](https://github.com/Neelansh-ns/fluppy/issues/ISSUE))

- `maxConcurrent` is now enforced across all `upload()`, `retry()` and `resume()` calls on an instance; previously overlapping calls could start every queued file. For example, with `maxConcurrent: 5`, calling `upload()` after each of 35 `addFile()` calls had 31 files uploading at once.
- Each instance has one first-in, first-out queue. `maxConcurrent` counts files with an `Uploader.upload()` or `Uploader.resume()` call in flight, however they were started. Parts within a file are still limited per file (`S3UploaderOptions.maxConcurrentParts`).
- `cancel()`/`cancelAll()` now cancel a file that is waiting for a slot; previously it was ignored and started later.
- `cancelAll()`, `clearAll()` and `dispose()` withdraw every waiting file before cancelling, so the slots they free cannot start a file that is being cancelled.
- `isUploading` stays true while any file is uploading or waiting for a slot (it was cleared when the first `upload()` call returned).
- `AllUploadsComplete` fires once, when nothing is uploading or waiting and no file is paused (it fired at the end of each `upload()` call, even with files still queued). If a paused file holds it back, it fires once that file finishes after `resume()`, or is cancelled or removed. An `upload()` call with nothing to upload still emits it when nothing is uploading, as before.
- `Fluppy(maxConcurrent: 0)` or below now throws a `RangeError`; previously `upload()` never returned.
- An error or cancellation that arrives from the uploader after `pause()`, `cancel()` or a new `resume()`/`retry()` no longer overwrites the file's status, and `UploadCancelled` is emitted once per cancel.
- `resume()` without uploader resume support no longer loses a `cancel()`, `pause()` or `removeFile()` made during `Uploader.resetFileState()`.
- `cancel()` and `pause()` act only on the attempt they were called on. A `retry()` made while the uploader is still cancelling or pausing is no longer marked cancelled or paused.
- After `dispose()`, `upload()`, `retry()` and `resume()` do nothing and complete. `retry()` used to reset the file and call the disposed uploader.

### Behaviour changes

- Throughput returns to the configured limit. If you relied on the old behaviour, raise `maxConcurrent`.
- `upload(fileId)`, `retry()` and `resume()` may wait for a slot. A waiting file has status `pending`: a resumed file goes `paused` → `pending` → `uploading`. `UploadResumed` is emitted when it starts.
- `pause()` of a file waiting after `upload()`, `upload(fileId)` or `retry()` returns `false`. In 0.4.0, `upload(fileId)` and `retry()` started at once, so `pause()` could pause them. Use `cancel()` or `removeFile()` instead. `pause()` of a waiting `resume()` puts the file back to `paused` without calling the uploader.
- `pauseAll()` pauses uploading files and puts waiting `resume()`s back to `paused`. Files waiting after `upload()`, `upload(fileId)` or `retry()` keep waiting and start as slots free, as they did within one `upload()` call in 0.4.0. Use `cancelAll()` to stop them too.
- `cancel()` of a paused file marks it `cancelled` and emits `UploadCancelled`, and so do `cancelAll()`, `clearAll()` and `dispose()`. A paused file used to stay `paused` although the uploader had aborted its upload, so a later `resume()` failed. Use `retry()` to start it again.
- `retry()` emits `StateChanged` (`error` or `cancelled` → `pending`) at once. The file stays `pending` until it gets a slot.
- `removeFile()` of a waiting `retry()`/`resume()` cancels it first, so the uploader can abort what the earlier attempt left. Removing a waiting file that never started only removes it.
- `upload(fileId)` on a file that is already uploading returns when that upload settles; it used to return at once.
- `AllUploadsComplete` can also follow `upload(fileId)`, `retry()` and `resume()`, whenever the instance goes idle.
- The `StateChanged` event for a failed upload reports `uploading` → `error` (was `pending` → `error`).
- `AllUploadsComplete` can now also follow `pauseAll()` then `cancelAll()`, or the cancel or removal of the last paused file. As before, its `successful` and `failed` lists can both be empty (no file left complete or failed, for example after `cancelAll()`), and then its `file` getter throws a `StateError`; read `successful` and `failed` instead. This is unchanged from 0.4.0 and now documented.
- Futures from `upload()`, `retry()` and `resume()` always complete normally, including when the file is paused, cancelled or removed while waiting. The one exception is unchanged: `resume()` rethrows an error from `Uploader.resetFileState()`.

## 0.4.0 - 2026-02-05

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

## 0.3.0 - 2026-01-20

### Added

**S3Utils Helper Class**

- `S3Utils.constructUrl()` - Build S3 URLs from bucket, region, and key
- `S3Utils.constructUrlFromCredentials()` - Build URLs using TemporaryCredentials
- `S3Utils.decodeUrlPath()` - Decode URL-encoded path segments for display
- `S3Utils.normalizeETag()` / `S3Utils.stripETagQuotes()` - ETag handling helpers

**Flexible Upload Response**

- `UploadResponse.body` field for passing custom data from upload callbacks
- `CompleteMultipartResult.body` flows through to `UploadResponse.body`
- Backends can now pass media IDs, blob references, and custom metadata through uploads

### Changed

- S3 upload responses return raw location URLs without automatic construction or decoding
- Users can use `S3Utils` helpers if URL manipulation is needed

### Breaking

- Removed `UploadResponse.key` field - use `response.body?['key']` instead
- Standard S3 fields (`eTag`, `key`) are now in `response.body` map

## 0.2.2 - 2026-01-15

### Fixed

**Documentation**

- Fixed README.md formatting issues

## 0.2.1 - 2026-01-14

### Added

**Temporary Credentials Integration**

- Client-side URL signing using temporary AWS credentials
- Automatic bypass of `getUploadParameters` and `signPart` callbacks when temp creds provided
- ~20% performance improvement by reducing backend round-trips
- Credential caching with automatic refresh (5-minute buffer before expiration)
- `getObjectKey` callback for custom S3 object key generation
- Comprehensive documentation for temporary credentials mode
- Enhanced error messages for credential configuration issues

**Documentation**

- Updated README with temporary credentials usage examples
- Added security considerations and best practices
- Improved API documentation for temp creds callbacks
- Updated example.dart with temp creds example

### Changed

**API Improvements**

- Enhanced `getTemporarySecurityCredentials` documentation with usage guidance
- Clarified that `getUploadParameters` and `signPart` are optional when temp creds provided
- Improved error messages for missing or invalid credentials

### Fixed

**AWS Signature V4 & URL Handling**

- Fixed AWS Signature V4 canonical request formatting (header ordering and encoding)
- Fixed URL path encoding for special characters (spaces, parentheses) in object keys
- Fixed location URL display consistency between temp credentials and backend modes
- Fixed port number preservation in location URLs when decoding paths
- Fixed integration test mock server to preserve port numbers in location headers

## 0.2.0 - 2026-01-14

### Changed

**Documentation Improvements**

- Enhanced README.md with pub.dev and license badges
- Added command-line installation instructions
- Added comprehensive Examples and Documentation sections
- Added Roadmap section showing current features and future plans
- Expanded CHANGELOG.md with detailed feature descriptions
- Enhanced library-level documentation (lib/fluppy.dart) with Quick Start example
- Improved API documentation with better examples and links

**Package Publishing**

- Fixed dartdoc warnings for better API documentation quality
- Created .pubignore to exclude internal documentation from published package
- Updated repository URLs from placeholder to actual GitHub repository
- Reduced published package size from ~350KB to 48KB

### Fixed

- Removed unresolved dartdoc reference to `[retryConfig]` parameter
- Fixed dartdoc syntax for list examples in S3UploaderOptions

## 0.1.0 - 2026-01-13

First stable release of Fluppy, a modular file upload library for Dart inspired by Uppy.

### Features

**Core Upload System**

- Event-driven architecture with type-safe sealed class events
- Support for multiple concurrent uploads (configurable limit)
- File queue management (add, remove, pause, resume, retry, cancel)
- Multiple file sources: path, bytes, stream
- Comprehensive progress tracking with percentage and byte counts
- Automatic retry with exponential backoff
- Clean separation between core and uploader implementations

**S3 Uploader**

- Single-part uploads with presigned URLs
- Multipart uploads for large files (>100 MiB default threshold)
- Automatic chunking with configurable chunk size (5 MiB minimum)
- Pause/resume functionality for interrupted uploads
- Part upload tracking and resume from last uploaded part
- AWS Signature V4 support for direct S3 access
- Temporary security credentials (STS) support
- Configurable concurrent part uploads
- Automatic abort on cancellation with cleanup

**Developer Experience**

- Fully typed Dart API with null safety
- Comprehensive dartdoc documentation
- Headless design (bring your own UI)
- Stream-based event system with pattern matching
- Works with Flutter, Dart CLI, and server-side Dart
- Example code demonstrating common use cases
- Extensive test coverage

### Breaking Changes

N/A - First stable release (from 0.0.1 development version)

### Known Limitations

- Only S3-compatible storage supported (Tus, HTTP uploaders planned)
- No preprocessing/postprocessing pipeline (planned for future release)
- No file validation/restrictions (planned for future release)
- No UI components (intentionally headless)

## 0.0.1

- Initial development release
