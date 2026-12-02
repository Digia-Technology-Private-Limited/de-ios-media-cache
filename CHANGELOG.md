# Changelog

## [Unreleased]

- Mobile data is no longer slow. `slowNetworkFor` and `PathSlowNetworkSource` counted `isExpensive` (any cellular link or hotspot) as slow, so `StoryDownloadPlan.plan(slowNetwork: true)` kept only the current page's player plus the next page's first bytes on every mobile-data connection, even 5G, and every swipe started cold. Slow is now Low Data Mode on (`isConstrained`) or the last warmed range measured below 1500 kbps; `isExpensive` alone votes nothing (the `isExpensive` parameter stays and is ignored). A consumer that treated a cellular link as slow now plans the full window there.

- The pool's wait queue is gone. `VideoPlayerPool.wait(key:url:priority:wantsPlay:onAvailable:)`, `updateWait(_:wantsPlay:)`, `cancelWait(_:)` and the `post` parameter of `init` (only the queue's wake-up used it) are removed. No showing has waited since the live-player ceiling went (2026-11-13), none of the SDKs called them, and Android's pool has no queue either. Breaking only for a caller that used them.

- `VideoShowingState` names match Android: `.pending` is only before the first borrow of the current URL, and `.waiting` is a showing that had a player and is on its still without one (its player was taken, its decoder was busy, or the OS reclaimed it), until it borrows again, fails or closes. Both used to read `.pending`, and `.waiting` was never produced. Behaviour is unchanged apart from the name: a consumer that treated `.pending` as "on the still" now sees `.waiting` after a loss.

- Switching apps keeps warm players. Entering the background no longer destroys every free player and the story's previous-page hold, which left a user who came back after a few seconds on a cold rail and a cold back-swipe. `observeMemoryPressure()` now calls the new `VideoPlayerPool.onBackground()` there: every free player lets go of its item (the decoder is freed and the range cache stops downloading, the playhead is kept) but the player and every hold stay, and the next borrow resumes at the playhead. A memory warning still runs `onMemoryPressure()` and destroys them. Additive: `onBackground()`.

- One Digia video makes sound at a time. `VideoPlayerPool.sound` (`SoundOwner`) says which; a `VideoShowing` whose player is audible and playing claims it, and the video that loses it, or is refused it, is muted and told through the new `VideoShowing.onMutedByOther`. A story page and a change the user made take the sound from anyone; a mount, autoplay or resume never takes it from a user's choice. The shared `AVAudioSession` follows the owner (`SoundSession`): a session still at the system default becomes `.ambient` at the pool's first borrow, `.playback` (active) while a video is audible, and the host's own category again after; a category the host chose is left alone until a video is audible. Additive: `DigiaVideoPlayerObserver.videoPlayer(_:levelChangedVolume:muted:)` (default empty, sent from `setVolume` and `setMuted`), `DigiaVideoPlayer.isAudible`, `SoundOwner`, `SoundClaimant`.

- One product: the range cache (`MediaRangeCacheStore`, `MediaResourceLoader`, `RangeFetchClient` and the rest) moves into the `DigiaVideoEngine` module, which is now the only SwiftPM product and pod. `DigiaMediaCache` (product, target, podspec) is gone; neither was published. Swift type names are unchanged, so consumers only swap `import DigiaMediaCache` for `import DigiaVideoEngine`.

- Builds on Xcode 26.6 / Swift 6.3: the resource-loader delegate methods are public.
- The cache key drops signing and expiry query parameters, the same list as Android (S3 `X-Amz-*`, CloudFront `Signature`/`Expires`/`Key-Pair-Id`/`Policy`, Azure SAS `sig`/`se`/`st`/`sp`/`sv`, GCS `GoogleAccessId`, `token`), so two signatures of one file share an entry. Every other parameter keeps its original encoding.
- When the origin reports a different total length for an entry, its stored bytes are dropped before new ones are written, so a replaced file is never stitched to the old one.
- Streams (HLS `.m3u8`, DASH `.mpd`, Smooth Streaming `.ism`/`.isml`, matched by path as Android does) and non-http(s) URLs bypass the cache.
- An HTTP error status fails the loading request with `MediaResourceLoader.httpStatusErrorDomain` and the status as its code.
- `MediaResourceLoader` is `Sendable`.
- A loading request that starts at the next byte of a running fetch continues that fetch instead of fetching the bytes again. AVPlayer cancels its first to-end request part way through a first view and asks again from the byte it stopped at; that used to download the rest of the file twice. A cancelled request no longer cancels its fetch at once: the fetch keeps running for the requests still on it, and with none left it is cancelled after 2 s (or stops earlier at bytes already stored). The 2 s starts whenever the last reader leaves, whether it was cancelled or finished its window, so a fetch never runs on for nobody beyond that: an orphan costs at most 2 s more download, or less if its window ends sooner.
- Fetches and readers are keyed by a counter instead of object addresses, so a cancellation queued for a finished fetch can't hit a newer one.
- `MediaResourceLoader.cancelLoading(for:)` stops serving one player item. AVFoundation sends no `didCancel` for the requests of an item a player lets go, so before this the cache kept downloading such an item's file to its end. A player calls it when it drops or replaces an item; other items of the same URL keep loading. Additive: nothing changes until it is called.

## 1.0.0

Initial release, split from `de_ios_core` without changing cache behavior.
