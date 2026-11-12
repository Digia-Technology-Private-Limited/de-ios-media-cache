import AVFoundation
import Foundation

import DigiaMediaCache

/// URLs a wrapper may fetch: non-blank, fully resolved (no `{{variable}}` template tokens left),
/// parseable and with a scheme. Anything else is an unusable URL: the wrapper draws its still
/// without fetching and reports `invalid_url`.
public func mediaUsableURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("{{"),
        let url = URL(string: trimmed), url.scheme != nil
    else { return nil }
    return url
}

/// A remote item reads through the range cache (one download serves playback and the cache);
/// `file://` and URLs the cache scheme can't carry play directly.
@MainActor
public func mediaVideoItem(for url: URL, loader: MediaResourceLoader) -> AVPlayerItem {
    if url.isFileURL { return AVPlayerItem(url: url) }
    return loader.playerItem(for: url) ?? AVPlayerItem(url: url)
}
