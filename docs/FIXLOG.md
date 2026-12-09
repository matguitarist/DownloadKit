# Fix log

## 2026-12-09 A second byte range into the same file asked for nothing

Symptom: appending a 5000-byte range to a file that already held a 3000-byte one returned at once with no request, or asked for the wrong bytes ("bytes=53000-…"), and reported progress past the total.
Cause: `Download.range` took every byte in the file as this range's: `Sink.written` was compared with `length` and added to `offset` (and `Transfer` checked an early close against it).
Fix: `Download.rangeBase` records the range and its starting size on the file (extended attribute com.matguitarist.DownloadKit.range); `Sink.base` and `Sink.received` count only this range's bytes, in `Download.range` and `Transfer`.
Rule: code that appends to a file counts from the size it found when it started, never from the file's size.

## 2026-12-09 An internal Restart error could reach an app

Symptom: none seen; if a server refused to continue a download twice in a row, `Download.file` would throw `Transfer.Restart`, an internal type no app can name or word.
Cause: `Download.fetch` caught Restart around the first try only; the try from zero after it let a second one through.
Fix: `Download.restartingOnce` maps a second Restart to `DownloadError.badResponse(url)`.
Rule: an internal error used for control flow is caught at the public boundary on every path, and the public function throws only documented errors.

## 2026-12-09 A part file kept from an earlier launch could splice two versions

Symptom: with `keepsPartialFile`, the next launch asked for "Range: bytes=4096-" with no If-Range; a server whose file had changed sent the new file's tail after the old file's head.
Cause: the ETag or Last-Modified for If-Range lived only in a local variable of one `Download.fetch` call, so it was gone by the next launch.
Fix: `Sink` records the validator on the part file as an extended attribute (com.matguitarist.DownloadKit.validator) when a 200 starts it, reads it back when it opens a kept part file, and clears it when the file starts over or is finished.
Rule: whatever a resume needs to know about bytes on disk is stored with those bytes, not in memory, when the bytes can outlive the process.

## 2026-12-09 A resumed download could splice compressed and plain bytes

Symptom: none seen yet; a server or proxy that gzips a file it serves would make a resume's Range count compressed bytes while the part file holds uncompressed ones.
Cause: file requests left Accept-Encoding to URLSession ("gzip, deflate, br") or to `options.headers`, and URLSession decodes the body before the delegate sees it.
Fix: `DownloadOptions.fileRequest` sends Accept-Encoding: identity for `Download.file` and `Download.range`.
Rule: a request whose bytes are counted against a Range or an offset asks for Accept-Encoding: identity.

## 2026-12-09 A release tag with a slash wasn't found

Symptom: `GitHubRelease.release(tag: "game/v1.0", …)` asked for ".../releases/tags/game/v1.0" and GitHub answered 404.
Cause: the tag was put into the path as text, so its "/" became another path level.
Fix: `GitHubRelease.release(tag:)` appends the tag with `appending(component:)`, which sends "/" as %2F.
Rule: a value that goes into one URL path segment (a tag, a name, an id from outside) is appended as a component, never interpolated into a path string.
