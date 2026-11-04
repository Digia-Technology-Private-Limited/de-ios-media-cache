# Changelog

## [Unreleased]

- Builds on Xcode 26.6 / Swift 6.3: the resource-loader delegate methods are public.
- The cache key drops signing and expiry query parameters (S3 `X-Amz-*`, CloudFront `Signature`/`Expires`/`Key-Pair-Id`/`Policy`, Azure `sig`/`se`, `token`), so two signatures of one file share an entry.
- HLS (`.m3u8`) and non-http(s) URLs bypass the cache.
- An HTTP error status fails the loading request with `MediaResourceLoader.httpStatusErrorDomain` and the status as its code.
- `MediaResourceLoader` is `Sendable`.

## 1.0.0

Initial release, split from `de_ios_core` without changing cache behavior.
