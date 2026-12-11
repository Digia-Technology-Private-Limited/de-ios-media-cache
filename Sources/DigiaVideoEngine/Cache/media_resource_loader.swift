// Derived from VIMediaCache (MIT), Copyright (c) 2016 Vito Zhang <vvitozhang@gmail.com>.
//
// The MIT License (MIT)
// Copyright (c) 2016 Vito Zhang <vvitozhang@gmail.com>
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

import AVFoundation
import Foundation

/// AVAssetResourceLoaderDelegate that routes playback through the range cache.
/// Origin URLs are wrapped in a private `digia-media-cache-<origin scheme>` scheme (never
/// touching the network, so no ATS exception is needed); the delegate runs on
/// its own serial queue, never the main thread.
/// Its mutable state is confined to `delegateQueue`, so it can be shared across threads.
public final class MediaResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let scheme = "digia-media-cache"

    /// The error domain a loading request fails with when the origin answers an HTTP error
    /// status; the code is the status. AVFoundation reports it as the player item's underlying
    /// error.
    public static let httpStatusErrorDomain = "tech.digia.engage.media.cache.http"

    /// Wraps an origin URL in the private cache scheme by prefixing its scheme:
    /// `https://host/a.mp4` becomes `digia-media-cache-https://host/a.mp4`. Only the scheme
    /// changes, because nesting the whole origin after `scheme://` puts its `:` in the host
    /// part, which iOS 17 drops when parsing (`https//host`), so every cached video failed.
    /// Nil when the origin cannot be represented (the caller then loads it directly, uncached).
    public static func assetURL(for url: URL) -> URL? {
        URL(string: scheme + "-" + url.absoluteString)
    }

    /// False for streams and anything that is not a plain http(s) file. A stream is
    /// recognised by its path the way Android's Media3 `Util.inferContentType` does:
    /// HLS `.m3u8`, DASH `.mpd`, Smooth Streaming `.ism`/`.isml` (optionally
    /// `/Manifest`, `/Manifest(format=…)`), so both stacks bypass the same URLs.
    public static func isCacheable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        let path = url.path.lowercased()
        if path.hasSuffix(".m3u8") || path.hasSuffix(".mpd") { return false }
        return path.range(of: #"\.isml?(/manifest(\(.+\))?)?$"#, options: .regularExpression) == nil
    }

    /// Recovers the origin URL from a wrapped asset URL. Nil for foreign URLs.
    public static func originURL(from assetURL: URL) -> URL? {
        let prefix = scheme + "-"
        guard assetURL.scheme?.hasPrefix(prefix) == true else { return nil }
        let absolute = assetURL.absoluteString
        guard absolute.hasPrefix(prefix) else { return nil }
        return URL(string: String(absolute.dropFirst(prefix.count)))
    }

    private let store: MediaRangeCacheStore
    private let delegateQueue = DispatchQueue(label: "tech.digia.engage.media.cache", qos: .userInitiated)
    /// Confined to `delegateQueue`.
    private var loaders: [String: URLAssetLoader] = [:]

    public init(store: MediaRangeCacheStore? = nil) {
        self.store = store ?? MediaRangeCacheStore.shared()
        super.init()
    }

    /// Origins that answered without a size this session (no Content-Length and no
    /// Content-Range total), by cache identity. Never cached: their items play the origin.
    private static let sizeUnknownOrigins = OriginSet()

    /// Origins the last fetch could not reach (a network fault), by cache identity, until one
    /// answers again.
    private static let unreachableOrigins = OriginSet()

    static func setUnreachable(_ url: URL, _ unreachable: Bool) {
        if unreachable { unreachableOrigins.insert(mediaCacheIdentity(for: url)) } else { unreachableOrigins.remove(mediaCacheIdentity(for: url)) }
    }

    /// Whether the cache's last fetch of `url` failed for the network (offline, the origin not
    /// reachable), and none has answered since.
    public static func isUnreachable(_ url: URL) -> Bool {
        unreachableOrigins.contains(mediaCacheIdentity(for: url))
    }

    static func markSizeUnknown(_ url: URL) {
        sizeUnknownOrigins.insert(mediaCacheIdentity(for: url))
    }

    /// Whether `url` answered the cache without a size this session: its video plays straight
    /// from the network, uncached.
    public static func isSizeUnknown(_ url: URL) -> Bool {
        sizeUnknownOrigins.contains(mediaCacheIdentity(for: url))
    }

    /// Builds a player item that reads through the range cache.
    /// HLS playlists and live streams bypass the cache: AVPlayer fetches their
    /// segments itself, so the item is built from the origin URL. So is an origin
    /// that gave no size (`isSizeUnknown`).
    public func playerItem(for url: URL) -> AVPlayerItem? {
        guard Self.isCacheable(url), !Self.isSizeUnknown(url) else { return AVPlayerItem(url: url) }
        guard let assetURL = Self.assetURL(for: url) else { return nil }
        let asset = AVURLAsset(url: assetURL)
        asset.resourceLoader.setDelegate(self, queue: delegateQueue)
        return AVPlayerItem(asset: asset)
    }

    /// Stops serving `item`'s requests. AVFoundation sends no `didCancel` for the requests of an
    /// item it lets go, so without this the cache keeps reading the file, to its end, for requests
    /// nobody will consume. Call it when a player drops or replaces `item`. Other items of the same
    /// URL keep loading.
    public func cancelLoading(for item: AVPlayerItem) {
        guard let asset = item.asset as? AVURLAsset else { return }
        let owner = ObjectIdentifier(asset.resourceLoader)
        let store = store
        delegateQueue.async { [weak self] in
            self?.loaders.values.forEach { loader in
                loader.cancel(owner: owner)
                // A whole-file download nobody reads any more stops with its item.
                if loader.isIdle {
                    let url = loader.url
                    Task { await store.abandonUnreadFetches(url: url) }
                }
            }
        }
    }

    public func cancelAll() {
        delegateQueue.async { [weak self] in
            guard let self else { return }
            for loader in self.loaders.values {
                loader.cancelAll()
            }
            self.loaders.removeAll()
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate (all on delegateQueue)

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let requestURL = loadingRequest.request.url,
            let origin = Self.originURL(from: requestURL)
        else {
            return false
        }
        let key = requestURL.absoluteString
        let loader: URLAssetLoader
        if let existing = loaders[key] {
            loader = existing
        } else {
            loader = URLAssetLoader(url: origin, store: store, queue: delegateQueue)
            loader.onIdle = { [weak self, weak loader] in
                guard let self, let loader else { return }
                self.delegateQueue.async { [weak self] in
                    guard let self else { return }
                    if loader.isIdle {
                        self.loaders[key] = nil
                    }
                }
            }
            loaders[key] = loader
        }
        loader.add(AVAssetLoadingRequestAdapter(loadingRequest), owner: ObjectIdentifier(resourceLoader))
        return true
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        guard let requestURL = loadingRequest.request.url else { return }
        loaders[requestURL.absoluteString]?.remove(AVAssetLoadingRequestAdapter(loadingRequest))
    }
}

private final class OriginSet: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: Set<String> = []

    func insert(_ identity: String) { lock.withLock { _ = identities.insert(identity) } }
    func remove(_ identity: String) { lock.withLock { _ = identities.remove(identity) } }
    func contains(_ identity: String) -> Bool { lock.withLock { identities.contains(identity) } }
}
