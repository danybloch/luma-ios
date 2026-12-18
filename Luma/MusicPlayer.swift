import AVFoundation
import MediaPlayer
import Observation
import SwiftUI

@MainActor @Observable
final class MusicPlayer: NSObject, AVAudioPlayerDelegate {
    let visualizer = AudioVisualizer()
    private(set) var tracks: [Track] = []
    private(set) var current = Track.empty
    private(set) var isPlaying = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var shuffle = false
    private(set) var favorites: Set<String> = []
    private(set) var playlists: [Playlist] = []
    private(set) var lyrics: [String: String] = [:]
    private(set) var autoDownloadLyrics = false
    private(set) var autoDownloadArtwork = true
    private(set) var artworkRevision = 0
    private(set) var recentIDs: [String] = []
    private(set) var queue: [QueueEntry] = []
    private(set) var contextName = "All music"
    private(set) var sleepDeadline: Date?
    private(set) var sleepAtEndOfTrack = false
    private(set) var analytics = ListeningAnalytics()
    var error: String?
    var notice: String?
    private(set) var importing = false
    var repeatMode: RepeatMode = .off { didSet { gaplessScheduler.cancel(); persist(); updateRemoteModes() } }
    var volume: Float = 1 { didSet { applyGain(); persist() } }
    var replayGain: ReplayGainMode = .off { didSet { applyGain(); persist() } }
    var gapless = true { didSet { gaplessScheduler.cancel(); persist() } }
    private(set) var importCompleted = 0
    private(set) var importTotal = 0
    private(set) var importFilename = ""
    private(set) var refreshingMetadata = false
    private(set) var outputSampleRate: Double = 0
    private(set) var outputName = "Not active"
    private(set) var bluetoothOutput = false
    var storageIssue: String?
    @ObservationIgnored private var storageLocked = false
    var canRetrySave: Bool { !storageLocked }
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private let gaplessScheduler = GaplessScheduler()
    @ObservationIgnored let repository: LibraryRepository
    var playbackRate: Float = 1 {
        willSet { accountPlayback() }
        didSet { gaplessScheduler.cancel(); audioEndDeviceTime = nil; audio?.rate = playbackRate; persist(); updateNowPlaying() }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let documentsURL: URL
    @ObservationIgnored private let useSystemIntegration: Bool
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var audio: AVAudioPlayer?
    @ObservationIgnored private var audioEndDeviceTime: TimeInterval?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var cueBoundaryTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var contextIDs: [String] = []
    @ObservationIgnored private var history: [String] = []
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var lastSaved: Date = .distantPast
    @ObservationIgnored private var lockScreenArtwork: MPMediaItemArtwork?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var accountingPosition: TimeInterval = 0
    @ObservationIgnored private var refreshingFLACMetadata = false
    @ObservationIgnored private let automaticLyricsClient: any LyricsSearching
    @ObservationIgnored private var automaticLyricsTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsRetryAt: [String: Date] = [:]
    @ObservationIgnored private var lyricsServiceRetryAt = Date.distantPast
    @ObservationIgnored private var autoLyricsExcludedIDs: Set<String> = []
    @ObservationIgnored private var manualLyricsLookupActive = false

    nonisolated static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    var recentTracks: [Track] { recentIDs.compactMap(track) }
    var favoriteTracks: [Track] { tracks.filter { favorites.contains($0.id) } }
    var contextTracks: [Track] { contextIDs.compactMap(track) }

    init(defaults: UserDefaults = .standard, documentsURL: URL = MusicPlayer.documents, systemIntegration: Bool = true,
         lyricsClient: any LyricsSearching = LumaLyricsService.shared) {
        self.automaticLyricsClient = lyricsClient
        self.repository = LibraryRepository(documents: documentsURL)
        self.defaults = defaults
        self.documentsURL = documentsURL
        self.useSystemIntegration = systemIntegration
        super.init()
        autoDownloadLyrics = defaults.bool(forKey: "luma.autoDownloadLyrics")
        autoDownloadArtwork = defaults.object(forKey: "luma.autoDownloadArtwork") == nil || defaults.bool(forKey: "luma.autoDownloadArtwork")
        autoLyricsExcludedIDs = Set(defaults.stringArray(forKey: "luma.autoLyricsExcludedIDs") ?? [])
        try? FileManager.default.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        var saved: LibraryState?
        do {
            let loaded = try repository.load()
            saved = loaded.state
            if loaded.recovered { notice = "Your library was recovered from a valid snapshot." }
            if saved == nil, let data = defaults.data(forKey: "luma.library.v2") {
                saved = try JSONDecoder().decode(LibraryState.self, from: data)
                if let saved { try repository.saveSynchronously(saved) }
            }
        } catch {
            storageLocked = true
            storageIssue = "The library could not be loaded safely. Restore a backup in Settings. Existing files are preserved. " + error.localizedDescription
        }
        // Retain the existing installation's library when upgrading the renamed app.
        var legacy: [Track] = []
        if saved == nil, let data = defaults.data(forKey: "importedTracks") {
            do { legacy = try JSONDecoder().decode([Track].self, from: data) }
            catch { storageLocked = true; storageIssue = "The older library could not be decoded. Restore a backup in Settings; original data is preserved." }
        }
        tracks += (saved?.importedTracks ?? legacy).filter { FileManager.default.fileExists(atPath: documentsURL.appendingPathComponent($0.filename).path) }
        let validIDs = Set(tracks.map(\.id))
        favorites = (saved?.favorites ?? Set(defaults.stringArray(forKey: "favorites") ?? [])).intersection(validIDs)
        playlists = (saved?.playlists ?? []).map { var list = $0; list.trackIDs = list.trackIDs.filter(validIDs.contains); return list }
        lyrics = (saved?.lyrics ?? [:]).filter { validIDs.contains($0.key) }
        recentIDs = (saved?.recentIDs ?? []).filter(validIDs.contains)
        shuffle = saved?.shuffle ?? false
        repeatMode = saved?.repeatMode ?? .off
        volume = min(1, max(0, saved?.volume ?? 1))
        playbackRate = min(2, max(0.5, saved?.rate ?? 1))
        replayGain = saved?.replayGain ?? .off
        gapless = saved?.gapless ?? true
        contextIDs = saved?.contextIDs.filter(validIDs.contains) ?? tracks.map(\.id)
        if contextIDs.isEmpty { contextIDs = tracks.map(\.id) }
        contextName = saved?.contextName ?? "All music"
        prepare(track(saved?.currentID ?? "") ?? tracks.first ?? .empty)
        if let saved {
            queue = saved.queue.filter { validIDs.contains($0.trackID) }
            if saved.currentID == current.id { seek(to: saved.elapsed) }
        } else { rebuildQueue() }
        analytics = saved?.analytics ?? ListeningAnalytics()
        analytics.removeTracks(withIDs: Set(["golden", "blue", "rose"]).subtracting(validIDs))
        if current.id.isEmpty { analytics.clearSession() }
        else if analytics.session?.track.id != current.id { analytics.begin(current) }
        accountingPosition = elapsed
        ready = true
        persist()
        if systemIntegration { configureRemoteCommands(); observeAudioSession() }
        if systemIntegration { Task { [weak self] in await self?.refreshFLACMetadata() } }
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    isolated deinit {
        automaticLyricsTask?.cancel()
        artworkTask?.cancel()
        ticker?.invalidate()
        cueBoundaryTimer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for (command, target) in remoteTargets { command.removeTarget(target) }
    }

    func track(_ id: String) -> Track? { tracks.first { $0.id == id } }
    func url(for track: Track) -> URL? { track.isImported ? documentsURL.appendingPathComponent(track.filename) : track.url }
    func artworkURL(for track: Track) -> URL? { track.artworkFilename.map { documentsURL.appendingPathComponent($0) } }
    var artworkNetworkAllowed: Bool { autoDownloadArtwork && useSystemIntegration }

    var onlineArtworkDirectory: URL {
        documentsURL.appendingPathComponent(".Luma", isDirectory: true)
            .appendingPathComponent("OnlineArtwork", isDirectory: true)
    }

    func albumArtworkLookup(for track: Track) -> ArtworkLookup? {
        ArtworkLookup.album(artist: track.albumGroupingArtist, title: track.album)
    }

    func artworkSource(for track: Track) -> ArtworkSource? {
        guard !track.id.isEmpty else { return nil }
        let flac = track.isImported && track.filename.lowercased().hasSuffix(".flac") ? url(for: track) : nil
        let lookup = albumArtworkLookup(for: track)
        var embedded = artworkURL(for: track)
        if embedded == nil, let lookup,
           let other = tracks.first(where: { $0.artworkFilename != nil && albumArtworkLookup(for: $0) == lookup }) {
            embedded = artworkURL(for: other)
        }
        guard embedded != nil || flac != nil || lookup != nil else { return nil }
        return ArtworkSource(url: embedded ?? flac ?? onlineArtworkDirectory.appendingPathComponent("no-embedded-image"),
                             fallbackFLAC: flac, lookup: lookup, directory: onlineArtworkDirectory,
                             allowNetwork: artworkNetworkAllowed, revision: artworkRevision)
    }

    func setAutoDownloadArtwork(_ enabled: Bool) {
        guard autoDownloadArtwork != enabled else { return }
        autoDownloadArtwork = enabled
        defaults.set(enabled, forKey: "luma.autoDownloadArtwork")
        if useSystemIntegration { refreshCurrentArtwork() }
    }

    func downloadArtworkNow(for lookup: ArtworkLookup) async -> String {
        let report = await ArtworkLoader.shared.downloadReport(lookup, directory: onlineArtworkDirectory)
        artworkRevision += 1
        if useSystemIntegration { refreshCurrentArtwork() }
        return report
    }

    func setCustomArtwork(_ url: URL, for lookup: ArtworkLookup) async {
        do {
            try await ArtworkLoader.shared.setCustomImage(url, for: lookup, directory: onlineArtworkDirectory)
            artworkRevision += 1
            if useSystemIntegration { refreshCurrentArtwork() }
        } catch { self.error = "Couldn’t save artwork. Choose a valid image smaller than 20 MB." }
    }

    func resetCustomArtwork(for lookup: ArtworkLookup) async {
        do {
            try await ArtworkLoader.shared.resetCustomImage(for: lookup, directory: onlineArtworkDirectory)
            artworkRevision += 1
            if useSystemIntegration { refreshCurrentArtwork() }
        } catch { self.error = "Couldn’t remove the custom artwork." }
    }

    private func refreshCurrentArtwork() {
        artworkTask?.cancel()
        let track = current
        guard !track.id.isEmpty else { return }
        let fallback = ImageRenderer(content: AlbumArtwork(style: track.style).frame(width: 400, height: 400)).uiImage
        lockScreenArtwork = fallback.map { image in MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
        updateNowPlaying()
        guard let source = artworkSource(for: track) else { return }
        artworkTask = Task { [weak self] in
            guard let asset = await ArtworkLoader.shared.load(source), !Task.isCancelled,
                  let self, self.current.id == track.id else { return }
            self.lockScreenArtwork = MPMediaItemArtwork(boundsSize: asset.image.size) { _ in asset.image }
            self.updateNowPlaying()
        }
    }
    func tracks(in playlist: Playlist) -> [Track] { playlist.trackIDs.compactMap(track) }

    /// Repairs older imports off the main actor and keeps IDs, playback, and user data intact.
    func refreshFLACMetadata(force: Bool = false) async {
        guard !refreshingFLACMetadata else { return }
        refreshingFLACMetadata = true; refreshingMetadata = true
        defer { refreshingFLACMetadata = false; refreshingMetadata = false }
        let pending = tracks.filter { $0.isImported && $0.filename.lowercased().hasSuffix(".flac") && (force || ($0.flacMetadataVersion ?? 0) < FLACMetadata.version) }
        guard !pending.isEmpty else { return }
        let directory = documentsURL
        let updates = await Task.detached(priority: .utility) {
            pending.compactMap { track -> (String, String, FLACMetadata)? in
                guard let metadata = FLACMetadata.read(at: directory.appendingPathComponent(track.filename)) else { return nil }
                return (track.id, track.filename, metadata)
            }
        }.value
        for (id, filename, metadata) in updates {
            guard let index = tracks.firstIndex(where: { $0.id == id && $0.filename == filename }) else { continue }
            let updated = metadata.applying(to: tracks[index])
            tracks[index] = updated
            if current.id == id { current = updated }
            analytics.updateMetadata(for: updated)
        }
        if !updates.isEmpty { applyGain(); if useSystemIntegration { refreshCurrentArtwork() }; updateNowPlaying(); persist() }
        if force { notice = "Updated metadata for \(updates.count) FLAC files" }
    }

    private var cueStartTime: TimeInterval { current.cueStart ?? 0 }

    /// The public time, queue, Now Playing and analytics all use track-relative seconds.
    private func relativePosition(_ audio: AVAudioPlayer?) -> TimeInterval {
        guard let audio else { return elapsed }
        return min(duration, max(0, audio.currentTime - cueStartTime))
    }

    private func stopCueBoundaryTimer() {
        cueBoundaryTimer?.invalidate()
        cueBoundaryTimer = nil
    }

    private func startCueBoundaryTimer() {
        stopCueBoundaryTimer()
        guard current.cueStart != nil, isPlaying else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkCueBoundary() }
        }
        RunLoop.main.add(timer, forMode: .common)
        cueBoundaryTimer = timer
    }

    private func checkCueBoundary() {
        guard isPlaying, let audio, let end = current.cueEnd,
              end < audio.duration - 0.001,
              audio.currentTime >= end else { return }
        if advanceContinuousCue(from: audio, endingAt: end) { return }
        finishCueTrack()
    }

    /// Adjacent CUE songs in the same file need no second decoder or seek.
    /// Keep the audio continuous while switching the library/Now Playing identity.
    private func advanceContinuousCue(from audio: AVAudioPlayer, endingAt end: TimeInterval) -> Bool {
        guard gapless, repeatMode != .one, !sleepAtEndOfTrack,
              let entry = queue.first, let nextTrack = track(entry.trackID),
              nextTrack.filename == current.filename,
              let nextStart = nextTrack.cueStart, let nextEnd = nextTrack.cueEnd,
              abs(nextStart - end) < 0.000_001,
              nextEnd > nextStart, nextEnd <= audio.duration,
              audio.currentTime < nextEnd else { return false }
        accountPlayback(ending: true)
        analytics.finish(at: Date())
        history.append(current.id)
        history = Array(history.suffix(100))
        queue.removeFirst()
        current = nextTrack
        duration = nextEnd - nextStart
        elapsed = relativePosition(audio)
        accountingPosition = 0
        analytics.begin(current)
        accountPlayback()
        recentIDs.removeAll { $0 == current.id }
        recentIDs.insert(current.id, at: 0)
        recentIDs = Array(recentIDs.prefix(50))
        updateNowPlaying()
        persist()
        scheduleAutomaticLyrics()
        return true
    }

    private func finishCueTrack() {
        guard isPlaying, current.cueStart != nil, let audio else { return }
        accountPlayback(ending: true)
        analytics.finish(at: Date())
        stopCueBoundaryTimer()
        gaplessScheduler.cancel()
        audioEndDeviceTime = nil
        audio.pause()
        audio.currentTime = min(audio.duration, cueStartTime + duration)
        elapsed = duration
        isPlaying = false
        next(automatic: true)
    }

    private func prepare(_ track: Track, preloaded: AVAudioPlayer? = nil, startedAt: TimeInterval? = nil) {
        gaplessScheduler.cancel()
        audioEndDeviceTime = nil
        artworkTask?.cancel()
        stopCueBoundaryTimer()
        accountPlayback()
        audio?.stop(); audio = nil; isPlaying = false; elapsed = 0; current = track
        visualizer.attach(nil)
        accountingPosition = 0
        duration = 0; lockScreenArtwork = nil
        guard !track.id.isEmpty else {
            analytics.clearSession(); cancelSleepTimer(); updateNowPlaying(); return
        }
        if ready { analytics.begin(track) }
        do {
            guard let url = url(for: track) else { throw CocoaError(.fileNoSuchFile) }
            let nextAudio = try preloaded ?? AVAudioPlayer(contentsOf: url)
            nextAudio.delegate = self
            nextAudio.volume = volume * replayGain.multiplier(for: track, headroomDB: replayGainHeadroom)
            nextAudio.enableRate = true
            nextAudio.rate = playbackRate
            let start = track.cueStart ?? 0
            let end = min(track.cueEnd ?? nextAudio.duration, nextAudio.duration)
            guard start.isFinite, end.isFinite, start >= 0, end > start,
                  (track.cueStart == nil) == (track.cueEnd == nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if preloaded == nil {
                nextAudio.prepareToPlay()
                nextAudio.currentTime = start
            }
            audio = nextAudio
            duration = end - start
            if preloaded != nil { isPlaying = nextAudio.isPlaying; elapsed = relativePosition(nextAudio) }
            visualizer.attach(nextAudio)
            if let startedAt { audioEndDeviceTime = startedAt + duration / Double(playbackRate) }
            if preloaded != nil {
                recentIDs.removeAll { $0 == track.id }; recentIDs.insert(track.id, at: 0)
                recentIDs = Array(recentIDs.prefix(50))
            }
            current.length = duration
            if let index = tracks.firstIndex(where: { $0.id == track.id }) { tracks[index].length = duration }
            if useSystemIntegration { refreshCurrentArtwork() }
        } catch {
            duration = 0
            self.error = "This track couldn’t be opened. Try importing a supported audio file."
        }
        updateNowPlaying()
        // Ordinary gapless transitions can already be playing without calling play().
        scheduleAutomaticLyrics()
    }

    func select(_ track: Track, within collection: [Track]? = nil, named name: String = "All music") {
        let collection = collection ?? tracks
        contextIDs = collection.map(\.id)
        contextName = name
        if !contextIDs.contains(track.id) { contextIDs.insert(track.id, at: 0) }
        history = []
        if current.id != track.id || audio == nil { prepare(track) }
        rebuildQueue()
        play()
    }

    func playCollection(_ collection: [Track], named name: String, shuffled: Bool = false) {
        guard !collection.isEmpty else { return }
        shuffle = shuffled
        select(shuffled ? collection.randomElement()! : collection[0], within: collection, named: name)
        updateRemoteModes()
    }

    func play() {
        guard let audio else { return }
        if isPlaying, audio.isPlaying { persist(); return }
        if let sleepDeadline, sleepDeadline <= Date() { cancelSleepTimer() }
        do {
            if useSystemIntegration {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default)
                // Prefer the source rate without preventing playback on routes that
                // require conversion. iOS and the connected hardware choose the actual rate.
                let sourceRate = audio.format.sampleRate
                if sourceRate.isFinite, sourceRate > 0 {
                    try? session.setPreferredSampleRate(sourceRate)
                }
                try session.setActive(true)
                updateOutputRoute()
            }
            let restartThreshold = current.cueStart == nil ? 0.1 : min(0.01, duration / 2)
            if elapsed >= duration - restartThreshold || relativePosition(audio) >= duration - restartThreshold ||
                audio.currentTime < cueStartTime {
                audio.currentTime = cueStartTime; elapsed = 0; analytics.begin(current)
            } else if analytics.session?.finished == true { analytics.begin(current) }
            accountingPosition = relativePosition(audio)
            audio.rate = playbackRate
            let start = audio.deviceCurrentTime + 0.02
            isPlaying = audio.play(atTime: start)
            audioEndDeviceTime = isPlaying ? start + (duration - relativePosition(audio)) / Double(playbackRate) : nil
            startCueBoundaryTimer()
            if isPlaying {
                recentIDs.removeAll { $0 == current.id }
                recentIDs.insert(current.id, at: 0)
                recentIDs = Array(recentIDs.prefix(50))
            }
            updateNowPlaying(); persist()
            scheduleAutomaticLyrics()
        } catch { self.error = "Audio playback couldn’t start. Please try again." }
    }

    func pause() {
        stopCueBoundaryTimer()
        gaplessScheduler.cancel(); audioEndDeviceTime = nil
        accountPlayback(); audio?.pause(); isPlaying = false
        // At a physical EOF AVAudioPlayer may reset to zero; retain a completed CUE position.
        if !(current.cueStart != nil && elapsed >= duration) {
            elapsed = relativePosition(audio)
        }
        updateNowPlaying(); persist()
    }
    func toggle() { isPlaying ? pause() : play() }
    func seek(to value: TimeInterval) {
        guard value.isFinite else { return }
        gaplessScheduler.cancel()
        audioEndDeviceTime = nil
        accountPlayback()
        elapsed = min(max(value, 0), duration)
        audio?.currentTime = cueStartTime + elapsed
        visualizer.reset()
        accountingPosition = elapsed
        updateNowPlaying(); persist()
    }

    private func rebuildQueue(preservingManual: Bool = false) {
        let manual = preservingManual ? queue.filter(\.manuallyAdded) : []
        let remaining: [String]
        if shuffle { remaining = contextIDs.filter { $0 != current.id }.shuffled() }
        else if let index = contextIDs.firstIndex(of: current.id) { remaining = Array(contextIDs.dropFirst(index + 1)) }
        else { remaining = contextIDs }
        queue = manual + remaining.map { QueueEntry(trackID: $0) }
        persist()
    }

    func setShuffle(_ enabled: Bool) {
        shuffle = enabled
        rebuildQueue(preservingManual: true)
        updateRemoteModes()
    }

    func next(automatic: Bool = false) {
        if automatic && sleepAtEndOfTrack { pause(); cancelSleepTimer(); return }
        if automatic && repeatMode == .one {
            let start = gaplessScheduler.scheduledTime
            if let preloaded = gaplessScheduler.take(for: current.id) {
                prepare(current, preloaded: preloaded, startedAt: start); persist()
            } else { seek(to: 0); play() }
            return
        }
        if queue.isEmpty {
            if automatic && repeatMode == .off { pause(); return }
            let ids = shuffle ? contextIDs.shuffled() : contextIDs
            queue = ids.map { QueueEntry(trackID: $0) }
        }
        guard !queue.isEmpty else { pause(); return }
        let entry = queue.removeFirst()
        guard let track = track(entry.trackID) else { next(automatic: automatic); return }
        history.append(current.id)
        history = Array(history.suffix(100))
        let shouldPlay = isPlaying || automatic
        let start = automatic ? gaplessScheduler.scheduledTime : nil
        let preloaded = automatic ? gaplessScheduler.take(for: track.id) : nil
        prepare(track, preloaded: preloaded, startedAt: preloaded == nil ? nil : start)
        if shouldPlay && preloaded == nil { play() } else { persist() }
    }

    func previous() {
        if elapsed > 3 { seek(to: 0); return }
        let previousID: String?
        if let last = history.popLast() { previousID = last }
        else if let index = contextIDs.firstIndex(of: current.id), index > 0 { previousID = contextIDs[index - 1] }
        else { previousID = nil }
        guard let previousID, let track = track(previousID) else { seek(to: 0); return }
        queue.insert(QueueEntry(trackID: current.id), at: 0)
        let shouldPlay = isPlaying
        prepare(track)
        if shouldPlay { play() } else { persist() }
    }

    func playQueued(_ entry: QueueEntry) {
        guard let index = queue.firstIndex(where: { $0.id == entry.id }), let track = track(entry.trackID) else { return }
        history.append(current.id)
        queue.removeFirst(index + 1)
        prepare(track); play()
    }
    func enqueue(_ track: Track, next: Bool) {
        let entry = QueueEntry(trackID: track.id, manuallyAdded: true)
        if next { queue.insert(entry, at: 0) } else { queue.append(entry) }
        notice = next ? "Playing next: \(track.title)" : "Added to queue"
        persist()
    }
    func moveQueue(from offsets: IndexSet, to index: Int) { queue.move(fromOffsets: offsets, toOffset: index); persist() }
    func removeQueue(at offsets: IndexSet) { queue.remove(atOffsets: offsets); persist() }
    func clearQueue() { queue = []; persist() }
    func cycleRepeat() { repeatMode = switch repeatMode { case .off: .all; case .all: .one; case .one: .off } }

    func toggleFavorite(_ track: Track) {
        if favorites.contains(track.id) { favorites.remove(track.id) } else { favorites.insert(track.id) }
        persist(); updateRemoteModes()
    }
    func clearHistory() { recentIDs = []; persist() }

    @discardableResult
    func createPlaylist(name: String, description: String = "", trackIDs: [String] = []) -> Playlist? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var seen: Set<String> = []
        let playlist = Playlist(name: name, description: description, trackIDs: trackIDs.filter { track($0) != nil && seen.insert($0).inserted })
        playlists.append(playlist); persist()
        return playlist
    }
    func updatePlaylist(_ id: String, name: String, description: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = name; playlists[index].description = description; persist()
    }
    func add(_ tracks: [Track], to playlistID: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        for track in tracks where !playlists[index].trackIDs.contains(track.id) { playlists[index].trackIDs.append(track.id) }
        persist()
    }
    func removeFromPlaylist(_ id: String, at offsets: IndexSet) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].trackIDs.remove(atOffsets: offsets); persist()
    }
    func moveInPlaylist(_ id: String, from offsets: IndexSet, to destination: Int) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].trackIDs.move(fromOffsets: offsets, toOffset: destination); persist()
    }
    func deletePlaylist(_ id: String) { playlists.removeAll { $0.id == id }; persist() }

    func setLyrics(_ text: String, for track: Track) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            lyrics.removeValue(forKey: track.id)
            // Respect an explicit deletion; a later manual save re-enables this song.
            autoLyricsExcludedIDs.insert(track.id)
        } else {
            lyrics[track.id] = text
            autoLyricsExcludedIDs.remove(track.id)
        }
        defaults.set(Array(autoLyricsExcludedIDs), forKey: "luma.autoLyricsExcludedIDs")
        persist()
    }

    func setAutoDownloadLyrics(_ enabled: Bool) {
        autoDownloadLyrics = enabled
        defaults.set(enabled, forKey: "luma.autoDownloadLyrics")
        if enabled { scheduleAutomaticLyrics() }
        else { automaticLyricsTask?.cancel() }
    }

    /// Keep automatic requests out of the manual search sheet. Both features
    /// use the same rate-limited LRCLIB client.
    func setManualLyricsLookupActive(_ active: Bool) {
        manualLyricsLookupActive = active
        if active { automaticLyricsTask?.cancel() }
        else { scheduleAutomaticLyrics() }
    }

    private func scheduleAutomaticLyrics() {
        guard ready, !storageLocked, autoDownloadLyrics, isPlaying,
              !manualLyricsLookupActive, automaticLyricsTask == nil,
              !current.id.isEmpty, lyrics[current.id]?.isEmpty != false,
              !autoLyricsExcludedIDs.contains(current.id) else { return }
        let now = Date()
        guard now >= lyricsServiceRetryAt,
              now >= (lyricsRetryAt[current.id] ?? .distantPast),
              let query = AutomaticLyricsMatcher.query(for: current, duration: duration) else { return }
        let track = current
        automaticLyricsTask = Task { [weak self] in
            guard let self else { return }
            await self.downloadAutomaticLyrics(for: track, query: query)
        }
    }

    private func downloadAutomaticLyrics(for song: Track, query: LyricsQuery) async {
        defer {
            automaticLyricsTask = nil
            // If a different song started while this request was running, only
            // consider the currently playing song, never a backlog of skips.
            scheduleAutomaticLyrics()
        }
        do {
            // Do not hit LRCLIB for every song during rapid manual skipping.
            try await Task.sleep(for: .milliseconds(900))
            try Task.checkCancellation()
            guard autoDownloadLyrics, !manualLyricsLookupActive, !storageLocked,
                  isPlaying, current.id == song.id,
                  lyrics[song.id]?.isEmpty != false,
                  !autoLyricsExcludedIDs.contains(song.id) else { return }

            lyricsRetryAt[song.id] = Date().addingTimeInterval(60)
            let matches = try await automaticLyricsClient.search(query)
            try Task.checkCancellation()
            var text = AutomaticLyricsMatcher.bestText(in: matches, for: query)

            // Some releases use a slightly different album title in LRCLIB.
            // Retry at most once without the album; the same strict matcher
            // still verifies title, artist and duration against the original query.
            if text == nil, !query.album.isEmpty,
               autoDownloadLyrics, !manualLyricsLookupActive,
               current.id == song.id, isPlaying,
               lyrics[song.id]?.isEmpty != false,
               !autoLyricsExcludedIDs.contains(song.id) {
                var relaxedQuery = query
                relaxedQuery.album = ""
                let otherMatches = try await automaticLyricsClient.search(relaxedQuery)
                try Task.checkCancellation()
                text = AutomaticLyricsMatcher.bestText(in: otherMatches, for: query)
            }

            guard autoDownloadLyrics, !manualLyricsLookupActive, !storageLocked,
                  let stillPresent = track(song.id),
                  stillPresent.title == song.title, stillPresent.artist == song.artist,
                  stillPresent.album == song.album,
                  lyrics[song.id]?.isEmpty != false,
                  !autoLyricsExcludedIDs.contains(song.id) else { return }
            if let text {
                // A manual editor or lookup may have saved lyrics during the
                // request. The guard above prevents replacing that text.
                lyrics[song.id] = text
                lyricsRetryAt.removeValue(forKey: song.id)
                persist()
            } else {
                // A no-match result is not an error. Avoid repeatedly querying it.
                lyricsRetryAt[song.id] = Date().addingTimeInterval(6 * 60 * 60)
            }
        } catch is CancellationError {
            // Disabled, or the listener opened the manual search UI.
        } catch let error as LyricsSearchError {
            let retry: Date
            switch error {
            case .retryLater(let date): retry = max(date, Date().addingTimeInterval(3))
            case .busy: retry = Date().addingTimeInterval(5)
            case .configuration: retry = Date().addingTimeInterval(60 * 60)
            default: retry = Date().addingTimeInterval(60)
            }
            lyricsServiceRetryAt = retry
            lyricsRetryAt[song.id] = retry
        } catch {
            let retry = Date().addingTimeInterval(60)
            lyricsServiceRetryAt = retry
            lyricsRetryAt[song.id] = retry
        }
        // Automatic failures are deliberately silent; playback continues.
    }
    func importLyrics(_ url: URL, for track: Track) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count < 2_000_000, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            setLyrics(text, for: track)
        } catch { self.error = "Couldn’t read these lyrics. Choose a UTF-8 or UTF-16 text or LRC file." }
    }

    func setSleepTimer(minutes: Int? = nil, endOfTrack: Bool = false) {
        sleepDeadline = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        sleepAtEndOfTrack = endOfTrack
        gaplessScheduler.cancel(); scheduleGapless()
    }
    func cancelSleepTimer() { sleepDeadline = nil; sleepAtEndOfTrack = false; scheduleGapless() }
    func tick(now: Date = Date()) {
        if let sleepDeadline, now >= sleepDeadline { pause(); cancelSleepTimer(); notice = "Sleep timer finished" }
        guard isPlaying else { return }
        checkCueBoundary()
        guard isPlaying else { return }
        accountPlayback(at: now)
        elapsed = relativePosition(audio)
        // Also catches a retry after a service cooldown and any resumed playback.
        scheduleAutomaticLyrics()
        if now.timeIntervalSince(lastSaved) > 5 { persist(); lastSaved = now }
    }

    private func accountPlayback(ending: Bool = false, at date: Date = Date()) {
        guard ready, isPlaying, let audio else { return }
        let position = ending ? duration : relativePosition(audio)
        let delta = position - accountingPosition
        guard delta > 0, delta.isFinite, playbackRate > 0 else { return }
        // AVAudioPlayer can reset its position before its finish callback is delivered.
        // Only explicit seeks/new tracks may move the accounting cursor backwards.
        accountingPosition = position
        analytics.record(seconds: delta / Double(playbackRate), mediaSeconds: delta, duration: duration, at: date)
    }

    func resetAnalytics() {
        analytics.reset(); if !current.id.isEmpty { analytics.begin(current) }
        accountingPosition = relativePosition(audio)
        persist()
    }

    func removeImportedTrack(_ track: Track) {
        removeImportedTracks(withIDs: [track.id])
    }

    /// Only successfully deleted (or already missing) copies leave the library.
    @discardableResult
    func removeImportedTracks(withIDs ids: Set<String>) -> Set<String> {
        let candidates = tracks.filter { $0.isImported && ids.contains($0.id) }
        var removed = Set<String>()
        var failed = 0
        for track in candidates {
            do {
                let sharedAudio = tracks.contains {
                    $0.isImported && $0.id != track.id && !removed.contains($0.id) && $0.filename == track.filename
                }
                if !sharedAudio, let url = url(for: track), FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                removed.insert(track.id)
                if let image = track.artworkFilename,
                   !tracks.contains(where: { !removed.contains($0.id) && $0.artworkFilename == image }),
                   let artworkURL = artworkURL(for: track) {
                    try? FileManager.default.removeItem(at: artworkURL)
                }
            } catch { failed += 1 }
        }
        if !removed.isEmpty {
            tracks.removeAll { removed.contains($0.id) }
            favorites.subtract(removed)
            lyrics = lyrics.filter { !removed.contains($0.key) }
            autoLyricsExcludedIDs.subtract(removed)
            for id in removed { lyricsRetryAt.removeValue(forKey: id) }
            defaults.set(Array(autoLyricsExcludedIDs), forKey: "luma.autoLyricsExcludedIDs")
            recentIDs.removeAll { removed.contains($0) }
            contextIDs.removeAll { removed.contains($0) }
            history.removeAll { removed.contains($0) }
            queue.removeAll { removed.contains($0.trackID) }
            for index in playlists.indices { playlists[index].trackIDs.removeAll { removed.contains($0) } }
            if removed.contains(current.id) {
                prepare(tracks.first ?? .empty)
                contextIDs = tracks.map(\.id); contextName = "All music"; rebuildQueue()
            }
            persist()
        }
        if failed > 0 { error = "Couldn’t delete \(failed) song(s). They remain in your library. Please try again." }
        return removed
    }

    func importFiles(_ urls: [URL], cueURLs: [URL] = []) async {
        guard !importing, !storageLocked else { return }
        importing = true
        importCompleted = 0; importTotal = urls.count; importFilename = "Checking existing files…"
        await indexExistingAudio()
        defer { importing = false }
        var failed = 0, added = 0, duplicates = 0
        var duplicateCue = false
        // Only associate CUE sheets with files the user actually selected, in the same folder.
        var cueByAudio: [URL: CueSheet] = [:]
        var ambiguousAudio = Set<URL>()
        var cueProblems = 0
        for cueURL in cueURLs {
            let access = cueURL.startAccessingSecurityScopedResource()
            defer { if access { cueURL.stopAccessingSecurityScopedResource() } }
            guard let sheet = CueSheet.read(at: cueURL),
                  let audioURL = urls.first(where: {
                      $0.deletingLastPathComponent().standardizedFileURL ==
                          cueURL.deletingLastPathComponent().standardizedFileURL &&
                      $0.lastPathComponent.caseInsensitiveCompare(sheet.audioFilename) == .orderedSame
                  }) else { cueProblems += 1; continue }
            let key = audioURL.standardizedFileURL
            if cueByAudio[key] != nil || ambiguousAudio.contains(key) {
                cueByAudio.removeValue(forKey: key)
                ambiguousAudio.insert(key)
                cueProblems += 1
            } else { cueByAudio[key] = sheet }
        }
        for url in urls {
            importFilename = url.lastPathComponent
            defer { importCompleted += 1 }
            do {
                let destination = documentsURL
                let style = tracks.count % 3
                let hashes = Set(tracks.compactMap(\.contentHash))
                guard !ambiguousAudio.contains(url.standardizedFileURL) else { failed += 1; continue }
                let sheet = cueByAudio[url.standardizedFileURL]
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try await AudioImporter.importFile(url, to: destination, style: style, knownHashes: hashes, cue: sheet)
                }.value
                guard let result = outcome else {
                    duplicates += 1
                    if sheet != nil { duplicateCue = true }
                    continue
                }
                guard let first = result.tracks.first else { failed += 1; continue }
                added += result.tracks.count
                tracks.append(contentsOf: result.tracks)
                if let text = result.lyrics, !text.isEmpty { lyrics[first.id] = text }
                if current.id.isEmpty {
                    prepare(first); contextIDs = tracks.map(\.id); contextName = "All music"; rebuildQueue()
                } else if contextName == "All music" {
                    contextIDs.append(contentsOf: result.tracks.map(\.id))
                    queue.append(contentsOf: result.tracks.map { QueueEntry(trackID: $0.id) })
                }
                persist()
            } catch { failed += 1 }
        }
        if failed > 0 || cueProblems > 0 || duplicateCue {
            var messages: [String] = []
            if failed > 0 { messages.append("Couldn’t import \(failed) audio file(s). Check the format and CUE timestamps.") }
            if cueProblems > 0 {
                messages.append("Couldn’t use \(cueProblems) CUE sheet(s). Select a single-image CUE and its matching audio file together. Unmatched audio may have been imported as one track.")
            }
            if duplicateCue {
                messages.append("A CUE audio image is already in the library. If it is listed as one long song, remove that Luma copy and import the album folder again.")
            }
            error = messages.joined(separator: " ")
        }
        notice = "Added \(added) · Skipped \(duplicates) duplicate(s) · Failed \(failed)"
    }

    var libraryState: LibraryState {
        LibraryState(analytics: analytics, importedTracks: tracks.filter(\.isImported), favorites: favorites, playlists: playlists, lyrics: lyrics, recentIDs: recentIDs, currentID: current.id, elapsed: elapsed, contextIDs: contextIDs, contextName: contextName, queue: queue, shuffle: shuffle, repeatMode: repeatMode, rate: playbackRate, volume: volume, replayGain: replayGain, gapless: gapless)
    }
    func restoreBackup(_ backup: LibraryBackup, recoveredTracks: [Track] = []) {
        pause()
        let available = tracks + recoveredTracks.filter { recovered in !tracks.contains { $0.id == recovered.id } }
        let mapping = backup.mapping(to: available)
        var state = libraryState
        state.importedTracks = available
        state.playlists = backup.library.playlists.map { playlist in
            var result = playlist
            var seen = Set<String>()
            result.trackIDs = playlist.trackIDs.compactMap { mapping[$0] }.filter { seen.insert($0).inserted }
            return result
        }
        state.favorites = Set(backup.library.favorites.compactMap { mapping[$0] })
        state.lyrics = [:]
        for (id, text) in backup.library.lyrics { if let id = mapping[id] { state.lyrics[id] = text } }
        state.recentIDs = backup.library.recentIDs.compactMap { mapping[$0] }
        var restored = backup.library.analytics ?? ListeningAnalytics()
        restored.restoreLinks(mapping, tracks: available)
        if !current.id.isEmpty { restored.begin(current) }
        state.analytics = restored
        do {
            try repository.restore(state)
            tracks = available
            if current.id.isEmpty, let first = tracks.first { prepare(first); contextIDs = tracks.map(\.id); rebuildQueue() }
            playlists = state.playlists; favorites = state.favorites; lyrics = state.lyrics
            recentIDs = state.recentIDs; analytics = restored
            if analytics.session == nil, !current.id.isEmpty { analytics.begin(current) }
            storageLocked = false; storageIssue = nil
            notice = "Restored backup; matched \(mapping.count) songs"
            updateNowPlaying(); persist()
        } catch { self.error = "Couldn’t restore the backup. " + error.localizedDescription }
    }
    func persist() {
        guard ready else { return }
        applyGain()
        scheduleGapless()
        guard !storageLocked else { return }
        saveRevision += 1
        let revision = saveRevision
        repository.save(libraryState) { [weak self] message in
            Task { @MainActor in
                guard let self, self.saveRevision == revision else { return }
                self.storageIssue = message.map { "Couldn’t save the library. Free some storage and tap Retry save in Settings. " + $0 }
            }
        }
    }
    func saveForBackground() {
        let token = UIApplication.shared.beginBackgroundTask(withName: "Save Luma library")
        persist()
        let repository = repository
        Task {
            await Task.detached(priority: .utility) { repository.flush() }.value
            if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
        }
    }
    var replayGainHeadroom: Double {
        guard replayGain != .off else { return 0 }
        return tracks.compactMap { replayGain == .album ? ($0.replayGainAlbumDB ?? $0.replayGainTrackDB) : $0.replayGainTrackDB }
            .filter(\.isFinite).reduce(0) { max($0, min(30, $1)) }
    }
    private func applyGain() { audio?.volume = volume * replayGain.multiplier(for: current, headroomDB: replayGainHeadroom) }
    private func scheduleGapless() {
        guard ready, gapless, isPlaying, !sleepAtEndOfTrack, current.cueStart == nil,
              let audio else { gaplessScheduler.cancel(); return }
        if queue.isEmpty, repeatMode == .all {
            queue = (shuffle ? contextIDs.shuffled() : contextIDs).map { QueueEntry(trackID: $0) }
        }
        let candidate = repeatMode == .one ? current : queue.first.flatMap { track($0.trackID) }
        guard let candidate, candidate.cueStart == nil, let url = url(for: candidate) else { gaplessScheduler.cancel(); return }
        gaplessScheduler.schedule(candidate, url: url, after: audio, volume: volume * replayGain.multiplier(for: candidate, headroomDB: replayGainHeadroom), rate: playbackRate, endTime: audioEndDeviceTime)
    }
    func updateOutputRoute() {
        guard useSystemIntegration else { return }
        let session = AVAudioSession.sharedInstance()
        outputSampleRate = session.sampleRate
        outputName = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        bluetoothOutput = session.currentRoute.outputs.contains { [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType) }
    }
    func indexExistingAudio() async {
        let pending = tracks.filter { $0.isImported && $0.contentHash == nil }
        let directory = documentsURL
        let hashes = await Task.detached(priority: .utility) {
            pending.compactMap { track -> (String, String)? in
                guard let hash = try? AudioFileIdentity.hash(directory.appendingPathComponent(track.filename)) else { return nil }
                return (track.id, hash)
            }
        }.value
        for (id, hash) in hashes {
            if let index = tracks.firstIndex(where: { $0.id == id }) { tracks[index].contentHash = hash }
        }
        if !hashes.isEmpty { persist() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audio === player else { return }
            if flag {
                if self.current.cueStart != nil {
                    self.finishCueTrack()
                    return
                }
                self.accountPlayback(ending: true)
                self.analytics.finish(at: Date())
                self.next(automatic: true)
            } else { self.pause(); self.error = "Playback stopped because this audio file could not be decoded." }
        }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in self?.pause(); self?.error = "This audio file could not be decoded." }
    }

    private func observeAudioSession() {
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue { self.resumeAfterInterruption = self.isPlaying; self.pause() }
                else if self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { self.resumeAfterInterruption = false; self.play() }
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard let self else { return }
                self.updateOutputRoute()
                self.gaplessScheduler.cancel()
                self.audioEndDeviceTime = nil
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self.pause() }
                else { self.scheduleGapless() }
            }
        })
    }

    private func updateNowPlaying() {
        guard useSystemIntegration else { return }
        guard !current.id.isEmpty else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: current.title, MPMediaItemPropertyArtist: current.artist, MPMediaItemPropertyAlbumTitle: current.album, MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0, MPNowPlayingInfoPropertyDefaultPlaybackRate: playbackRate, MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue]
        if let lockScreenArtwork { info[MPMediaItemPropertyArtwork] = lockScreenArtwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        updateRemoteModes()
    }
    private func updateRemoteModes() {
        guard useSystemIntegration, ready else { return }
        let center = MPRemoteCommandCenter.shared()
        center.changeRepeatModeCommand.currentRepeatType = repeatMode == .off ? .off : (repeatMode == .one ? .one : .all)
        center.changeShuffleModeCommand.currentShuffleType = shuffle ? .items : .off
        center.likeCommand.isActive = favorites.contains(current.id)
    }
    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let actions: [(MPRemoteCommand, @MainActor () -> Void)] = [
            (center.playCommand, { [weak self] in self?.play() }),
            (center.pauseCommand, { [weak self] in self?.pause() }),
            (center.togglePlayPauseCommand, { [weak self] in self?.toggle() }),
            (center.nextTrackCommand, { [weak self] in self?.next() }),
            (center.previousTrackCommand, { [weak self] in self?.previous() }),
            (center.likeCommand, { [weak self] in if let self { self.toggleFavorite(self.current) } })
        ]
        for (command, action) in actions {
            command.isEnabled = true
            let target = command.addTarget { _ in Task { @MainActor in action() }; return .success }
            remoteTargets.append((command, target))
        }
        center.likeCommand.localizedTitle = "Favorite"
        let positionTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let value = event.positionTime
            Task { @MainActor in self?.seek(to: value) }; return .success
        }
        remoteTargets.append((center.changePlaybackPositionCommand, positionTarget))
        let repeatTarget = center.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let value = event.repeatType
            Task { @MainActor in self?.repeatMode = value == .off ? .off : (value == .one ? .one : .all) }; return .success
        }
        remoteTargets.append((center.changeRepeatModeCommand, repeatTarget))
        let shuffleTarget = center.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let value = event.shuffleType != .off
            Task { @MainActor in self?.setShuffle(value) }; return .success
        }
        remoteTargets.append((center.changeShuffleModeCommand, shuffleTarget))
        updateRemoteModes()
    }
}

private enum AudioImporter {
    struct Result: Sendable { var tracks: [Track]; var lyrics: String? }
    static func importFile(_ url: URL, to directory: URL, style: Int, knownHashes: Set<String>, cue: CueSheet? = nil) async throws -> Result? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let contentHash = try AudioFileIdentity.hash(url)
        if knownHashes.contains(contentHash) { return nil }
        let id = UUID().uuidString
        let filename = id + "." + url.pathExtension
        let destination = directory.appendingPathComponent(filename)
        let artworkURL = directory.appendingPathComponent(id + ".artwork")
        do {
            try FileManager.default.copyItem(at: url, to: destination)
            let copiedHash = try AudioFileIdentity.hash(destination)
            if knownHashes.contains(copiedHash) { try FileManager.default.removeItem(at: destination); return nil }
            let validator = try AVAudioPlayer(contentsOf: destination)
            guard validator.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let asset = AVURLAsset(url: destination)
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            var track = Track(id: id, title: url.deletingPathExtension().lastPathComponent, artist: "Unknown artist", album: "Imported audio", style: style, filename: filename, isImported: true, length: validator.duration, addedAt: Date())
            if let data = EmbeddedArtwork.flacPicture(at: destination) {
                try data.write(to: artworkURL, options: .atomic)
                track.artworkFilename = artworkURL.lastPathComponent
            }
            for item in metadata {
                if item.commonKey == .commonKeyArtwork {
                    if track.artworkFilename == nil, let data = try? await item.load(.dataValue), EmbeddedArtwork.isImage(data) {
                        try data.write(to: artworkURL, options: .atomic)
                        track.artworkFilename = artworkURL.lastPathComponent
                    }
                    continue
                }
                guard let value = try? await item.load(.stringValue) else { continue }
                switch item.commonKey {
                case .commonKeyTitle: track.title = value
                case .commonKeyArtist: track.artist = value
                case .commonKeyAlbumName: track.album = value
                default: break
                }
            }
            track.contentHash = copiedHash
            track.sampleRate = validator.format.sampleRate
            track.channels = validator.numberOfChannels
            if let file = try? AVAudioFile(forReading: destination) {
                let bits = Int(file.fileFormat.streamDescription.pointee.mBitsPerChannel)
                if bits > 0 { track.bitDepth = bits }
            }
            if let native = FLACMetadata.read(at: destination) { track = native.applying(to: track) }
            if let cue {
                guard let songs = cue.tracks(from: track, duration: validator.duration) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return Result(tracks: songs, lyrics: nil)
            }
            return Result(tracks: [track], lyrics: try? await asset.load(.lyrics))
        } catch {
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: artworkURL)
            throw error
        }
    }
}
/// A single-image CUE sheet. FILE names are matched only against selected audio;
/// the sheet never grants access to other files or writes paths.
private struct CueSheet: Sendable {
    private struct Song: Sendable {
        let number: Int
        var title: String?
        var performer: String?
        var start: TimeInterval?
    }

    let audioFilename: String
    private let title: String?
    private let performer: String?
    private let songs: [Song]

    static func read(at url: URL) -> CueSheet? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 2_000_000,
              let data = try? Data(contentsOf: url), data.count <= 2_000_000 else { return nil }
        let text: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else {
            text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .windowsCP1251)
                ?? String(data: data, encoding: .windowsCP1252)
        }
        guard let text else { return nil }
        return parse(text)
    }

    private static func parse(_ text: String) -> CueSheet? {
        var filename: String?
        var albumTitle: String?
        var albumPerformer: String?
        var songs: [Song] = []

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard let key = parts.first else { continue }
            let value = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            switch key.uppercased() {
            case "FILE":
                // Multiple FILE sections (e.g. one FLAC per track) are not this importer’s format.
                guard filename == nil, songs.isEmpty, let name = fileName(from: value) else { return nil }
                filename = name
            case "TRACK":
                let fields = value.split(whereSeparator: { $0.isWhitespace })
                guard filename != nil, fields.count == 2,
                      fields[1].uppercased() == "AUDIO",
                      let number = Int(fields[0]), number > 0, number <= 999,
                      songs.last.map({ $0.number < number }) ?? true else { return nil }
                songs.append(Song(number: number, title: nil, performer: nil, start: nil))
            case "TITLE":
                let name = unquote(value)
                if songs.isEmpty { albumTitle = name }
                else { songs[songs.count - 1].title = name }
            case "PERFORMER":
                let name = unquote(value)
                if songs.isEmpty { albumPerformer = name }
                else { songs[songs.count - 1].performer = name }
            case "INDEX":
                let fields = value.split(whereSeparator: { $0.isWhitespace })
                guard !songs.isEmpty, fields.count == 2, let index = Int(fields[0]) else { return nil }
                // INDEX 00 is a pregap; INDEX 01 is the actual song start.
                guard index == 1 else { continue }
                guard songs[songs.count - 1].start == nil,
                      let time = seconds(String(fields[1])) else { return nil }
                songs[songs.count - 1].start = time
            default: continue // REM, PREGAP, FLAGS and other metadata are optional.
            }
        }
        guard let filename, !songs.isEmpty, songs.allSatisfy({ $0.start != nil }) else { return nil }
        return CueSheet(audioFilename: filename, title: albumTitle, performer: albumPerformer, songs: songs)
    }

    private static func fileName(from value: String) -> String? {
        let name: String
        if value.first == "\"" {
            guard let quote = value.dropFirst().firstIndex(of: "\""),
                  !value[value.index(after: quote)...].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            name = String(value[value.index(after: value.startIndex)..<quote])
        } else {
            let fields = value.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2 else { return nil }
            name = fields.dropLast().joined(separator: " ")
        }
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return nil }
        return name
    }

    private static func unquote(_ value: String) -> String? {
        let cleaned = value.first == "\"" && value.last == "\""
            ? String(value.dropFirst().dropLast())
            : value
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func seconds(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let minutes = Int(parts[0]), (0...100_000).contains(minutes),
              let seconds = Int(parts[1]), (0..<60).contains(seconds),
              let frames = Int(parts[2]), (0..<75).contains(frames) else { return nil }
        return Double(minutes * 60 + seconds) + Double(frames) / 75.0
    }

    func tracks(from source: Track, duration: TimeInterval) -> [Track]? {
        guard duration.isFinite, duration > 0 else { return nil }
        var result: [Track] = []
        for (index, song) in songs.enumerated() {
            guard let start = song.start, start >= 0, start < duration else { return nil }
            let end: TimeInterval
            if index + 1 < songs.count {
                guard let nextStart = songs[index + 1].start else { return nil }
                end = nextStart
            } else {
                end = duration
            }
            guard end > start, end <= duration else { return nil }
            var track = source
            // Keep a unique library identity for each song, but share the source image and hash.
            if index > 0 { track.id = UUID().uuidString }
            track.title = song.title ?? "Track \(song.number)"
            track.artist = song.performer ?? performer ?? source.artist
            track.album = title ?? source.album
            track.albumArtist = performer ?? source.albumArtist ?? source.artist
            track.trackNumber = song.number
            track.cueStart = start
            track.cueEnd = end
            track.length = end - start
            // Whole-image track gain/peak do not describe individual songs.
            track.replayGainTrackDB = nil
            track.replayGainTrackPeak = nil
            result.append(track)
        }
        return result
    }
}


// One LRCLIB actor for the app's manual picker and automatic downloads.
enum LumaLyricsService {
    nonisolated static let shared: any LyricsSearching = LRCLIBClient()
}

/// Conservative automatic result selection. The manual search UI remains
/// unrestricted so the listener can choose versions that do not match exactly.
private enum AutomaticLyricsMatcher {
    private nonisolated static func normalized(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    nonisolated static func query(for track: Track, duration: TimeInterval) -> LyricsQuery? {
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !artist.isEmpty, normalized(artist) != "unknown artist",
              duration.isFinite, duration > 0 else { return nil }
        let album = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownAlbum = ["imported audio", "unknown album"].contains(normalized(album)) ? "" : album
        // The supplied duration is the currently prepared song's duration, not
        // the length of the shared physical file when playing CUE songs.
        return LyricsQuery(title: title, artist: artist, album: knownAlbum, duration: duration)
    }

    nonisolated static func bestText(in matches: [LyricsMatch], for query: LyricsQuery) -> String? {
        guard let duration = query.duration, duration.isFinite, duration > 0 else { return nil }
        let title = normalized(query.title)
        let artist = normalized(query.artist)
        let album = normalized(query.album)
        let candidates = matches.compactMap { match -> (text: String, album: Bool, synced: Bool, difference: Double, id: Int)? in
            guard normalized(match.trackName) == title, normalized(match.artistName) == artist,
                  match.duration.isFinite, match.duration > 0,
                  let text = match.text else { return nil }
            let difference = abs(match.duration - duration)
            let albumMatches = !album.isEmpty && normalized(match.albumName) == album
            // Require a tighter tolerance if the album is unknown or different.
            guard difference <= (albumMatches ? 3 : 2) else { return nil }
            return (text: text, album: albumMatches, synced: match.isSynchronized, difference: difference, id: match.id)
        }
        return candidates.sorted { lhs, rhs in
            if lhs.album != rhs.album { return lhs.album }
            if lhs.synced != rhs.synced { return lhs.synced }
            if lhs.difference != rhs.difference { return lhs.difference < rhs.difference }
            return lhs.id < rhs.id
        }.first?.text
    }
}
