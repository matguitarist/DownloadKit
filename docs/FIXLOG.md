# Fix log

## 2026-12-22 Segmented 206 validation, range bounds/capping, concurrent parts, symlinks, checksum spaces, redirects, pagination, and version compare

- **Segmented 206 `Content-Range`**: `SegmentTransfer` now requires `Content-Range` on every `206` with `range.first == start` and `range.total == total`, falling back cleanly to single-stream download if omitted or mismatched (preventing silent file splicing when a file changes without a validator). `ftruncate` maps only `ENOSPC`/`EDQUOT` to `.fileWriteOutOfSpace` and surfaces the real `POSIXError` otherwise.
- **`Download.range` safety**: Creates missing parent directories, validates `offset >= 0`, `length >= 0`, and overflow on `offset + length - 1` (throwing `.invalidRange`), and caps `Transfer.didReceive` to `length` on oversized `206` responses.
- **Concurrent `.part` files, broken symlinks, and `cleanName`**: Non-kept downloads use `.part-<UUID>` so concurrent downloads never collide; `moveIntoPlace` checks `lstat` for symlinks (including broken ones) and uses atomic `rename`; `cleanName` strips NUL bytes and leading dots.
- **`SHA256Hex.find` with spaces**: Removed the `parts.last` fallback so `"App.dmg"` never matches `<hash>  My App.dmg`.
- **Origin port normalization & rate-limit retry**: `Redirects` normalizes default ports (`https`→443, `http`→80) when comparing origins, and `Retrying.wait` falls back to `policy.wait` (with ±25% jitter) when `rateLimited(until: nil)`.
- **`GitHubRelease` & `ReleaseVersion`**: `GitHubRelease.all` honors `Link` `rel="next"` headers (so Gitea/Forgejo 50-item caps don't truncate), matches sidecar checksums case-insensitively, and encodes `owner`/`repo` via `appending(component:)`; `ReleaseVersion.compare` preserves non-numeric core suffixes (`"1.2a" != "1.0"`) and compares numeric runs inside prerelease identifiers numerically (`"rc2" < "rc10"`).

## 2026-12-21 Kept part file already at 100% was wiped on 416

Symptom: With `keepsPartialFile: true`, a part file that already held every byte sent `Range: bytes=<total>-`, received `416 Content-Range: bytes */<total>`, and threw `Restart`, deleting the part file and re-downloading from zero.
Cause: `Transfer` treated every `416` response as `Restart` without checking whether `Content-Range` confirmed the file was already complete.
Fix: `ContentRange.unsatisfiedTotal` parses `bytes */<total>`; when `total == sink.written`, `Transfer` completes cleanly and lets the SHA-256 check verify the file.
Test: `alreadyCompletePartFileOn416VerifiesWithoutRedownloading`.
Rule: On 416, check whether the server's `bytes */<total>` matches the bytes already on disk before restarting.

## 2026-12-21 Redirects kept Authorization across scheme downgrades and could drop Accept-Encoding

Symptom: A redirect from `https://host` to `http://host` kept the `Authorization` header because only the host was compared; `Accept-Encoding: identity` was not explicitly carried across redirects.
Cause: `Redirects.carry` checked only `url.host` and carried only `Range` and `If-Range`.
Fix: Compare host, scheme, and port (full origin) before keeping `Authorization`, and carry `Accept-Encoding` alongside `Range` and `If-Range`.
Test: `redirectsDropAuthorizationOnSchemeDowngradeAndKeepAcceptEncoding`.
Rule: Authorization is scoped to an origin (scheme + host + port), not a hostname alone.

## 2026-12-09 A build behind a fixed link looked unknown after a network blip

Symptom: `Download.stamp(of:)` returned nil when the first HEAD request met a 503 or a Wi-Fi drop, so an app comparing stamps saw "can't tell" while every download of the same URL would have ridden it out.
Cause: `stamp` sent its request straight to the session, outside `Retrying.run`.
Fix: `stamp` runs its HEAD request through `Retrying.run(options.retry)`, like `data` and the downloads.
Rule: every request the kit sends goes through `Retrying.run` with the caller's `RetryPolicy`; none talks to the session directly.

## 2026-12-09 A lone hash in a checksums file was taken for any file

Symptom: `SHA256Hex.find(for: "game.zip", in: text)` returned the hash of a checksums.txt that held one bare hash and no name, whatever name was asked, and `GitHubRelease.checksum(for:)` gave that hash to every asset of a release whose checksums.txt was like that; the download then failed with `checksumMismatch` for a file that was fine.
Cause: `find` accepted a file of one bare hash as the answer for any `fileName`, without knowing which file the checksums were written for.
Fix: `SHA256Hex.find(for:in:from:)` takes the checksums file's name and accepts a bare hash only from "<fileName>.sha256", ".sha256sum" or ".sha256.txt"; without it, only a line naming the file counts. `GitHubRelease.checksum(for:)` passes the asset's name.
Rule: a value that doesn't name what it belongs to (a bare hash, a bare version) is only taken when the container's own name ties it to what was asked.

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
