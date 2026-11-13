import AVFoundation
import Foundation

import DigiaMediaCache

/// Why a video failed, as the engine sees it. It carries no health strings: each SDK maps it to
/// its own (the core to `http_4xx` / `decode`, the Flutter plugin to its channel map).
public enum VideoFailure: Equatable, Sendable {
    /// The server answered this HTTP status.
    case http(Int)
    /// The bytes are not a playable video.
    case decode
    /// Anything else: a network or server fault, which is not reported.
    case network
    /// No hardware decoder is free, or the media services were reset: not a content failure. The
    /// showing replaces another video's player or shows its still, never the failed box.
    case decoderBusy
}

/// The failure of `item`, with `error` the one AVFoundation reported (the item's own error when
/// nil). The rules moved here from the core's `mediaFailureCause(playerItem:)` and
/// `mediaCacheHTTPStatus(in:)`, which matched the Flutter plugin's.
@MainActor
public func videoFailure(of item: AVPlayerItem, error: Error? = nil) -> VideoFailure {
    videoFailure(error: error ?? item.error, errorLogStatus: item.errorLog()?.events.last?.errorStatusCode)
}

/// The rules of `videoFailure(of:error:)`, given the item's last error-log status.
func videoFailure(error: Error?, errorLogStatus: Int?) -> VideoFailure {
    // A stream has no loader: its 4xx is in the item's error log.
    if let status = errorLogStatus, (400..<500).contains(status) { return .http(status) }
    // Through the range cache the HTTP status arrives as an underlying error of the item's.
    if let status = videoCacheHTTPStatus(in: error) { return .http(status) }
    // The codes that say the bytes are not a playable video. Random bytes in an mp4 fail with
    // AVFoundation -11829 `.fileFailedToParse` over an OSStatus -12848. The server codes -11849
    // `.failedToLoadMediaData` and -11850 `.serverIncorrectlyConfigured` stay network faults.
    switch (error as? AVError)?.code {
    // -11839: no decoder free now; -11819: the media services were reset, which drops every
    // decoder. Neither says anything about the bytes.
    case .decoderTemporarilyUnavailable?, .mediaServicesWereReset?:
        return .decoderBusy
    case .decodeFailed?, .fileFormatNotRecognized?, .fileFailedToParse?, .failedToParse?,
         .undecodableMediaData?, .invalidSourceMedia?:
        return .decode
    default:
        return .network
    }
}

/// The HTTP status the range cache failed a loading request with, searched through the
/// error's underlying errors. AVFoundation keeps the code but re-wraps it as an OSStatus, so a
/// positive OSStatus in the HTTP range counts too (real OSStatus errors are negative).
///
/// A stream bypasses the cache, and its playlist's 4xx leaves the item's error log empty. Only a
/// 404 is mapped: CoreMedia's "HTTP 404: File Not Found" (-12938). A 400, 403 or 410 arrives as
/// another CoreMedia code (-16845, -12660, -12668) and stays silent.
func videoCacheHTTPStatus(in error: Error?) -> Int? {
    var current = error.map { $0 as NSError }
    while let nsError = current {
        if nsError.domain == MediaResourceLoader.httpStatusErrorDomain { return nsError.code }
        if nsError.domain == NSOSStatusErrorDomain, (100..<600).contains(nsError.code) { return nsError.code }
        if nsError.domain == "CoreMediaErrorDomain", nsError.code == -12938 { return 404 }
        current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return nil
}
