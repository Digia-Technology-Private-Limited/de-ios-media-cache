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
- Video engine: `DigiaVideoPlayer` (one AVPlayer with play, seek, level and loop; `seek(toMillis:)`
  is exact, `seek(toMillis:exact:)` is loose when `exact` is false) and `DigiaVideoPlayerObserver`;
  `VideoPlayerPool` with `PoolPriority`, `DeviceClass` and the pool sizing functions; `VideoShowing`
  with `VideoShowingSpec`, `VideoShowingState` and `VideoShowingFailure`; `StoryHandover` and
  `storyRailHandover`; `StoryDownloadPlan`, `StoryPlanDriver` and the slow-network types
  (`SlowNetworkSource`, `PathSlowNetworkSource`, `SlowNetworkThroughput`); `PlaybackOwner`,
  `SoundOwner` and `SoundSessionPort`; `SplashVideoPlayer`; `VideoFailure`; the warm helpers
  (`warmVideoBytes`, `MediaPrefetchKind`); `mediaUsableURL` and `mediaVideoItem`; and the debug
  snapshots (`VideoEngineDebug`).

Opt-ins the reels surfaces use; each is off by default, so every other caller behaves as before:
`VideoShowingSpec.usesNegativeCache` and `StoryPlanDriver.usesNegativeCache` (a link that failed
with a 4xx other than 408, 429 and 416, or as an invalid URL, fails at once with no borrow and no
request; the pool's `recordFailure` and `borrowUnlessKnownFailed`),
`VideoShowingSpec.holdsFirstFrameForStartSeek` (the first-frame report waits for the start seek),
`StoryPlanDriver.startOf` (where a player the driver takes opens, per page) and
`StoryPlanDriver.reRanksKeptHolds` (kept holds are re-ranked as soon as the new page is named).

All other implementation types remain module-internal. The package has no SDK, UI, or third-party
dependencies.

## Consumption

Swift Package Manager product: `DigiaVideoEngine` (the former `DigiaMediaCache` product is merged in; Swift type names are unchanged).

CocoaPods pod: `DigiaVideoEngine`.

This package is an internal dependency and is not intended to be a standalone application API.
