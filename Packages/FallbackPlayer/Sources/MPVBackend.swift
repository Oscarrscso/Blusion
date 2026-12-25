#if canImport(Libmpv) && canImport(UIKit)
import AVFoundation
import Foundation
import Libmpv
import PlayerKit
import QuartzCore
import StremioKit
import UIKit

// The only file in the project that touches the third-party player. If something here does not compile or render, fix this file
// only: the engine, the state mapping and the tests live behind `FallbackBackend` in PlayerKit. Uses MPVKit 1.0.0 (mpv 0.41 with
// libplacebo, libdovi and libass); every option and property used below is present in that build's libmpv.

/// mpv sets the drawable size itself; ignore the degenerate sizes UIKit layout produces.
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if newValue.width > 1, newValue.height > 1 { super.drawableSize = newValue } }
    }
}

final class MPVHostView: UIView {
    let metalLayer = MPVMetalLayer()
    /// Geometry is recalculated for both dimensions, including a rotation.
    var onResize: (() -> Void)?
    private var laidOutSize = CGSize.zero
    private let pictureMask = CAShapeLayer()
    var visiblePicture: CGRect? { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        // Lets mpv hand HDR frames to the display as HDR (EDR) when it is asked to (target-colorspace-hint).
        metalLayer.wantsExtendedDynamicRangeContent = true
        layer.addSublayer(metalLayer)
        metalLayer.mask = pictureMask
        pictureMask.frame = bounds
        pictureMask.path = CGPath(rect: bounds, transform: nil)
        // A player can be readied before its screen shows (the stream picker holds it on its first frame), so the picture layer has a
        // size of its own from the start: mpv makes its video output on a layer with none and could turn the video off. The screen's
        // layout replaces it.
        metalLayer.frame = bounds
        metalLayer.contentsScale = 2
        metalLayer.drawableSize = CGSize(width: bounds.width * 2, height: bounds.height * 2)
    }

    /// The size the view starts at, before the player screen lays it out.
    static let initialFrame = CGRect(x: 0, y: 0, width: 1280, height: 720)

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The sublayer would otherwise animate to each new size, sliding the picture.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        metalLayer.frame = bounds
        let scale = max(traitCollection.displayScale, 1)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        pictureMask.frame = bounds
        pictureMask.path = CGPath(rect: visiblePicture ?? bounds, transform: nil)
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            onResize?()
        }
    }
}

/// Reads mpv properties. libmpv's property calls are thread-safe, so both the event thread and the main actor use this.
private struct MPVProperties: @unchecked Sendable {
    let handle: OpaquePointer

    func string(_ name: String) -> String? {
        guard let raw = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(raw) }
        let value = String(cString: raw)
        return value.isEmpty ? nil : value
    }

    func int(_ name: String) -> Int? {
        var value: Int64 = 0
        return mpv_get_property(handle, name, MPV_FORMAT_INT64, &value) >= 0 ? Int(value) : nil
    }

    func double(_ name: String) -> Double? {
        var value = 0.0
        return mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0 && value.isFinite ? value : nil
    }

    func flag(_ name: String) -> Bool {
        var value: Int32 = 0
        return mpv_get_property(handle, name, MPV_FORMAT_FLAG, &value) >= 0 && value != 0
    }

    var originalVideoSize: CGSize? {
        guard let width = int("video-dec-params/w"), let height = int("video-dec-params/h"), width > 0, height > 0 else { return nil }
        let par = double("video-dec-params/par").flatMap { $0 > 0 ? $0 : nil } ?? 1
        let size = CGSize(width: Double(width) * par, height: Double(height))
        return (int("video-dec-params/rotate") ?? 0) % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    struct Tracks {
        var audio: [MediaTrack] = []
        var subtitles: [MediaTrack] = []
        var selectedAudio: String?
        var selectedSubtitle: String?
    }

    func tracks() -> Tracks {
        var result = Tracks()
        for index in 0..<(int("track-list/count") ?? 0) {
            let prefix = "track-list/\(index)"
            guard let kind = string("\(prefix)/type"), let id = int("\(prefix)/id") else { continue }
            let language = string("\(prefix)/lang")
            let codec = string("\(prefix)/codec")
            let forced = flag("\(prefix)/forced")
            let hearingImpaired = flag("\(prefix)/hearing-impaired") || flag("\(prefix)/visual-impaired")
            let channels = int("\(prefix)/demux-channel-count")
            let external = flag("\(prefix)/external")
            let named = string("\(prefix)/title")
            let selected = flag("\(prefix)/selected")
            let isDefault = flag("\(prefix)/default")
            switch kind {
            case "audio":
                let title = Self.title(named, language: language, id: id, details: [Self.audioLabel(codec, channels: channels)])
                result.audio.append(MediaTrack(id: "a\(id)", title: title, language: language, isDefault: isDefault, isHearingImpaired: hearingImpaired,
                                               codec: codec, channelCount: channels, isExternal: external))
                if selected { result.selectedAudio = "a\(id)" }
            case "sub":
                let details = [forced && named?.localizedCaseInsensitiveContains("forced") != true ? "Forced" : nil,
                               hearingImpaired && named?.range(of: #"\b(sdh|cc)\b"#, options: [.regularExpression, .caseInsensitive]) == nil ? "SDH" : nil,
                               MediaTrack.subtitleFormat(codec)]
                let title = Self.title(named, language: language, id: id, details: details)
                result.subtitles.append(MediaTrack(id: "s\(id)", title: title, language: language, isDefault: isDefault, isForced: forced,
                                                   isHearingImpaired: hearingImpaired, codec: codec, isExternal: external))
                if selected { result.selectedSubtitle = "s\(id)" }
            default:
                break
            }
        }
        return result
    }

    func chapters() -> [Chapter] {
        (0..<(int("chapter-list/count") ?? 0)).compactMap { index in
            guard let time = double("chapter-list/\(index)/time") else { return nil }
            return Chapter(index: index, title: string("chapter-list/\(index)/title") ?? "Chapter \(index + 1)", start: max(0, time))
        }
    }

    /// "English · TrueHD 7.1": the file's own title when it has one, else the language, then what the menu needs to tell tracks apart.
    private static func title(_ named: String?, language: String?, id: Int, details: [String?]) -> String {
        let base = named ?? language.map { LanguageCodes.displayName($0) } ?? "Track \(id)"
        let extra = details.compactMap { $0 }.filter { !base.localizedCaseInsensitiveContains($0) }
        return ([base] + extra).joined(separator: " · ")
    }

    static func audioLabel(_ codec: String?, channels: Int?) -> String? {
        let name: String? = switch codec {
        case "ac3": "Dolby Digital"
        case "eac3": "Dolby Digital Plus"
        case "truehd", "mlp": "TrueHD"
        case "dts": "DTS"
        case "aac": "AAC"
        case "flac": "FLAC"
        case "opus": "Opus"
        case "mp3": "MP3"
        case let codec? where codec.hasPrefix("pcm"): "PCM"
        default: codec?.uppercased()
        }
        guard let name else { return nil }
        return channels.map { "\(name) \(MediaTrack.channelLayout($0))" } ?? name
    }
}

/// Polls mpv's event queue on its own thread and turns events into `FallbackEvent`s.
private final class MPVEventPump: @unchecked Sendable {
    private let handle: OpaquePointer
    private let properties: MPVProperties
    private let continuation: AsyncStream<FallbackEvent>.Continuation
    /// The video's size or format changed (a new file, a filter change): the crop and the Dolby Vision filter depend on it.
    private let onVideoReconfig: @Sendable () -> Void
    private let onAudioUpdate: @Sendable () -> Void
    private let lock = NSLock()
    private var running = true
    private var nativeAudioActive = false
    private let exited = DispatchSemaphore(value: 0)

    init(handle: OpaquePointer, continuation: AsyncStream<FallbackEvent>.Continuation, onVideoReconfig: @escaping @Sendable () -> Void,
         onAudioUpdate: @escaping @Sendable () -> Void) {
        self.handle = handle
        self.properties = MPVProperties(handle: handle)
        self.continuation = continuation
        self.onVideoReconfig = onVideoReconfig
        self.onAudioUpdate = onAudioUpdate
    }

    func start() {
        Thread.detachNewThread { [self] in
            run()
            exited.signal()
        }
    }

    /// Stops the loop and waits for it to leave mpv, so the handle can be destroyed safely.
    func stopAndWait() {
        lock.withLock { running = false }
        mpv_wakeup(handle)
        _ = exited.wait(timeout: .now() + 2)
    }

    private var isRunning: Bool { lock.withLock { running } }

    func setNativeAudioActive(_ active: Bool) { lock.withLock { nativeAudioActive = active } }

    private func run() {
        var lastPosition = -1.0
        var loaded = false
        var hasDuration = false
        var lastSpeedUpdate = ContinuousClock.now - .seconds(1)
        while isRunning {
            guard let event = mpv_wait_event(handle, 0.25)?.pointee else { continue }
            switch event.event_id {
            case MPV_EVENT_SHUTDOWN:
                return
            case MPV_EVENT_START_FILE:
                loaded = false
                lastPosition = -1
                continuation.yield(.preparing(.openingConnection))
            case MPV_EVENT_FILE_LOADED:
                loaded = true
                let duration = properties.double("duration")
                hasDuration = duration.map { $0.isFinite && $0 > 0 } ?? false
                let tracks = properties.tracks()
                continuation.yield(.loaded(duration: duration, audio: tracks.audio, subtitles: tracks.subtitles,
                                           selectedAudio: tracks.selectedAudio, selectedSubtitle: tracks.selectedSubtitle))
                continuation.yield(.chapters(properties.chapters()))
                onAudioUpdate()
            case MPV_EVENT_END_FILE:
                guard let data = event.data else { continue }
                let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if end.reason == MPV_END_FILE_REASON_EOF {
                    continuation.yield(.ended)
                } else if end.reason == MPV_END_FILE_REASON_ERROR {
                    continuation.yield(.failed(Self.failure(code: end.error)))
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let data = event.data else { continue }
                let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
                let name = String(cString: property.name)
                // Track and chapter changes are re-read in full; their value in the event is not needed.
                if loaded, ["track-list/count", "aid", "sid"].contains(name) {
                    let tracks = properties.tracks()
                    continuation.yield(.tracks(audio: tracks.audio, subtitles: tracks.subtitles, selectedAudio: tracks.selectedAudio,
                                               selectedSubtitle: tracks.selectedSubtitle))
                    onAudioUpdate()
                    continue
                }
                if loaded, name == "chapter-list/count" {
                    continuation.yield(.chapters(properties.chapters()))
                    continue
                }
                if name == "file-format", properties.string("file-format") != nil {
                    continuation.yield(.preparing(.loadingMedia))
                    continue
                }
                if name == "cache-speed" {
                    let now = ContinuousClock.now
                    if now - lastSpeedUpdate >= .milliseconds(500) {
                        lastSpeedUpdate = now
                        continuation.yield(.networkBitrate(properties.double("cache-speed").map { $0 * 8 }))
                    }
                    continue
                }
                guard let value = property.data else { continue }
                switch (name, property.format) {
                case ("time-pos", MPV_FORMAT_DOUBLE):
                    let position = value.assumingMemoryBound(to: Double.self).pointee
                    if abs(position - lastPosition) >= 0.2 {
                        lastPosition = position
                        continuation.yield(.position(position))
                    }
                case ("demuxer-cache-time", MPV_FORMAT_DOUBLE):
                    continuation.yield(.buffered(value.assumingMemoryBound(to: Double.self).pointee))
                case ("pause", MPV_FORMAT_FLAG):
                    if !lock.withLock({ nativeAudioActive }) {
                        continuation.yield(.paused(value.assumingMemoryBound(to: Int32.self).pointee != 0))
                    }
                case ("paused-for-cache", MPV_FORMAT_FLAG):
                    continuation.yield(.buffering(value.assumingMemoryBound(to: Int32.self).pointee != 0))
                    onAudioUpdate()
                case ("duration", MPV_FORMAT_DOUBLE) where loaded && !hasDuration:
                    // A length mpv learns only after loading is filled in once.
                    let duration = value.assumingMemoryBound(to: Double.self).pointee
                    if duration.isFinite, duration > 0 {
                        hasDuration = true
                        continuation.yield(.duration(duration))
                    }
                default:
                    break   // durations of live streams can change later and are ignored
                }
            case MPV_EVENT_PLAYBACK_RESTART:
                // Unlike FILE_LOADED / pause=false, restart follows output preroll.
                // Audio-only files have no picture and must not claim frame readiness.
                if loaded, (properties.int("video-out-params/w") ?? 0) > 0 {
                    continuation.yield(.videoFrameReady)
                }
            case MPV_EVENT_AUDIO_RECONFIG:
                if loaded { onAudioUpdate() }
            case MPV_EVENT_VIDEO_RECONFIG:
                onVideoReconfig()
            default:
                break
            }
        }
    }

    private static func failure(code: Int32) -> PlaybackFailure {
        let text = String(cString: mpv_error_string(code))
        switch code {
        case MPV_ERROR_UNKNOWN_FORMAT.rawValue, MPV_ERROR_UNSUPPORTED.rawValue: return PlaybackFailure(.format, text)
        case MPV_ERROR_LOADING_FAILED.rawValue: return PlaybackFailure(.network, text)
        default: return PlaybackFailure(.other, text)
        }
    }
}

/// `FallbackBackend` on libmpv (MPVKit, LGPL build). Renders through a CAMetalLayer (gpu-next on MoltenVK) with VideoToolbox hardware decoding,
/// libplacebo tone mapping and Dolby Vision (profiles 5 and 8, and 7's base layer with its RPU), and libass for styled subtitles.
@MainActor
public final class MPVBackend: FallbackBackend {
    public var name: String { "mpv" }
    private let host = MPVHostView(frame: MPVHostView.initialFrame)
    private var handle: OpaquePointer?
    private var pump: MPVEventPump?
    private let events: AsyncStream<FallbackEvent>
    private let continuation: AsyncStream<FallbackEvent>.Continuation
    private var processing = VideoProcessing()
    private var layout = VideoLayout()
    private var subtitleStyle = SubtitleStyle()
    /// What was last set, so a reconfig that follows a change doesn't set it again (setting `vf` reconfigures the video once more).
    private var appliedScale: CGSize?
    private var appliedSubMarginY: Int?
    private var appliedFilter: String?
    private var appliedGammaLift = 0
    /// The playing video's Dolby Vision profile, read at each reconfig; nil when it has none.
    private var dolbyVisionProfile: Int?
    private var downloads: [Task<Void, Never>] = []
    private var temporaryFiles: [URL] = []
    /// Goes up with each subtitle choice, so a file that arrives after a newer one joins the list without being shown.
    private var subtitleChoice = 0
    private var audioSessionTokens: [any NSObjectProtocol] = []
    private var resumesAfterInterruption = false
    #if targetEnvironment(macCatalyst)
    private var nativeAudio: NativeDolbyAudio?
    private var nativeAudioIndex: Int?
    private var failedNativeAudioIndex: Int?
    private var nativeAudioGeneration = 0
    private var sourceURL: URL?
    private var sourceHeaders: [String: String] = [:]
    private var wantsPaused = true
    private var playbackRate: Float = 1
    private var audioVolume: Float = 1
    private var audioMuted = false
    private var audioDelay: Double = 0
    #endif

    public var videoSurface: AnyObject { host }

    public var capabilities: EngineCapabilities {
        var capabilities: EngineCapabilities = [.engineSubtitles, .subtitleDelay, .audioDelay, .externalAudio, .aspectOverride, .deinterlace,
                                                .toneMapping, .subtitleStyling, .videoLayout, .upscaling, .gradualHDRBrightness]
        // Profile 5 has no HDR10 picture under its Dolby Vision, so there is nothing to switch to.
        if let profile = dolbyVisionProfile, profile != 5 { capabilities.insert(.dolbyVisionSwitch) }
        return capabilities
    }

    public init() {
        let (events, continuation) = AsyncStream<FallbackEvent>.makeStream()
        self.events = events
        self.continuation = continuation
        Self.activateAudioSession()
        setUp()
        host.onResize = { [weak self] in self?.applyGeometry() }
        observeAudioSession()
    }

    /// mpv neither pauses for a call nor when headphones are unplugged, as AVPlayer does.
    private func observeAudioSession() {
        let center = NotificationCenter.default
        audioSessionTokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:))
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began, self.isPlaying {
                    self.setPaused(true)
                    self.resumesAfterInterruption = true
                } else if type == .ended, self.resumesAfterInterruption {
                    self.resumesAfterInterruption = false
                    if options?.contains(.shouldResume) == true { self.setPaused(false) }
                }
            }
        })
        audioSessionTokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                guard let self, reason == .oldDeviceUnavailable, self.isPlaying else { return }
                self.setPaused(true)
            }
        })
    }

    private var isPlaying: Bool {
        #if targetEnvironment(macCatalyst)
        return !wantsPaused
        #else
        return handle.map { !MPVProperties(handle: $0).flag("pause") } ?? false
        #endif
    }

    public func makeEventStream() -> AsyncStream<FallbackEvent> { events }

    public var startCushion: StartCushion? { .standard }
    public var preparationBufferedAhead: TimeInterval? {
        guard let handle else { return nil }
        return MPVProperties(handle: handle).double("demuxer-cache-duration")
    }
    public var bufferedAhead: TimeInterval? {
        guard let handle else { return nil }
        let read = MPVProperties(handle: handle)
        guard let duration = read.double("duration"), duration > 0 else { return nil }
        let ahead = read.double("demuxer-cache-duration") ?? 0
        if (read.double("time-pos") ?? 0) + ahead >= duration - 0.5 { return nil }
        return ahead
    }

    /// Multichannel PCM reaches HDMI adapters and AirPlay receivers that take it; the system downmixes for headphones and the speaker.
    private static func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setSupportsMultichannelContent(true)
        try? session.setActive(true)
        try? session.setPreferredOutputNumberOfChannels(max(2, session.maximumOutputNumberOfChannels))
    }

    /// Match Aether's 2 GiB budget; mpv keeps compressed packets in memory.
    private static let cacheBytes = "2GiB"

    private func setUp() {
        guard let handle = mpv_create() else {
            continuation.yield(.failed(PlaybackFailure(.noEngine, "The fallback player could not start.")))
            return
        }
        self.handle = handle
        let options: [(String, String)] = [
            ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"), ("hwdec", "videotoolbox"),
            ("pause", "yes"), ("keep-open", "no"), ("sub-auto", "no"), ("network-timeout", "30"),
            // Reliability: a deep cache, ffmpeg's own reconnects for dropped HTTP connections, and frame-exact seeks.
            ("cache", "yes"), ("demuxer-max-bytes", Self.cacheBytes), ("demuxer-max-back-bytes", "64MiB"), ("demuxer-readahead-secs", "120"),
            ("cache-pause-wait", "10"), ("stream-buffer-size", "1MiB"),
            ("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=8"),
            ("hr-seek", "yes"), ("hr-seek-framedrop", "yes"),
            // HDR: tell the display what the video is when it can show it, and measure each scene's peak for tone mapping.
            ("target-colorspace-hint", "yes"), ("hdr-compute-peak", "auto"), ("tone-mapping", "auto"),
            // Every channel the output takes (HDMI, AirPlay); `auto-safe` would hold some routes to stereo.
            ("audio-channels", "auto"),
            ("sub-ass-override", "scale"), ("sub-hdr-peak", "203"), ("image-subs-hdr-peak", "203"), ("blend-subtitles", "no"),
            ("deinterlace", "auto"),
            // Geometry supplies one final scale from the original frame. These must never add another crop or zoom.
            ("keepaspect", "yes"), ("panscan", "0"), ("video-zoom", "0"), ("video-aspect-override", "no"),
            ("video-crop", "0x0+0+0"),
        ]
        for (name, value) in options { mpv_set_option_string(handle, name, value) }
        #if targetEnvironment(macCatalyst)
        // Keep surround channels in Apple's sample-buffer renderer for AirPods spatial audio.
        mpv_set_option_string(handle, "ao", "avfoundation,audiounit")
        #endif
        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(host.metalLayer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
        guard mpv_initialize(handle) >= 0 else {
            continuation.yield(.failed(PlaybackFailure(.noEngine, "The fallback player could not initialise.")))
            return
        }
        for (name, format) in [("time-pos", MPV_FORMAT_DOUBLE), ("duration", MPV_FORMAT_DOUBLE), ("demuxer-cache-time", MPV_FORMAT_DOUBLE),
                               ("cache-speed", MPV_FORMAT_DOUBLE), ("file-format", MPV_FORMAT_STRING),
                               ("pause", MPV_FORMAT_FLAG), ("paused-for-cache", MPV_FORMAT_FLAG), ("track-list/count", MPV_FORMAT_INT64),
                               ("chapter-list/count", MPV_FORMAT_INT64), ("aid", MPV_FORMAT_STRING), ("sid", MPV_FORMAT_STRING)] {
            mpv_observe_property(handle, 0, name, format)
        }
        let pump = MPVEventPump(handle: handle, continuation: continuation, onVideoReconfig: { [weak self] in
            Task { @MainActor in self?.applyPicture() }
        }, onAudioUpdate: { [weak self] in
            #if targetEnvironment(macCatalyst)
            Task { @MainActor in self?.updateNativeAudio() }
            #endif
        })
        self.pump = pump
        pump.start()
    }

    // MARK: FallbackBackend

    public func load(url: URL, headers: [String: String], startPosition: TimeInterval) {
        guard handle != nil else { return }
        #if targetEnvironment(macCatalyst)
        stopNativeAudio()
        sourceURL = url
        sourceHeaders = headers
        failedNativeAudioIndex = nil
        wantsPaused = true
        #endif
        host.visiblePicture = nil
        appliedScale = nil
        appliedSubMarginY = nil
        set("video-scale-x", "1")
        set("video-scale-y", "1")
        set("pause", "yes")
        set("start", startPosition > 0 ? String(startPosition) : "0")
        // mpv string lists use backslash escaping, including commas inside header values.
        let fields = headers.map { name, value -> String in
            "\(name): \(value)".replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ",", with: "\\,")
        }.joined(separator: ",")
        set("http-header-fields", fields)
        command(["loadfile", url.absoluteString, "replace"])
    }

    public func setPaused(_ paused: Bool) {
        // Activated whenever playback starts, as AVEngine does: the engine this one replaced deactivates the shared session as it shuts down.
        if !paused { Self.activateAudioSession() }
        resumesAfterInterruption = false   // a pause during a call stands when the call ends
        #if targetEnvironment(macCatalyst)
        wantsPaused = paused
        if let nativeAudio {
            nativeAudio.setPaused(paused)
            set("pause", paused || !nativeAudio.isReady ? "yes" : "no")
            continuation.yield(.paused(paused))
            if !paused && !nativeAudio.isReady { continuation.yield(.buffering(true)) }
            return
        }
        #endif
        set("pause", paused ? "yes" : "no")
    }

    public func seek(to position: TimeInterval) async {
        #if targetEnvironment(macCatalyst)
        let hadNativeAudio = nativeAudio != nil
        if hadNativeAudio { set("pause", "yes") }
        #endif
        command(["seek", String(position), "absolute+exact"])
        #if targetEnvironment(macCatalyst)
        if hadNativeAudio { restartNativeAudio(position: position) }
        #endif
    }

    public func setRate(_ rate: Float) {
        #if targetEnvironment(macCatalyst)
        playbackRate = rate
        if rate != 1 { returnToOwnAudio() }
        #endif
        set("speed", String(rate))
        #if targetEnvironment(macCatalyst)
        if rate == 1 { updateNativeAudio() }
        #endif
    }

    /// The hold's ceiling. mpv's `speed` property accepts well above it; the pitch-corrected audio at 4× is not yet checked on a device.
    public var maximumRate: Float { 4 }

    /// mpv's volume runs 0 to 100.
    public func setVolume(_ volume: Float) {
        #if targetEnvironment(macCatalyst)
        audioVolume = volume
        nativeAudio?.setVolume(volume)
        #endif
        set("volume", String(volume * 100))
    }

    public func setMuted(_ muted: Bool) {
        #if targetEnvironment(macCatalyst)
        audioMuted = muted
        nativeAudio?.setMuted(muted)
        if nativeAudio != nil { set("mute", "yes"); return }
        #endif
        set("mute", muted ? "yes" : "no")
    }

    public func selectAudio(id: String?) {
        #if targetEnvironment(macCatalyst)
        returnToOwnAudio()
        failedNativeAudioIndex = nil
        #endif
        set("aid", id.flatMap { Int($0.dropFirst()) }.map(String.init) ?? "no")
    }

    public func selectSubtitle(id: String?) {
        subtitleChoice += 1
        set("sid", id.flatMap { Int($0.dropFirst()) }.map(String.init) ?? "no")
    }

    public func setSubtitleDelay(_ seconds: TimeInterval) { set("sub-delay", String(seconds)) }

    public func setAudioDelay(_ seconds: TimeInterval) {
        #if targetEnvironment(macCatalyst)
        audioDelay = seconds
        if nativeAudio != nil { restartNativeAudio() }
        #endif
        set("audio-delay", String(seconds))
    }

    /// Remote files are downloaded first with their own headers: mpv would send the media's request headers (which can carry tokens for
    /// the media host) to the subtitle host too.
    public func addSubtitle(_ subtitle: ExternalSubtitle) {
        let title = subtitle.title
        let language = subtitle.language ?? ""
        subtitleChoice += 1
        let choice = subtitleChoice
        if subtitle.url.isFileURL {
            command(["sub-add", subtitle.url.path, "select", title, language])
            return
        }
        let task = Task { [weak self] in
            guard let file = await Self.download(subtitle), !Task.isCancelled, let self else { return }
            self.temporaryFiles.append(file)
            self.command(["sub-add", file.path, self.subtitleChoice == choice ? "select" : "auto", title, language])
        }
        downloads.append(task)
    }

    public func addAudio(url: URL, title: String) {
        command(["audio-add", url.isFileURL ? url.path : url.absoluteString, "select", title])
    }

    public func apply(layout: VideoLayout) {
        self.layout = layout
        applyGeometry()
    }

    /// mpv starts with the original source fitted once. The shared geometry supplies its final X/Y scales.
    /// No source crop, panscan or previous output size participates in this calculation.
    private func applyGeometry() {
        guard let handle else { return }
        let read = MPVProperties(handle: handle)
        guard let source = read.originalVideoSize else { return }
        guard let geometry = VideoGeometry(bounds: host.bounds.size, source: source, layout: layout) else { return }
        if appliedScale != geometry.fittedScale {
            if set("video-scale-x", String(Double(geometry.fittedScale.width))), set("video-scale-y", String(Double(geometry.fittedScale.height))) {
                appliedScale = geometry.fittedScale
            }
        }
        if host.visiblePicture != geometry.visible { host.visiblePicture = geometry.visible }
        applySubtitleMargin(visible: geometry.visible)
    }

    /// Keeps mpv's rendered subtitles inside `pictureMask` (`visible`) rather than inside cropped-off letterbox margins.
    private func applySubtitleMargin(visible: CGRect?) {
        let boundsHeight = Double(host.bounds.height)
        let marginY: Int
        if let visible, boundsHeight > 0, visible.height > 0 {
            let clippedBottom = max(0, boundsHeight - Double(visible.maxY))
            let liftPoints = clippedBottom + Double(visible.height) * (subtitleStyle.bottomMargin / 100)
            marginY = Int((liftPoints / boundsHeight * 720).rounded())
        } else {
            marginY = Int((subtitleStyle.bottomMargin / 100 * 720).rounded())
        }
        if appliedSubMarginY != marginY, set("sub-margin-y", String(marginY)) {
            appliedSubMarginY = marginY
        }
    }

    /// Re-read original metadata and the Dolby Vision filter at each video reconfiguration.
    func applyPicture() {
        guard let handle else { return }
        let read = MPVProperties(handle: handle)
        if let profile = read.int("current-tracks/video/dolby-vision-profile"), profile > 0 { dolbyVisionProfile = profile } else { dolbyVisionProfile = nil }
        applyGeometry()
        // HDR brightness also lifts an HDR source's mid-tones (mpv's gamma, up to +30 of its −100…100), which is most of what reads as
        // "brighter" on a phone. SDR sources are left alone.
        let sourceGamma = read.string("video-params/gamma")
        let isHDRSource = sourceGamma == "pq" || sourceGamma == "hlg"
        let lift = isHDRSource && processing.hdrOutput == .auto ? Int((processing.hdrBrightness * 30).rounded()) : 0
        if lift != appliedGammaLift, set("gamma", String(lift)) { appliedGammaLift = lift }
        // Off strips the Dolby Vision metadata, so libplacebo shows the HDR10 base layer; never for profile 5, which has none.
        let filter = !processing.dolbyVision && dolbyVisionProfile != nil && dolbyVisionProfile != 5 ? "format=dolbyvision=no" : ""
        if filter != (appliedFilter ?? ""), set("vf", filter) { appliedFilter = filter }
    }

    public func apply(processing: VideoProcessing) {
        self.processing = processing
        let deinterlace = switch processing.deinterlace {
        case .auto: "auto"
        case .on: "yes"
        case .off: "no"
        }
        if !set("deinterlace", deinterlace), processing.deinterlace == .auto { set("deinterlace", "no") }
        set("tone-mapping", processing.toneMapping.rawValue)
        let hdr = processing.hdrOutput == .auto
        set("target-colorspace-hint", hdr ? "yes" : "no")
        host.metalLayer.wantsExtendedDynamicRangeContent = hdr
        // Above 0, HDR brightness asks for the display's whole HDR range; at 0 the layer keeps what it had.
        if hdr, processing.hdrBrightness > 0 {
            host.metalLayer.preferredDynamicRange = .high
        } else if host.metalLayer.preferredDynamicRange == .high {
            host.metalLayer.preferredDynamicRange = hdr ? .automatic : .standard
        }
        // mpv's own renderer has no machine-learning scaler in this build, so "AI" uses its sharpest conventional one; the statistics say so.
        switch processing.upscaling {
        case .off:
            set("scale", "lanczos")
        case .quality, .ai:
            set("scale", ProcessInfo.processInfo.isLowPowerModeEnabled ? "spline36" : "ewa_lanczossharp")
        }
        applyPicture()
    }

    public func apply(subtitleStyle style: SubtitleStyle) {
        subtitleStyle = style
        set("sub-scale", String(style.scale))
        let rgb = style.colour.rgb
        set("sub-color", String(format: "#%02X%02X%02X", Int(rgb.red * 255), Int(rgb.green * 255), Int(rgb.blue * 255)))
        if style.background == .box {
            set("sub-border-style", "background-box")
            set("sub-back-color", "#99000000")
        } else {
            set("sub-border-style", "outline-and-shadow")
        }
        appliedSubMarginY = nil
        applySubtitleMargin(visible: host.visiblePicture)
        set("sub-ass-override", style.overridesFileStyles ? "force" : "scale")
        set("sub-hdr-peak", String(style.hdrPeakNits))
        set("image-subs-hdr-peak", String(style.hdrPeakNits))
    }

    public func statistics() -> PlaybackStatistics {
        guard let handle else { return PlaybackStatistics(engine: "mpv") }
        let read = MPVProperties(handle: handle)
        var stats = PlaybackStatistics(engine: "mpv \(read.string("mpv-version")?.replacingOccurrences(of: "mpv ", with: "") ?? "") (gpu-next)")
        let hwdec = read.string("hwdec-current")
        stats.decoder = hwdec.flatMap { $0 == "no" ? nil : $0 }.map { "Hardware (\($0))" } ?? "Software (FFmpeg)"
        stats.videoCodec = read.string("video-codec") ?? read.string("current-tracks/video/codec")
        stats.width = read.int("video-params/w")
        stats.height = read.int("video-params/h")
        stats.frameRate = read.double("estimated-vf-fps") ?? read.double("container-fps")
        stats.videoBitrate = read.double("video-bitrate")
        stats.audioBitrate = read.double("audio-bitrate")
        stats.networkBitrate = read.double("cache-speed").map { $0 * 8 }
        stats.bufferedAhead = read.double("demuxer-cache-duration")
        stats.droppedFrames = (read.int("frame-drop-count") ?? 0) + (read.int("decoder-frame-drop-count") ?? 0)
        stats.sourceColour = Self.colour(primaries: read.string("video-params/primaries"), gamma: read.string("video-params/gamma"),
                                         peak: read.double("video-params/sig-peak"))
        stats.outputColour = Self.colour(primaries: read.string("video-target-params/primaries"), gamma: read.string("video-target-params/gamma"),
                                         peak: nil).map { output in
            if let nits = read.double("video-target-params/max-luma"), output.hasPrefix("HDR") { return "\(output), \(Int(nits)) nits peak" }
            return output
        }
        if let profile = read.int("current-tracks/video/dolby-vision-profile"), profile > 0 {
            let level = read.int("current-tracks/video/dolby-vision-level").map { ", level \($0)" } ?? ""
            stats.dolbyVision = "Profile \(profile)\(level)"
            if profile == 7 {
                stats.notes.append("Dolby Vision profile 7: the base layer and its RPU are applied; the enhancement layer (MEL/FEL) is not decoded.")
            } else {
                stats.notes.append("Dolby Vision RPU metadata is applied by libplacebo (tone-mapped by mpv, not by the display's Dolby Vision decoder).")
            }
        }
        stats.audioCodec = read.string("audio-codec") ?? read.string("current-tracks/audio/codec")
        if let channels = read.int("audio-params/channel-count") {
            let rate = read.int("audio-params/samplerate").map { ", \(Double($0) / 1000) kHz" } ?? ""
            stats.audioChannels = "\(MediaTrack.channelLayout(channels))\(rate)"
        }
        #if targetEnvironment(macCatalyst)
        let encodedAudio = nativeAudio?.isReady == true
        #else
        let encodedAudio = false
        #endif
        if encodedAudio {
            stats.audioOutput = "E-AC-3 (AVPlayer, compressed)"
        } else if let out = read.int("audio-out-params/channel-count") {
            stats.audioOutput = "PCM \(MediaTrack.channelLayout(out)) (\(read.string("current-ao") ?? "audiounit"))"
        }
        let profile = (read.string("current-tracks/audio/codec-profile") ?? "").lowercased()
        // FFmpeg names the object formats in the profile: "Dolby TrueHD + Dolby Atmos", "DTS-HD MA + DTS:X".
        if !encodedAudio && (profile.contains("atmos") || profile.contains("dts:x")) {
            stats.notes.append("Object audio (Atmos, DTS:X) is decoded to its PCM channel bed; the objects are not rendered.")
        }
        if processing.upscaling == .ai {
            stats.notes.append("AI super resolution needs the native player or AetherEngine; mpv uses its sharpest conventional scaler (EWA Lanczos) instead.")
        }
        return stats
    }

    public func shutdown() {
        audioSessionTokens.forEach { NotificationCenter.default.removeObserver($0) }
        audioSessionTokens = []
        #if targetEnvironment(macCatalyst)
        sourceURL = nil
        stopNativeAudio()
        #endif
        downloads.forEach { $0.cancel() }
        downloads = []
        pump?.stopAndWait()
        pump = nil
        if let handle {
            mpv_terminate_destroy(handle)
            self.handle = nil
        }
        continuation.finish()
        temporaryFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        temporaryFiles = []
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    #if targetEnvironment(macCatalyst)
    /// An E-AC-3 track stays compressed until AVPlayer; the mpv copy remains silent for video timing.
    private func updateNativeAudio(position: Double? = nil) {
        guard let handle, let sourceURL else { return }
        let read = MPVProperties(handle: handle)
        guard let path = read.string("path"),
              path == sourceURL.absoluteString || (sourceURL.isFileURL && path == sourceURL.path) else { return }
        guard playbackRate == 1, read.string("current-tracks/audio/codec") == "eac3",
              read.flag("current-tracks/audio/external") == false,
              let index = read.int("aid"), index != failedNativeAudioIndex else {
            returnToOwnAudio()
            return
        }
        if nativeAudioIndex == index, let nativeAudio {
            nativeAudio.setPaused(wantsPaused || read.flag("paused-for-cache"))
            return
        }
        let audioTracks = (0..<(read.int("track-list/count") ?? 0)).filter {
            read.string("track-list/\($0)/type") == "audio" && !read.flag("track-list/\($0)/external")
        }
        guard let ordinal = audioTracks.firstIndex(where: { read.int("track-list/\($0)/id") == index }) else { return }
        let ffIndex = read.int("current-tracks/audio/ff-index").flatMap { $0 >= 0 ? $0 : nil }
        dropNativeAudio()
        nativeAudioIndex = index
        pump?.setNativeAudioActive(true)
        let generation = nativeAudioGeneration
        set("pause", "yes")
        set("mute", "yes")
        // A muted PCM renderer is still a system audio output. Keep only AVPlayer on the real route.
        set("ao", "null")
        nativeAudio = NativeDolbyAudio(url: sourceURL, headers: sourceHeaders, streamIndex: ffIndex, audioOrdinal: ordinal,
                                      position: max(0, (position ?? read.double("time-pos") ?? 0) - audioDelay), onReady: { [weak self] in
            guard let self, self.nativeAudioGeneration == generation else { return }
            self.nativeAudio?.setVolume(self.audioVolume)
            self.nativeAudio?.setMuted(self.audioMuted)
            self.nativeAudio?.setPaused(self.wantsPaused)
            self.set("pause", self.wantsPaused ? "yes" : "no")
            self.continuation.yield(.buffering(false))
        }, onFailure: { [weak self] in
            guard let self, self.nativeAudioGeneration == generation else { return }
            self.failedNativeAudioIndex = index
            self.returnToOwnAudio()
        }, onWaiting: { [weak self] waiting in
            guard let self, self.nativeAudioGeneration == generation, !self.wantsPaused else { return }
            let cached = self.handle.map { MPVProperties(handle: $0).flag("paused-for-cache") } ?? false
            self.set("pause", waiting || cached ? "yes" : "no")
            self.continuation.yield(.buffering(waiting || cached))
        }, onPosition: { [weak self] audioPosition in
            guard let self, self.nativeAudioGeneration == generation, !self.wantsPaused, let handle = self.handle else { return }
            let read = MPVProperties(handle: handle)
            guard !read.flag("seeking"), !read.flag("paused-for-cache"), let videoPosition = read.double("time-pos") else { return }
            let target = max(0, audioPosition + self.audioDelay)
            // A native-audio stall must not leave video running ahead after playback resumes.
            if abs(videoPosition - target) > 0.35 {
                self.command(["seek", String(target), "absolute+exact"])
            }
        })
    }

    private func stopNativeAudio() {
        let hadNativeAudio = nativeAudio != nil
        dropNativeAudio()
        restoreOwnOutput(changesOutput: hadNativeAudio)
    }

    /// Ends the native audio alone; mpv stays silent and its pause unreported until something takes over.
    private func dropNativeAudio() {
        nativeAudioGeneration += 1
        nativeAudio?.stop()
        nativeAudio = nil
        nativeAudioIndex = nil
    }

    private func restoreOwnOutput(changesOutput: Bool) {
        pump?.setNativeAudioActive(false)
        if changesOutput { set("ao", "avfoundation,audiounit") }
        set("mute", audioMuted ? "yes" : "no")
    }

    /// Native audio starts again from here, or mpv's own sound takes over where it can't.
    private func restartNativeAudio(position: Double? = nil) {
        dropNativeAudio()
        updateNativeAudio(position: position)
        if nativeAudio == nil { finishReturnToOwnAudio() }
    }

    /// mpv's own sound takes over. Native audio not ready yet had paused mpv and reported a wait: both end with it.
    private func returnToOwnAudio() {
        guard nativeAudio != nil else { return }
        dropNativeAudio()
        finishReturnToOwnAudio()
    }

    private func finishReturnToOwnAudio() {
        // Before pauses are reported again, so the wait's own pause is not taken for the listener's.
        set("pause", wantsPaused ? "yes" : "no")
        restoreOwnOutput(changesOutput: true)
        continuation.yield(.buffering(handle.map { MPVProperties(handle: $0).flag("paused-for-cache") } ?? false))
    }
    #endif

    // MARK: Helpers

    /// "HDR10 (PQ, BT.2020, peak 1000 nits)", "HLG (BT.2020)", "SDR (bt.1886, BT.709)". mpv's names: gamma `pq`/`hlg`, primaries `bt.2020`.
    /// HDR10+ dynamic metadata is not reported by mpv, so HDR10+ shows as HDR10.
    private static func colour(primaries: String?, gamma: String?, peak: Double?) -> String? {
        guard let gamma else { return nil }
        var details: [String] = switch gamma {
        case "pq": ["PQ"]
        case "hlg": []
        default: [gamma]
        }
        if let primaries { details.append(primaries.uppercased()) }
        // sig-peak is relative to the 203-nit reference white.
        if let peak, gamma == "pq", peak > 1 { details.append("peak \(Int(peak * 203)) nits") }
        let kind = gamma == "pq" ? "HDR10" : gamma == "hlg" ? "HLG" : "SDR"
        return details.isEmpty ? kind : "\(kind) (\(details.joined(separator: ", ")))"
    }

    private static func download(_ subtitle: ExternalSubtitle) async -> URL? {
        var request = URLRequest(url: subtitle.url, timeoutInterval: 30)
        subtitle.headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true, !data.isEmpty else { return nil }
        let name = response.suggestedFilename ?? subtitle.url.lastPathComponent
        let ext = (name as NSString).pathExtension.isEmpty ? "srt" : (name as NSString).pathExtension
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("blusion-sub-\(UUID().uuidString).\(ext)")
        do {
            try data.write(to: file)
            return file
        } catch {
            return nil
        }
    }

    /// True when mpv took the value.
    @discardableResult
    private func set(_ name: String, _ value: String) -> Bool {
        guard let handle else { return false }
        return mpv_set_property_string(handle, name, value) >= 0
    }

    private func command(_ arguments: [String]) {
        guard let handle else { return }
        let cStrings: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var pointers: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
        pointers.append(nil)
        mpv_command(handle, &pointers)
    }
}
#endif
