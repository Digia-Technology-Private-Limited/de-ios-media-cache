# Changelog

## [1.1.0] - 2026-12-21

- Re-rank a pooled video player in place and let opted-in Reels playback remember unavailable links for the session. Transient HTTP failures remain retryable.
- Let opted-in prewarming continue around an unavailable page and resume prepared playback from its saved position.
- Support responsive seeking during an opted-in drag and exact seeking on release.
- Return abandoned player leases to the pool and detach video layers when a player is released.

## [1.0.2] - 2026-12-14

### Improvements

- Elapsed time is measured with a monotonic clock instead of `ProcessInfo.systemUptime`, matching the Android engine.

## [1.0.1] - 2026-12-14

### Bug Fixes

- Added a privacy manifest declaring the engine's file timestamp and system uptime use, so App Store uploads are not flagged.

## [1.0.0] - 2026-12-12

### New Features

- Video player pool: shared players reused across videos, with automatic recovery when the decoder is busy.
- `VideoShowing` runs one video's playback logic (first frame, loader, failure, resume) without a view.
- One Digia video plays sound at a time, and another app's audio mutes it instead of pausing it.
- A video that loses its network keeps its last frame and plays on when the network returns.
- Offline, a partly cached video plays its cached part, and a video no decoder can read fails at once.
- Range cache for progressive videos, split out of the core SDK, including after the app is killed; HLS, DASH and SmoothStreaming bypass the cache.
- `StoryDownloadPlan` warms the neighbouring story pages and backs off on slow links and Low Data Mode.
- `SplashVideoPlayer` plays a local launch-splash video muted, once, and holds its last frame.
- `mediaCacheIdentity(of:)` returns the cache identity of a URL string, matching Android and the backend.
