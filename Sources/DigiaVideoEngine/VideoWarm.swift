import Foundation

import DigiaMediaCache

/// What a warm fetches into its cache. The engine warms only `.video`; the host SDK warms images
/// and Lottie files into its own caches.
public enum MediaPrefetchKind: Sendable {
    case image
    case lottie
    case video
}

/// The first bytes of a video a warm fetches when the caller doesn't say.
public let defaultWarmVideoBytes = 512 * 1_024

/// Warms the first `bytes` of a video into `store`, the range cache the player reads, so a later
/// render reuses them. Something already cached makes no request. Answers the bytes delivered: 0
/// for an unusable URL, one the range cache doesn't carry (HLS, `file://`), and a warm that was
/// cancelled or failed. A failed warm is silent: the render that follows reports its own health.
@discardableResult
public func warmVideoBytes(_ url: String, bytes: Int? = nil, store: MediaRangeCacheStore) async -> Int {
    guard let parsed = mediaUsableURL(url) else { return 0 }
    // HLS and file URLs have nothing to warm in the range cache.
    guard MediaResourceLoader.isCacheable(parsed) else { return 0 }
    let asked = bytes ?? defaultWarmVideoBytes
    do {
        try await store.warm(url: parsed, offset: 0, length: asked)
    } catch {
        return 0
    }
    // A video shorter than the window delivers all of it, not the window.
    let total = await store.contentInfo(for: parsed)?.contentLength ?? MediaContentInfo.unknownLength
    return total >= 0 ? min(asked, Int(total)) : asked
}
