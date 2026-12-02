# DigiaVideoEngine

Internal video engine for **Digia Engage**: the byte-range disk cache (`Sources/DigiaVideoEngine/Cache`),
the player pool, and the story download plan, in one module. This is consumed by
`de_ios_core` and the Flutter plugin; applications should depend on Digia Engage, not this package directly.

The range cache is a Swift 6 port derived from VIMediaCache (MIT; see `NOTICE`). It stores partial byte
ranges, shares an in-flight fetch among concurrent readers, persists a range index, and routes
AVFoundation loading requests through `MediaResourceLoader`.

## Public surface

- `MediaRangeCacheStore`: one actor-backed store per cache folder.
- `MediaResourceLoader`: AVFoundation resource-loader bridge for cached player items.
- `RangeFetchClient`, `RangeFetchResponse`, and `URLSessionRangeFetchClient`: the injectable
  fetch boundary used by the SDK and its contract tests.

All other implementation types remain module-internal. The package has no SDK, UI, or third-party
dependencies.

## Consumption

Swift Package Manager product: `DigiaVideoEngine` (the former `DigiaMediaCache` product is merged in; Swift type names are unchanged).

CocoaPods pod: `DigiaVideoEngine`.

This package is an internal dependency and is not intended to be a standalone application API.
