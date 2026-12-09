# Fix log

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
