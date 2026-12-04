import SwiftUI
import ImageIO
import UIKit
import libwebp

// MARK: - Joe TV image pipeline (Team UI-5, per UI-1 Part B)
//
// Replaces AsyncImage on every poster/logo/photo path:
//  - app-owned URLSession, 8 connections per host (the system default of 6
//    and AsyncImage's shared session were part of the measured slowness)
//  - in-flight dedupe: one network task per (URL, size bucket), shared by
//    every view asking for it; a view disappearing NEVER cancels the load —
//    the task lives in the pipeline, so the poster is cached for the next
//    appearance instead of restarting
//  - explicit URLCache use: the session is configured with URLCache.shared
//    (the 64 MB / 512 MB "joetv-images" cache installed in JoeTVApp.init)
//    and every request uses .returnCacheDataElseLoad, so a cached poster
//    renders on cold open with no network wait
//  - decoded-bitmap NSCache (cost cap derived from available
//    memory at init, clamped 48–120 MB): decoded posters are kept
//    downscaled, never as full-size originals (a 2000×3000 poster is
//    ~24 MB decoded — it is decoded ONCE at display size via ImageIO)
//  - rail-ordered prefetch: PhimStore warms each rail's posters as the rail
//    lands (rails land in home order, so the next rail is always warming
//    while the owner reads the current one); the root warms Continue
//    Watching / favourites posters at launch.
//  - v2.0.2 (P1): loads retry transient failures with a bounded
//    policy (a single failure no longer fossilises a placeholder
//    for a view's life), and prefetch drains through a
//    3-worker cap instead of one detached task per URL.

/// Swift 6: @unchecked Sendable — all mutable state (the
/// in-flight table, the prefetch backlog/counter, the TMDB
/// poster-path memo) is touched only under `lock`; the decoded
/// bitmap cache is an NSCache (thread-safe by design) and the
/// URLSession is thread-safe. Loads run in detached tasks and
/// publish only through those guarded structures.
final class JoeImagePipeline: @unchecked Sendable {
    static let shared = JoeImagePipeline()

    private let session: URLSession
    private let decoded = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// Prefetch backlog + running-worker count (v2.0.2, P1),
    /// both guarded by `lock`. See prefetch(_:targetPixels:).
    private var prefetchBacklog: [(url: URL, bucket: Int, key: String)] = []
    private var prefetchActive = 0
    /// v2.1.1 (WS-E, POSTER-PERF-DIAG §9 fix 4): how many
    /// userInitiated loads (image(for:) calls) are currently
    /// awaiting the network. While this is non-zero the
    /// prefetch pump is paused — first-screen cards stop
    /// competing with below-the-fold warming for the shared
    /// 8-per-host pool. Guarded by `lock`, like the rest.
    private var userInitiatedInFlight = 0
    /// How many prefetch-originated loads may be inside the
    /// network at once. The session allows 8 connections per
    /// host; capping warm-up at 3 leaves the rest of the pool
    /// to the loads the owner is actually looking at.
    private static let prefetchWorkers = 3

    private init() {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.urlCache = URLCache.shared
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
        // v2.0.8 (Phase 7b): the decoded-cache budget is
        // DERIVED from the memory actually available to the
        // process at launch, not fixed: 6% of
        // os_proc_available_memory(), clamped to
        // [48 MB, 120 MB] — the old fixed 120 MB survives
        // only as the ceiling. Derivation: the floor box is
        // the Apple TV 4K 1st gen (A10X, 3 GB RAM, owner
        // decision 2026-11-16); a poster's decoded cost is
        // w×h×4 (1.32 MB at the 480×720 display size), so
        // even the 48 MB floor holds ~36 display-size
        // posters, and the clamp keeps the cache a small
        // fraction of whatever the weakest box grants the
        // app. The per-app memory ceiling on A10X is NOT
        // published by Apple and is still to be
        // device-measured — this fraction is an engineering
        // budget under that unknown ceiling, not a claim
        // about it. Count limit unchanged.
        let available = os_proc_available_memory()
        let derived = available > 0
            ? Int(Double(available) * 0.06) : 120 * 1024 * 1024
        decoded.totalCostLimit = min(120 * 1024 * 1024,
                                     max(48 * 1024 * 1024, derived))
        decoded.countLimit = 600
    }

    /// Size buckets (pixels) keep cache keys stable across call sites that
    /// ask for near-identical sizes.
    static func bucket(forPixels px: Int) -> Int {
        for b in [240, 480, 720, 960, 1440, 1920] where px <= b { return b }
        return 1920
    }

    private static let bucketsLargestFirst = [1920, 1440, 960, 720, 480, 240]

    private func key(_ url: URL, _ bucket: Int) -> String {
        "\(url.absoluteString)|\(bucket)"
    }

    /// Synchronous decoded-cache read — a warm poster is available to the
    /// view's first render, with no task hop and no network wait.
    func cachedImage(for url: URL?, targetPixels: Int) -> UIImage? {
        guard let url else { return nil }
        return decoded.object(forKey: key(url, Self.bucket(forPixels: targetPixels)) as NSString)
    }

    /// Synchronous decoded-cache read at ANY size bucket, largest
    /// first (v2.0.1 — the Android FIX4 peek, tvOS form). The band
    /// layers ask for a full-size decode, but a smaller decode of
    /// the same URL — the tapped card's 720, the header's 960 —
    /// is already on the device and can paint the band's first
    /// frame instantly; the layer's own load then upgrades it
    /// once when the full decode lands.
    func cachedImageAnySize(for url: URL?) -> UIImage? {
        guard let url else { return nil }
        // claude/opt-3: this runs on EVERY render of a band layer
        // (JoeBandImage.image is a computed property read by body).
        // The URL's absoluteString is now built once per call
        // instead of once per bucket (6 → 1); the keys, the probe
        // order and the result are identical to key(url, b).
        let base = url.absoluteString + "|"
        for b in Self.bucketsLargestFirst {
            if let hit = decoded.object(forKey: (base + String(b)) as NSString) {
                return hit
            }
        }
        return nil
    }

    /// TMDB poster-path resolutions for the slot fallback
    /// ladder (JoeRemoteImage): tmdbId|type → poster path,
    /// cached for the session, NEGATIVES included ("" = TMDB
    /// has no poster for this identity — a card must not
    /// re-ask on every appearance). Guarded by `lock`, like
    /// the rest of the pipeline's mutable state.
    private var tmdbPosterPaths: [String: String] = [:]

    /// The record's TMDB poster as a w500 URL (the house
    /// poster size — F4K posters already ARE TMDB w500), or
    /// nil when TMDB carries no poster for the identity.
    /// The path lookup rides TMDBClient.posterPath; the
    /// bitmap itself then loads through the normal pipeline
    /// (dedupe + both caches) at the caller's bucket.
    func tmdbPosterURL(tmdbId: String, type: String) async -> URL? {
        guard !tmdbId.isEmpty else { return nil }
        let k = "\(tmdbId)|\(type)"
        // Swift 6: scoped withLock — lock()/unlock() are
        // unavailable from asynchronous contexts.
        let hit = lock.withLock { tmdbPosterPaths[k] }
        if let hit {
            return hit.isEmpty ? nil
                : URL(string: "https://image.tmdb.org/t/p/w500" + hit)
        }
        let path = await TMDBClient.posterPath(tmdbId: tmdbId, type: type)
        lock.withLock {
            if tmdbPosterPaths[k] == nil { tmdbPosterPaths[k] = path ?? "" }
        }
        guard let path, !path.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/w500" + path)
    }

    func image(for url: URL?, targetPixels: Int) async -> UIImage? {
        guard let url else { return nil }
        let bucket = Self.bucket(forPixels: targetPixels)
        let k = key(url, bucket)
        if let hit = decoded.object(forKey: k as NSString) { return hit }
        // Swift 6: the in-flight table read/write is one
        // scoped withLock critical section. No await happens
        // inside it — the detached task is only CREATED here;
        // the await on its value happens after the lock has
        // been released, exactly as before.
        let task: Task<UIImage?, Never> = lock.withLock {
            // v2.1.1 (WS-E, §9 fix 4): every visible load —
            // a fresh task OR a join of an in-flight one —
            // counts against the prefetch pause while it is
            // awaited.
            userInitiatedInFlight += 1
            if let existing = inFlight[k] {
                return existing
            }
            let created = Task.detached(priority: .userInitiated) {
                let started = DispatchTime.now()  // claude/opt: PerfStats
                let img = await Self.load(url: url, bucket: bucket,
                                          session: self.session, decoded: self.decoded,
                                          userInitiated: true)
                self.removeInFlight(k)
                if img != nil { PerfStats.imageLoaded(since: started) }
                return img
            }
            inFlight[k] = created
            return created
        }
        let result = await task.value
        // The visible load settled: release the pause and
        // give the prefetch pump its chance to resume.
        lock.withLock {
            userInitiatedInFlight = max(0, userInitiatedInFlight - 1)
            pumpPrefetchLocked()
        }
        return result
    }

    /// Fire-and-forget warm-up at background priority; shares the in-flight
    /// dedupe and both caches with visible loads.
    ///
    /// Bounded concurrency (v2.0.2, P1): pre-fix, EVERY URL
    /// spawned its own detached task at once — one rail
    /// landing pushed ~24 requests, several rails hundreds,
    /// all competing for the session's 8 per-host connections
    /// against the visible cards (HERO-FORENSICS §D). URLs
    /// now join a FIFO backlog (home order preserved across
    /// rails) drained by at most `prefetchWorkers` loads at a
    /// time. Visible loads never touch the backlog: a URL a
    /// view asks for directly starts (or joins) its own
    /// full-priority load immediately, and a backlog entry
    /// for it is dropped when its turn comes.
    func prefetch(_ urls: [URL], targetPixels: Int) {
        let bucket = Self.bucket(forPixels: targetPixels)
        lock.withLock {
            // v2.1.1 (WS-E, §9 fix 4): the backlog takes only
            // the first ~10 posters of each call (one call =
            // one rail's posters at every current call site).
            // A cold install used to enqueue ~500 URLs across
            // all rails; the cap keeps the warming set near
            // the owner's actual reading position.
            for url in urls.prefix(10) {
                let k = key(url, bucket)
                if decoded.object(forKey: k as NSString) != nil { continue }
                if inFlight[k] != nil { continue }
                if prefetchBacklog.contains(where: { $0.key == k }) { continue }
                prefetchBacklog.append((url, bucket, k))
            }
            pumpPrefetchLocked()
        }
    }

    /// Start backlog loads up to the worker cap. MUST be
    /// called from inside a `lock.withLock` section (i.e.
    /// with `lock` held). Entries already decoded or
    /// already in flight (a visible load got there first)
    /// are dropped without consuming a worker slot.
    private func pumpPrefetchLocked() {
        // v2.1.1 (WS-E, §9 fix 4): paused while any
        // userInitiated load is in flight (see
        // userInitiatedInFlight). image(for:) re-pumps when
        // its last visible load settles.
        guard userInitiatedInFlight == 0 else { return }
        while prefetchActive < Self.prefetchWorkers,
              !prefetchBacklog.isEmpty {
            let item = prefetchBacklog.removeFirst()
            if decoded.object(forKey: item.key as NSString) != nil { continue }
            if inFlight[item.key] != nil { continue }
            prefetchActive += 1
            let k = item.key
            inFlight[k] = Task.detached(priority: .background) {
                let img = await Self.load(url: item.url, bucket: item.bucket,
                                          session: self.session, decoded: self.decoded,
                                          userInitiated: false)
                self.prefetchTaskFinished(k)
                return img
            }
        }
    }

    private func prefetchTaskFinished(_ key: String) {
        lock.withLock {
            inFlight.removeValue(forKey: key)
            prefetchActive -= 1
            pumpPrefetchLocked()
        }
    }

    private func removeInFlight(_ key: String) {
        _ = lock.withLock { inFlight.removeValue(forKey: key) }
    }

    /// One load attempt's outcome, classified for the retry
    /// policy: a decoded image; a PERMANENT failure (an HTTP
    /// 4xx other than 429 — the CDN has no such poster, and
    /// asking again inside this view's life cannot change
    /// that); or a TRANSIENT failure (a thrown error/timeout,
    /// 429, 5xx, or an undecodable body — the truncated-
    /// transfer class), which the bounded retry may still
    /// heal. Failures carry a short diagnostic string
    /// (status, or error domain/code) so a load that dies
    /// outright can be logged with its cause (FL-343
    /// instrumentation) — the pre-fix classification
    /// discarded the reason, and a dead poster left no
    /// trace in any log.
    private enum LoadOutcome {
        case image(UIImage)
        case permanent(String)
        case transient(String)
    }

    private static func attempt(url: URL, bucket: Int,
                                session: URLSession,
                                timeout: TimeInterval) async -> LoadOutcome {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        // v2.1.1 (WS-E, §9 fix 3): the per-attempt request
        // timeout is the caller's envelope — ~10 s for
        // userInitiated loads, the patient 30 s for
        // prefetch (see load(...) below). The session's own
        // 30 s config stays as the outer bound.
        request.timeoutInterval = timeout
        let fetched: (Data, URLResponse)
        do {
            fetched = try await session.data(for: request)
        } catch {
            let e = error as NSError
            return .transient("lỗi mạng \(e.domain) \(e.code)")
        }
        let (data, response) = fetched
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 429 || http.statusCode >= 500 {
                return .transient("HTTP \(http.statusCode)")
            }
            guard (200..<300).contains(http.statusCode) else {
                return .permanent("HTTP \(http.statusCode)")
            }
        } else {
            // Pre-P1 behaviour for a non-HTTP response was an
            // outright failure; keep it, classified permanent
            // so the retry never spins on it.
            return .permanent("response không phải HTTP")
        }
        guard let image = decode(data, maxPixel: bucket) else {
            return .transient("decode thất bại")
        }
        return .image(image)
    }

    /// Bounded retry (v2.0.2, P1): pre-fix, ANY load failure
    /// returned nil and the view sat on its placeholder for
    /// its entire life — one transient failure under prefetch
    /// contention fossilised an empty card (HERO-FORENSICS
    /// §D). A load now makes up to 3 attempts with short
    /// backoff (0.5 s, 1.5 s) while failures classify as
    /// transient; a permanent failure stops at once. The
    /// whole sequence lives inside the ONE in-flight task,
    /// so dedupe and cache semantics are unchanged — every
    /// view awaiting this (URL, bucket) gets the healed
    /// result, and a success is cached exactly as before.
    private static func load(url: URL, bucket: Int, session: URLSession,
                             decoded: NSCache<NSString, UIImage>,
                             userInitiated: Bool) async -> UIImage? {
        // v2.1.1 (WS-E, POSTER-PERF-DIAG §9 fix 3): the
        // visible-load envelope is cut — a userInitiated
        // load gets ~10 s per attempt and ONE retry (worst
        // placeholder ≈ 10 + 1.5 + 10 ≈ 21 s, down from
        // ~92 s); prefetch keeps the patient 30 s × 3
        // policy verbatim (the [0.5 s, 1.5 s] backoff list
        // IS the 3-attempt policy).
        let backoffs: [UInt64] = userInitiated
            ? [1_500_000_000]
            : [500_000_000, 1_500_000_000]
        let timeout: TimeInterval = userInitiated ? 10 : 30
        for i in 0...backoffs.count {
            switch await attempt(url: url, bucket: bucket, session: session,
                                 timeout: timeout) {
            case .image(let image):
                let cost = image.cgImage.map { $0.width * $0.height * 4 } ?? 0
                decoded.setObject(image, forKey: "\(url.absoluteString)|\(bucket)" as NSString, cost: cost)
                return image
            case .permanent(let why):
                // FL-343 instrumentation: a load that dies
                // outright leaves ONE line in the exported
                // diagnostic log — host + cause only, never
                // the URL (poster URLs carry no secrets,
                // but the house rule is uniform). Loads are
                // deduped by (URL, bucket) in-flight key, so
                // this fires once per dead load, not per
                // waiting view.
                DiagLog.write("IMG", "load chết hẳn host=\(url.host ?? "?") — \(why)")
                return nil
            case .transient(let why):
                if i < backoffs.count {
                    try? await Task.sleep(nanoseconds: backoffs[i])
                } else {
                    DiagLog.write("IMG", "load chết hẳn host=\(url.host ?? "?") — \(why) (đã thử \(backoffs.count + 1) lần)")
                }
            }
        }
        return nil
    }

    /// ImageIO thumbnail decode straight to display size — the full-size
    /// bitmap is never materialised. The thumbnail scales
    /// PROPORTIONALLY to the max-pixel bound (owner image-integrity
    /// rule): aspect ratio is preserved by construction, so no slot
    /// downstream can receive a stretched or pre-cropped bitmap.
    private static func decode(_ data: Data, maxPixel: Int) -> UIImage? {
        // WebP bodies go straight to the app's libwebp
        // decoder (v2.0.7, Team Poster-Fix). The v2.0.6 order
        // tried ImageIO first and reached libwebp only when
        // ImageIO returned nil — but what tvOS's ImageIO
        // actually hands back for a WebP body on device is
        // unproven, and WebP-poster titles are exactly the
        // class whose detail posters rendered top-cut on the
        // owner's TV while a JPEG through the same slot
        // rendered intact (Team Poster-Trace, 2026-11-16:
        // every provider and TMDB serve the same intact art,
        // so no selection/gate/fallback stage can explain the
        // cut — the decode leg is the exposed stage). Gated
        // on the RIFF/WEBP magic — never on a URL suffix, the
        // CDNs serve these files under opaque names. A
        // non-WebP body keeps the ImageIO path below,
        // unchanged.
        if isWebP(data) {
            return decodeWebP(data, maxPixel: maxPixel)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        return nil
    }

    /// RIFF/WEBP magic: bytes 0–3 "RIFF", bytes 8–11 "WEBP".
    private static func isWebP(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard raw.count >= 12, let base = raw.baseAddress else { return false }
            let b = base.assumingMemoryBound(to: UInt8.self)
            return b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
                && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50
        }
    }

    /// libwebp decode for WebP bodies (v2.0.6, Team Poster;
    /// since v2.0.7 decode() routes WebP here FIRST, before
    /// ImageIO is ever consulted). Tủ Phim serves its posters
    /// ONLY as WebP (cdn.phimsrv.com — measured 2026-11-16:
    /// every variant, original and 300 alike, is .webp) and
    /// some KKPhim posters are WebP too (2 of 4 sampled the
    /// same day). Pre-fix every such slot failed the load and
    /// silently fell back to the TMDB poster — a DIFFERENT
    /// poster whose own top is cropped on Love Bound (the
    /// owner's detail-page photos, 2026-11-16: missing logo
    /// band + foreheads vs the official poster).
    ///
    /// Contract, kept as close to the ImageIO path as the C
    /// API allows: the returned bitmap's longest side is
    /// ≤ maxPixel with the aspect untouched (proportional
    /// scale — never a stretch, never a crop), so the
    /// decoded cache and the slots' aspect gates see exactly
    /// what they see for a JPEG.
    ///
    /// v2.0.8 (Phase 7a): the PRIMARY path is now libwebp's
    /// ADVANCED decode API with in-decoder scaling
    /// (decodeWebPScaled): the decoder writes the bitmap at
    /// the target size directly, so the native-size bitmap
    /// is never materialised — pre-fix this was the one
    /// image path that built the full bitmap first and
    /// scaled it down afterwards. The old simple-API path
    /// survives VERBATIM as decodeWebPNative below, and any
    /// failure of the scaled path falls back to it:
    /// correctness first — the native path is device-proven
    /// for Tủ Phim posters and this path must never regress
    /// to no-image. A sanity cap (64,000,000 pixels) keeps a
    /// pathological file from materialising an unbounded
    /// bitmap on either path. Any failure of both returns
    /// nil: the load classifies, retries and falls back
    /// exactly as it did before this path existed.
    private static func decodeWebP(_ data: Data, maxPixel: Int) -> UIImage? {
        if let scaled = decodeWebPScaled(data, maxPixel: maxPixel) {
            return scaled
        }
        return decodeWebPNative(data, maxPixel: maxPixel)
    }

    /// The advanced-API scaled decode (v2.0.8, Phase 7a).
    ///
    /// PLAN CONFLICT, recorded plainly: the fix plan names
    /// WebPInitDecoderConfig + WebPGetFeatures, but in
    /// libwebp's decode.h both are `static WEBP_INLINE`
    /// wrappers — there is no exported symbol for the Swift
    /// importer to call (the pre-v2.0.8 comment on the old
    /// path rejected the config API for exactly this
    /// reason). Each wrapper's entire body is a call to its
    /// exported, version-checked Internal twin with
    /// WEBP_DECODER_ABI_VERSION, so this code calls those
    /// twins directly — WebPInitDecoderConfigInternal and
    /// WebPGetFeaturesInternal, passing the ABI-version
    /// macro the wrappers themselves pass. WebPDecode (the
    /// one-shot advanced decode) is a plain exported
    /// function and is called as named.
    ///
    /// Shape: features first (the 64M-pixel sanity cap is
    /// applied from the features' dimensions, before any
    /// decode); the target size is the SAME proportional
    /// size the old scale step computed (longest side =
    /// maxPixel, aspect preserved, never cropped); when the
    /// native size already fits the bucket, no scaling is
    /// requested and the decode is a plain advanced decode
    /// at native size. The output is an EXTERNAL RGBA buffer
    /// allocated at the (possibly scaled) size: per the
    /// advanced API's rules the buffer must outlive the
    /// WebPDecode call only, so the CGImage is built from a
    /// Data copy of it exactly as the native path builds its
    /// image from a copy of its decode buffer — after this
    /// function returns, nothing references the decoder's
    /// buffer. No WebPFreeDecBuffer call: with an external
    /// buffer there is no decoder-owned allocation to
    /// release, and the buffer here is a Swift Data whose
    /// storage the decoder must not free.
    private static func decodeWebPScaled(_ data: Data, maxPixel: Int) -> UIImage? {
        var config = WebPDecoderConfig()
        guard WebPInitDecoderConfigInternal(&config,
                Int32(WEBP_DECODER_ABI_VERSION)) != 0 else { return nil }

        let featuresOK = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return WebPGetFeaturesInternal(
                base.assumingMemoryBound(to: UInt8.self),
                data.count, &config.input,
                Int32(WEBP_DECODER_ABI_VERSION)) == VP8_STATUS_OK
        }
        guard featuresOK else { return nil }

        let w = Int(config.input.width)
        let h = Int(config.input.height)
        guard w > 0, h > 0,
              Int64(w) * Int64(h) <= 64_000_000 else { return nil }

        // The same target dimensions the old scale step
        // computed: proportional, longest side = maxPixel,
        // aspect preserved, never cropped.
        let longest = max(w, h)
        var tw = w, th = h
        if longest > maxPixel {
            let scale = Double(maxPixel) / Double(longest)
            tw = max(1, Int((Double(w) * scale).rounded()))
            th = max(1, Int((Double(h) * scale).rounded()))
            config.options.use_scaling = 1
            config.options.scaled_width = Int32(tw)
            config.options.scaled_height = Int32(th)
        }

        let bytesPerRow = tw * 4
        let byteCount = bytesPerRow * th
        var buffer = Data(count: byteCount)
        config.output.colorspace = MODE_RGBA
        config.output.width = Int32(tw)
        config.output.height = Int32(th)
        config.output.is_external_memory = 1

        let status = data.withUnsafeBytes { src -> VP8StatusCode? in
            guard let srcBase = src.baseAddress else { return nil }
            return buffer.withUnsafeMutableBytes { raw -> VP8StatusCode? in
                guard let base = raw.baseAddress else { return nil }
                config.output.u.RGBA.rgba =
                    base.assumingMemoryBound(to: UInt8.self)
                config.output.u.RGBA.stride = Int32(bytesPerRow)
                config.output.u.RGBA.size = byteCount
                return WebPDecode(
                    srcBase.assumingMemoryBound(to: UInt8.self),
                    data.count, &config)
            }
        }
        guard status == VP8_STATUS_OK,
              Int(config.output.width) == tw,
              Int(config.output.height) == th else { return nil }

        // Copy out of the decode buffer before it goes away:
        // the CGImage's provider retains this Data, so the
        // bitmap stays valid for the decoded cache's
        // lifetime. (The decoder wrote into `buffer` itself;
        // the copy keeps the hand-off identical to the
        // native path's — a provider-owned Data.)
        let copy = Data(buffer)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: copy as CFData),
              let image = CGImage(width: tw, height: th,
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: bitmapInfo, provider: provider,
                                  decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }

    /// The pre-v2.0.8 simple-API path, kept VERBATIM as the
    /// scaled path's fallback (see decodeWebP): WebPGetInfo
    /// for the same 64M-pixel sanity cap, WebPDecodeRGBA at
    /// native size, then a CGContext scale-down to the same
    /// target dimensions. Device-proven for Tủ Phim posters;
    /// any change here is a regression risk to a protected
    /// baseline, so it is intentionally untouched.
    private static func decodeWebPNative(_ data: Data, maxPixel: Int) -> UIImage? {
        var infoW: Int32 = 0
        var infoH: Int32 = 0
        let infoOK = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return WebPGetInfo(base.assumingMemoryBound(to: UInt8.self),
                               data.count, &infoW, &infoH) != 0
        }
        guard infoOK, infoW > 0, infoH > 0,
              Int64(infoW) * Int64(infoH) <= 64_000_000 else { return nil }

        var outW: Int32 = 0
        var outH: Int32 = 0
        let pixels = data.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.baseAddress else { return nil }
            return WebPDecodeRGBA(base.assumingMemoryBound(to: UInt8.self),
                                  data.count, &outW, &outH)
        }
        guard let pixels, outW > 0, outH > 0 else { return nil }
        defer { WebPFree(pixels) }

        let w = Int(outW), h = Int(outH)
        let bytesPerRow = w * 4
        // Copy out of the libwebp buffer before it is freed:
        // the CGImage's provider retains this Data, so the
        // bitmap stays valid for the decoded cache's lifetime.
        let copy = Data(bytes: pixels, count: bytesPerRow * h)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: copy as CFData),
              let full = CGImage(width: w, height: h,
                                 bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: bytesPerRow, space: space,
                                 bitmapInfo: bitmapInfo, provider: provider,
                                 decode: nil, shouldInterpolate: true,
                                 intent: .defaultIntent) else { return nil }

        let longest = max(w, h)
        guard longest > maxPixel else { return UIImage(cgImage: full) }
        let scale = Double(maxPixel) / Double(longest)
        let tw = max(1, Int((Double(w) * scale).rounded()))
        let th = max(1, Int((Double(h) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: tw, height: th,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let scaled = ctx.makeImage() else { return nil }
        return UIImage(cgImage: scaled)
    }
}

// MARK: - Pipeline-backed image view

/// Drop-in replacement for AsyncImage. Checks the decoded cache
/// synchronously at first render (cold-open posters appear instantly when
/// warm), otherwise awaits the shared pipeline load. The load is owned by
/// the pipeline: disappearing never cancels it.
///
/// IMAGE INTEGRITY (owner rule, 2026-11-15): the pipeline's ImageIO
/// thumbnail decode scales proportionally to the size bucket — it can
/// never stretch or crop. Each slot then picks its content mode:
/// poster slots pass fit (whole poster in its exact 2:3 frame);
/// hero/backdrop slots use the default fill from the 16:9 thumb.
/// The placeholder is a painted surface, so a missing image is a
/// clean painted slot, never a broken hole.
/// The shape a slot can paint (v2.0.5 aspect gate). A slot
/// declares its class; a decoded bitmap of the WRONG shape
/// is a failed load for that slot — never painted, never
/// letterboxed into a band. This is the slot-side twin of
/// JoeBandImage's chooser, which has always branched on the
/// bitmap's own aspect; every other slot used to trust the
/// field NAME the bitmap arrived under (the Tủ Phim
/// poster/thumb name swap put a 16:9 still in every 2:3
/// card). Thresholds leave a grey zone (0.85…1.2) that only
/// .any accepts, so near-square art can't flip a gated slot
/// either way.
enum JoeImageSlotClass {
    case any
    case portrait
    case landscape

    func accepts(_ image: UIImage) -> Bool {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return true }
        switch self {
        case .any: return true
        case .portrait: return w / h <= 0.85
        case .landscape: return w / h >= 1.2
        }
    }
}

struct JoeRemoteImage<Placeholder: View>: View {
    let url: URL?
    var targetPixels: Int = 480
    /// Logos and other non-poster art letterbox instead of cropping.
    var fit: Bool = false
    /// Aspect gate: the shape this slot can paint (default
    /// .any = the pre-gate behaviour, so untouched call sites
    /// are unchanged). A primary bitmap that fails the gate —
    /// or fails to load at all — runs the ONE-LEVEL fallback
    /// chain below instead of being displayed.
    var slotClass: JoeImageSlotClass = .any
    /// Fallback level 1a: a fixed alternate URL.
    var fallbackURL: URL? = nil
    /// Fallback level 1b: an async alternate-URL provider
    /// (the TMDB poster leg — the path lookup is cached per
    /// identity in the pipeline). Consulted only when
    /// fallbackURL is nil. The fallback bitmap must ALSO pass
    /// the gate; there is no second level — after that the
    /// placeholder paints.
    var fallbackProvider: (() async -> URL?)? = nil
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var loaded: UIImage?

    /// What paints now: the resolved bitmap, else a warm
    /// cached primary — but only when it passes the gate, so
    /// a cached wrong-shape bitmap can never flash the band
    /// for one frame before the task resolves the fallback.
    private var shown: UIImage? {
        if let loaded { return loaded }
        if let cached = JoeImagePipeline.shared.cachedImage(
               for: url, targetPixels: targetPixels),
           slotClass.accepts(cached) {
            return cached
        }
        return nil
    }

    var body: some View {
        ZStack {
            if let image = shown {
                if fit {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            loaded = nil
            loaded = await resolve()
        }
    }

    /// Primary → gate → one fallback level → gate, now
    /// HEDGED (v2.1.1, WS-E, POSTER-PERF-DIAG §9 fix 2).
    /// The pre-fix chain was strictly serial: a primary
    /// grinding through its retry envelope blocked the
    /// TMDB fallback for its whole duration (worst case
    /// ~92 s of placeholder). Now two legs race into a
    /// lock-guarded box and the first ACCEPTED bitmap wins:
    ///   • the primary leg runs at once; if it fails the
    ///     gate or the load, it starts the fallback leg
    ///     immediately (the old behaviour, preserved);
    ///   • the hedge leg waits ~5 s and then starts the
    ///     SAME fallback leg concurrently if no accepted
    ///     bitmap exists yet.
    /// The fallback leg itself is claimed exactly once
    /// (box.claimFallback), so the two starters can never
    /// double-run it. The race is structured: the winning
    /// bitmap is published only through the box's lock
    /// (first write wins — no data race), and nothing here
    /// cancels the pipeline's own in-flight task, so a
    /// losing primary still lands in cache when it lands.
    /// The first paint is never blocked: until an accepted
    /// bitmap exists the placeholder paints.
    private func resolve() async -> UIImage? {
        // claude/opt-1 (OPTIMIZATION-AUDIT item 2): warm fast
        // path. When the decoded cache already holds an
        // accepted primary bitmap, the race below can only end
        // one way — image(for:) returns this same cache hit
        // at once, the primary leg accepts it and wins — so it
        // is returned directly, with the same log line, instead
        // of spawning the primary + hedge tasks and a wait loop
        // for every warm card that scrolls back into view.
        if let warm = JoeImagePipeline.shared.cachedImage(
               for: url, targetPixels: targetPixels),
           slotClass.accepts(warm) {
            logResolve(leg: "primary", source: url, image: warm)
            return warm
        }
        let box = JoeResolveRaceBox()
        // Gate R2 fix (Lens A MINOR 2): the primary task
        // is STORED and cancelled by the same defer as the
        // hedge, so a caller that has gone away cannot let
        // this leg spawn fresh fallback work into an
        // orphaned box (runFallbackLeg also gates on
        // cancellation at entry). Cancelling this wrapper
        // does NOT cancel the pipeline's own detached
        // in-flight load — a losing primary still lands
        // in cache when it lands, exactly as before.
        let primary = Task {
            if let img = await JoeImagePipeline.shared.image(
                   for: url, targetPixels: targetPixels),
               slotClass.accepts(img) {
                box.complete(image: img, leg: "primary", source: url)
            } else {
                // The primary leg's own outcome is decided
                // NOW (no accepted bitmap): settle it before
                // the fallback hand-off, so the box can
                // settle the moment the fallback leg is also
                // known done — without waiting for the hedge
                // timer (Gate R2 fix, Lens A MAJOR 1).
                box.primaryLegFinished()
                await runFallbackLeg(box: box)
            }
        }
        let hedge = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            await runFallbackLeg(box: box)
        }
        defer { hedge.cancel(); primary.cancel() }
        while !box.settled {
            if Task.isCancelled { break }
            // claude/opt-1: same 50 ms ceiling, woken by the
            // box the moment a leg publishes.
            await box.wake.nap(nanoseconds: 50_000_000)
        }
        if let win = box.winner {
            logResolve(leg: win.leg, source: win.source, image: win.image)
            return win.image
        }
        logResolve(leg: "placeholder", source: box.fallbackSource ?? url,
                   image: nil)
        return nil
    }

    /// The ONE fallback level, shared by the primary leg
    /// (on failure) and the hedge leg (on deadline): the
    /// fixed alternate URL, else the async provider (the
    /// TMDB poster leg). Claimed once per resolve — the
    /// second caller stands down and settles nothing; the
    /// claiming leg alone marks the fallback done.
    private func runFallbackLeg(box: JoeResolveRaceBox) async {
        // Gate R2 fix (Lens A MINOR 2): a cancelled caller
        // (its wrapper task was cancelled by resolve's
        // defer) never starts NEW fallback work — no claim,
        // no provider lookup, no load — for a poster nobody
        // is waiting for.
        guard !Task.isCancelled else { return }
        guard box.claimFallback() else {
            // Stand-down: the claiming leg owns the
            // fallback's done-flag; this caller settles
            // nothing here (Gate R2 fix, Lens A MAJOR 1 —
            // the old code counted this stand-down as a
            // finished leg, which is what held every
            // double failure to the 5 s hedge wake).
            return
        }
        var fb = fallbackURL
        if fb == nil { fb = await fallbackProvider?() }
        box.noteFallbackSource(fb ?? url)
        guard let fb, fb != url else {
            // No fallback leg exists/will run: the fallback
            // outcome is decided, so the leg is done NOW.
            box.fallbackLegFinished()
            return
        }
        if let img = await JoeImagePipeline.shared.image(
               for: fb, targetPixels: targetPixels),
           slotClass.accepts(img) {
            box.complete(image: img, leg: "fallback", source: fb)
            return
        }
        box.fallbackLegFinished()
    }

    /// One diagnostic line per resolve (v2.0.7, Team
    /// Poster-Fix): which leg painted — primary, the fallback
    /// leg (the TMDB poster provider / fixed alternate), or
    /// neither (placeholder) — where the bitmap came from,
    /// and its decoded pixel size, so one device session can
    /// convict or clear the decode leg a poster actually
    /// took. Source is host + filename tail ONLY, per the
    /// PlaybackLog rule: no full URLs and no tokens ever
    /// reach the log. Emitted through the app's one logger.
    private func logResolve(leg: String, source: URL?, image: UIImage?) {
        let host = source?.host ?? "?"
        let tail = source?.lastPathComponent ?? "—"
        let px = image?.cgImage.map { "\($0.width)x\($0.height)" } ?? "none"
        PlaybackLog.logger.info(
            "image resolve leg=\(leg, privacy: .public) host=\(host, privacy: .public) tail=\(tail, privacy: .public) px=\(px, privacy: .public)")
    }
}

/// Lock-guarded race box for JoeRemoteImage's hedged
/// resolve (v2.1.1, WS-E — the SourceHealth RunRaceBox
/// pattern): the primary leg and the hedge leg publish
/// here; the FIRST accepted bitmap wins and later
/// publications are dropped. The fallback leg is claimed
/// exactly once. A resolve is settled as soon as its
/// outcome is DECIDED (Gate R2 fix, Lens A MAJOR 1): a
/// winner exists, OR the primary leg has finished with
/// no accepted bitmap AND the fallback leg has finished
/// with no accepted bitmap — where a fallback that does
/// not exist / will not run counts as finished the
/// moment the claimed fallback leg determines that, so
/// a double failure settles when both real legs are
/// done instead of at the hedge deadline. The two legs
/// are tracked SEPARATELY (primaryDone / fallbackDone):
/// the pre-fix single counter counted fallback
/// completions (claim stand-downs included), not legs.
/// @unchecked Sendable — every field is touched only
/// under `lock`.
private final class JoeResolveRaceBox: @unchecked Sendable {
    struct Win {
        let image: UIImage
        let leg: String
        let source: URL?
    }

    private let lock = NSLock()
    private var win: Win?
    private var fallbackClaimed = false
    private var primaryDone = false
    private var fallbackDone = false
    private var fbSource: URL?
    /// Wakes resolve()'s wait loop whenever the box's
    /// settled state can have changed (claude/opt-1).
    let wake = JoeWake()

    func complete(image: UIImage, leg: String, source: URL?) {
        lock.lock()
        if win == nil { win = Win(image: image, leg: leg, source: source) }
        if leg == "primary" { primaryDone = true }
        if leg == "fallback" { fallbackDone = true }
        lock.unlock()
        wake.signal()
    }

    /// The primary leg finished with NO accepted bitmap
    /// (load failed or the aspect gate rejected it). Its
    /// fallback hand-off is a separate leg, tracked by
    /// fallbackLegFinished — this flag is what lets the
    /// box settle immediately once the fallback outcome
    /// is also known (including "already finished via
    /// the hedge leg" and "no fallback exists").
    func primaryLegFinished() {
        lock.lock()
        primaryDone = true
        lock.unlock()
        wake.signal()
    }

    /// The CLAIMED fallback leg finished with NO accepted
    /// bitmap (load/gate failure, or no fallback URL
    /// exists at all). Only the claiming leg calls this —
    /// a claim stand-down settles nothing.
    func fallbackLegFinished() {
        lock.lock()
        fallbackDone = true
        lock.unlock()
        wake.signal()
    }

    /// True exactly once — for the leg that runs the
    /// fallback; every other caller gets false.
    func claimFallback() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fallbackClaimed { return false }
        fallbackClaimed = true
        return true
    }

    func noteFallbackSource(_ source: URL?) {
        lock.lock()
        fbSource = source
        lock.unlock()
    }

    var winner: Win? {
        lock.lock()
        defer { lock.unlock() }
        return win
    }

    var fallbackSource: URL? {
        lock.lock()
        defer { lock.unlock() }
        return fbSource
    }

    var settled: Bool {
        lock.lock()
        defer { lock.unlock() }
        // Win path unchanged: a claimed winner settles
        // instantly. Otherwise the outcome is decided
        // exactly when BOTH legs are known done — never
        // gated on the hedge timer.
        return win != nil || (primaryDone && fallbackDone)
    }
}

// MARK: - Band image (v2.0.1 — Android v2.3 backdrop pipeline)

/// One image layer of a wide backdrop band (the detail band,
/// the home hero). Three behaviours, chosen by the loaded
/// bitmap's own aspect — the Android pipeline's chooser:
///
///  - LANDSCAPE art is painted as a top-anchored slice: scaled
///    to cover the band, with the visible window starting
///    `anchor` of the way down the overflow (0.16 detail band,
///    0.20 hero — the Android sliceForBand anchors). The
///    pre-fix centred fill kept only the centre slice of a
///    16:9 frame inside a 4.47:1 band, which is what cut the
///    actors' faces on the Sony; faces live in the upper
///    third, so the window opens near the top instead.
///  - PORTRAIT art (a poster is the film's only image) gets
///    the portrait treatment in .treatment mode: a blurred,
///    darkened full-bleed field of the same art, with the
///    WHOLE poster over it, fit to exactly the band height —
///    never cropped, never stretched; its foot melts through
///    the band's fade like the rest of the composite (the
///    Android FIX2 z-order rule). .blurField paints only the
///    field (the hero, whose text block owns the foreground).
///
/// First paint is the pipeline's any-size decoded cache (the
/// tapped card already decoded this poster), so the layer can
/// paint on the view's first render; its own full-size load
/// upgrades the bitmap exactly once when it lands. Until any
/// bitmap exists the layer paints nothing — the band's base
/// colour is the painted surface, never a hole.
struct JoeBandImage: View {
    let url: URL?
    var targetPixels: Int = 1920
    var anchor: CGFloat = 0.16

    enum PortraitMode { case treatment, blurField, slice }
    var portraitMode: PortraitMode = .treatment

    @State private var loaded: UIImage?

    private var image: UIImage? {
        loaded ?? JoeImagePipeline.shared.cachedImageAnySize(for: url)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    if image.size.width >= image.size.height
                        || portraitMode == .slice {
                        slice(image, in: geo.size)
                    } else if portraitMode == .blurField {
                        field(image, in: geo.size)
                    } else {
                        field(image, in: geo.size)
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width,
                                   height: geo.size.height)
                    }
                }
            }
        }
        .task(id: url) {
            loaded = nil
            loaded = await JoeImagePipeline.shared.image(
                for: url, targetPixels: targetPixels)
        }
    }

    /// Cover-slice with the window anchored near the top:
    /// scale so the bitmap covers the slot, then shift it up
    /// by `anchor` × the vertical overflow (0 = the very top
    /// edge, 0.5 = the old centred slice).
    private func slice(_ image: UIImage, in size: CGSize) -> some View {
        let scale = max(size.width / image.size.width,
                        size.height / image.size.height)
        let w = image.size.width * scale
        let h = image.size.height * scale
        let overflow = max(h - size.height, 0)
        return Image(uiImage: image)
            .resizable()
            .frame(width: w, height: h)
            .offset(x: (size.width - w) / 2, y: -overflow * anchor)
    }

    /// The portrait treatment's field: the same art as a
    /// blurred, darkened full-bleed backdrop (the Android
    /// blurredBand: shrunk, blurred, darkened ~35%). The
    /// slice is computed 72 pt oversize and shifted back, so
    /// the blur's edge fringe falls outside the band's clip
    /// instead of lightening its rim.
    private func field(_ image: UIImage, in size: CGSize) -> some View {
        slice(image, in: CGSize(width: size.width + 72,
                                height: size.height + 72))
            .blur(radius: 28)
            .overlay(Color.black.opacity(0.35))
            .offset(x: -36, y: -36)
    }
}
