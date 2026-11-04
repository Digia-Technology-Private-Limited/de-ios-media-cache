# Changelog

## [Unreleased]

- Builds on Xcode 26.6 / Swift 6.3: the resource-loader delegate methods are public.
- The cache key drops signing and expiry query parameters, the same list as Android (S3 `X-Amz-*`, CloudFront `Signature`/`Expires`/`Key-Pair-Id`/`Policy`, Azure SAS `sig`/`se`/`st`/`sp`/`sv`, GCS `GoogleAccessId`, `token`), so two signatures of one file share an entry. Every other parameter keeps its original encoding.
- When the origin reports a different total length for an entry, its stored bytes are dropped before new ones are written, so a replaced file is never stitched to the old one.
- Streams (HLS `.m3u8`, DASH `.mpd`, Smooth Streaming `.ism`/`.isml`, matched by path as Android does) and non-http(s) URLs bypass the cache.
- An HTTP error status fails the loading request with `MediaResourceLoader.httpStatusErrorDomain` and the status as its code.
- `MediaResourceLoader` is `Sendable`.

## 1.0.0

Initial release, split from `de_ios_core` without changing cache behavior.
