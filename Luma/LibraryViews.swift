import SwiftUI
import Foundation
import UniformTypeIdentifiers

private enum LibrarySection: String, CaseIterable { case songs = "Songs", albums = "Albums", artists = "Artists", favorites = "Favorites" }

private struct LibraryLetterGroup<Item>: Identifiable {
    let letter: String
    let items: [Item]
    var id: String { letter }
}

private enum LibraryAlphabet {
    static let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init) + ["#"]

    static func letter(for name: String) -> String {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .uppercased(with: Locale(identifier: "en_US_POSIX"))
        guard let first = normalized.first else { return "#" }
        let letter = String(first)
        return letters.contains(letter) ? letter : "#"
    }

    static func groups<Item>(_ items: [Item], by name: (Item) -> String) -> [LibraryLetterGroup<Item>] {
        let buckets = Dictionary(grouping: items) { letter(for: name($0)) }
        return letters.compactMap { letter in
            guard let items = buckets[letter], !items.isEmpty else { return nil }
            return LibraryLetterGroup(letter: letter, items: items)
        }
    }

    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        let comparison = lhs.localizedStandardCompare(rhs)
        return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
    }
}

/// A fixed-height index beside the scroll view. A single zero-distance gesture
/// supports both taps and dragging across letters without stealing list scrolling.
private struct LibraryAlphabetIndex: View {
    let available: Set<String>
    let selected: String?
    let jump: (String) -> Void
    let goToTop: () -> Void
    @State private var lastDraggedLetter: String?

    var body: some View {
        GeometryReader { geometry in
            let letters = LibraryAlphabet.letters
            let rowHeight = min(CGFloat(22), max(CGFloat(1), (geometry.size.height - 28) / CGFloat(letters.count)))
            VStack(spacing: 2) {
                Button(action: goToTop) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Scroll to top")

                VStack(spacing: 0) {
                    ForEach(letters, id: \.self) { letter in
                        let enabled = available.contains(letter)
                        let active = enabled && selected == letter
                        Text(letter)
                            .font(.system(size: 11, weight: active ? .bold : .semibold, design: .rounded))
                            .foregroundStyle(active ? Color.black : (enabled ? Theme.accent : Color.white.opacity(0.23)))
                            .frame(width: 25, height: rowHeight)
                            .background(active ? Theme.accent : Color.clear, in: Capsule())
                            .frame(width: 28)
                            .accessibilityLabel(letter == "#" ? "Other titles" : "Jump to \(letter)")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHidden(!enabled)
                            .accessibilityAction {
                                if enabled { jump(letter) }
                            }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            let index = min(letters.count - 1, max(0, Int(floor(value.location.y / rowHeight))))
                            let letter = letters[index]
                            guard available.contains(letter), lastDraggedLetter != letter else { return }
                            lastDraggedLetter = letter
                            jump(letter)
                        }
                        .onEnded { _ in lastDraggedLetter = nil }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(width: 28)
        .padding(.trailing, 4)
        .accessibilityIdentifier("library.alphabetIndex")
    }
}

/// Grouping identities are case-insensitive and ignore incidental whitespace.
/// The original metadata, track IDs and filenames remain untouched.
struct LibraryAlbumIdentity: Hashable {
    let artist: String
    let title: String
    let unlabelledImage: String?
}

private struct LibraryArtistGroup: Identifiable {
    let id: String
    let name: String
    let count: Int
}

private struct LibraryAlbumGroup: Identifiable {
    let id: LibraryAlbumIdentity
    let title: String
    let artist: String
    let representative: Track
    let tracks: [Track]

    var subtitle: String {
        if id.unlabelledImage != nil {
            return artist + " · " + representative.title
        }
        return artist
    }
}

private enum LibraryGrouping {
    static func clean(_ name: String) -> String {
        name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
    }

    static func key(_ name: String) -> String {
        clean(name).lowercased(with: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    static func artistName(_ name: String) -> String {
        let value = clean(name)
        return value.isEmpty ? "Unknown artist" : value
    }

    static func artistKey(_ name: String) -> String {
        key(artistName(name))
    }

    static func albumName(_ name: String) -> String {
        let value = clean(name)
        return value.isEmpty ? "Imported audio" : value
    }

    static func albumIdentity(for track: Track) -> LibraryAlbumIdentity {
        let name = key(albumName(track.album))
        // Legacy CUE images with missing album titles must not all fall into
        // one "Imported audio" album. Separate by their shared local audio file.
        let hasNoTitle = name == "imported audio" || name == "unknown album"
        let image = track.cueStart != nil && hasNoTitle ? track.filename : nil
        return LibraryAlbumIdentity(artist: artistKey(track.albumGroupingArtist), title: name, unlabelledImage: image)
    }

    /// Display the most common spelling rather than arbitrarily lowercasing the artist.
    static func preferredName(_ names: [String], fallback: String) -> String {
        let variants = names.map { clean($0) }.filter { !$0.isEmpty }
        let counts = Dictionary(grouping: variants, by: { $0 }).mapValues { $0.count }
        return counts.keys.sorted { lhs, rhs in
            let left = counts[lhs] ?? 0
            let right = counts[rhs] ?? 0
            if left != right { return left > right }
            return LibraryAlphabet.precedes(lhs, rhs)
        }.first ?? fallback
    }

    static func artists(in tracks: [Track]) -> [LibraryArtistGroup] {
        Dictionary(grouping: tracks, by: { artistKey($0.artist) }).map { entry in
            LibraryArtistGroup(id: entry.key,
                               name: preferredName(entry.value.map { artistName($0.artist) }, fallback: "Unknown artist"),
                               count: entry.value.count)
        }.sorted { LibraryAlphabet.precedes($0.name, $1.name) }
    }

    static func albums(in tracks: [Track]) -> [LibraryAlbumGroup] {
        Dictionary(grouping: tracks, by: { albumIdentity(for: $0) }).compactMap { entry -> LibraryAlbumGroup? in
            let ordered = entry.value.sorted(by: Track.albumOrder)
            guard let first = ordered.first else { return nil }
            return LibraryAlbumGroup(
                id: entry.key,
                title: preferredName(ordered.map { albumName($0.album) }, fallback: "Imported audio"),
                artist: preferredName(ordered.map { artistName($0.albumGroupingArtist) }, fallback: "Unknown artist"),
                representative: ordered.first(where: { $0.artworkFilename != nil }) ?? first,
                tracks: ordered
            )
        }.sorted { lhs, rhs in
            if lhs.title != rhs.title { return LibraryAlphabet.precedes(lhs.title, rhs.title) }
            if lhs.artist != rhs.artist { return LibraryAlphabet.precedes(lhs.artist, rhs.artist) }
            if lhs.representative.title != rhs.representative.title {
                return LibraryAlphabet.precedes(lhs.representative.title, rhs.representative.title)
            }
            return lhs.representative.id < rhs.representative.id
        }
    }
}

enum CollectionSource {
    case all, favorites, recent, album(String, String), artist(String)
    @MainActor func tracks(in player: MusicPlayer) -> [Track] {
        switch self {
        case .all: player.tracks
        case .favorites: player.favoriteTracks
        case .recent: player.recentTracks
        case .album(let name, let artist):
            player.tracks.filter {
                LibraryGrouping.key(LibraryGrouping.albumName($0.album)) == LibraryGrouping.key(LibraryGrouping.albumName(name)) &&
                LibraryGrouping.artistKey($0.albumGroupingArtist) == LibraryGrouping.artistKey(artist)
            }.sorted(by: Track.albumOrder)
        case .artist(let name):
            LibraryGrouping.albums(in: player.tracks.filter {
                LibraryGrouping.artistKey($0.artist) == LibraryGrouping.artistKey(name)
            }).flatMap(\.tracks)
        }
    }
}

struct LibraryView: View {
    @Environment(MusicPlayer.self) private var player
    @Binding var showImport: Bool
    @Binding var showPlayer: Bool
    @State private var section: LibrarySection = .songs
    @State private var sort: TrackSort = .title
    @State private var genre = ""
    @State private var year = ""
    @State private var selectedLetter: String?
    private var filteredLibrary: [Track] { player.tracks.filter { (genre.isEmpty || $0.genres.contains(genre)) && (year.isEmpty || $0.year == year) } }
    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var pendingDeletion: Set<String> = []
    @State private var confirmDeletion = false
    @State private var showPlaylistPicker = false
    @State private var playlistTracks: [Track] = []
    private var importedIDs: Set<String> { Set(player.tracks.filter(\.isImported).map(\.id)) }
    private var deletionSummary: String { "\(pendingDeletion.count) \(pendingDeletion.count == 1 ? "song" : "songs")" }
    private var usesSongIndex: Bool {
        !selecting && sort == .title && (section == .songs || section == .favorites)
    }

    private var visibleTracks: [Track] {
        let sorted = sort.apply(to: filteredLibrary.filter { section != .favorites || player.favorites.contains($0.id) })
        // The player queue must follow the actual visible section order, including #.
        return usesSongIndex ? LibraryAlphabet.groups(sorted, by: { $0.title }).flatMap(\.items) : sorted
    }

    private var albums: [LibraryAlbumGroup] {
        LibraryGrouping.albums(in: filteredLibrary)
    }

    private var artists: [LibraryArtistGroup] {
        let visible = Set(filteredLibrary.map { LibraryGrouping.artistKey($0.artist) })
        // Keep the same canonical name and count even when genre/year filters are active.
        return LibraryGrouping.artists(in: player.tracks).filter { visible.contains($0.id) }
    }

    private func alphabetHeader(_ letter: String) -> some View {
        Text(letter)
            .font(.title3.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .id("library-letter-\(letter)")
    }

    @ViewBuilder
    private func songRow(_ track: Track, within collection: [Track]) -> some View {
        if selecting {
            Button {
                if selectedIDs.contains(track.id) { selectedIDs.remove(track.id) }
                else { selectedIDs.insert(track.id) }
            } label: {
                HStack(spacing: 13) {
                    Image(systemName: selectedIDs.contains(track.id) ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(Theme.accent)
                    TrackArtwork(track: track).frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(track.title).font(.subheadline).foregroundStyle(.white)
                        Text(track.artist).font(.caption).foregroundStyle(Theme.secondary)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!track.isImported)
                .accessibilityLabel("Select \(track.title) by \(track.artist)")
                .accessibilityValue(selectedIDs.contains(track.id) ? "Selected" : "Not selected")
                .accessibilityIdentifier("library.select.\(track.id)")
        } else {
            TrackRow(track: track) { player.select(track, within: collection, named: section.rawValue); showPlayer = true }
        }
    }

    private func albumTile(_ album: LibraryAlbumGroup) -> some View {
        NavigationLink {
            TrackCollectionView(title: album.title, subtitle: album.subtitle, source: .album(album.title, album.artist),
                                showPlayer: $showPlayer, albumIdentity: album.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                TrackArtwork(track: album.representative).aspectRatio(1, contentMode: .fit).clipShape(.rect(cornerRadius: 14))
                Text(album.title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(album.subtitle).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }.buttonStyle(.plain)
    }

    private func artistRow(_ artist: String, count: Int) -> some View {
        NavigationLink {
            TrackCollectionView(title: artist, subtitle: "Artist", source: .artist(artist), showPlayer: $showPlayer)
        } label: {
            HStack(spacing: 14) {
                ArtistArtworkView(artist: artist, size: 54)
                VStack(alignment: .leading, spacing: 5) {
                    Text(artist).font(.subheadline.weight(.medium))
                    Text("\(count) tracks").font(.caption).foregroundStyle(Theme.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
            }
        }.buttonStyle(.plain)
    }

    var body: some View {
        let hasSongs = section == .songs || section == .favorites
        let displayedSongs = hasSongs ? visibleTracks : []
        let songGroups = usesSongIndex ? LibraryAlphabet.groups(displayedSongs, by: { $0.title }) : []
        let albumGroups = section == .albums ? LibraryAlphabet.groups(albums, by: { $0.title }) : []
        let artistGroups = section == .artists ? LibraryAlphabet.groups(artists, by: { $0.name }) : []
        let indexLetters = Set(songGroups.map(\.letter) + albumGroups.map(\.letter) + artistGroups.map(\.letter))

        NavigationStack {
            VStack(spacing: 0) {
                // Keep the section switch visible even after jumping deep into the library.
                Picker("Library section", selection: $section) {
                    ForEach(LibrarySection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(selecting)
                    .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 6)

                ScrollViewReader { proxy in
                    HStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 24) {
                                if !selecting, !player.tracks.isEmpty {
                                    HStack {
                                        Menu {
                                            Picker("Genre", selection: $genre) {
                                                Text("All genres").tag("")
                                                ForEach(Array(Set(player.tracks.flatMap(\.genres))).sorted(), id: \.self) { Text($0).tag($0) }
                                            }
                                        } label: { Label(genre.isEmpty ? "Genre" : genre, systemImage: "line.3.horizontal.decrease") }.accessibilityIdentifier("library.genreFilter")
                                        Menu {
                                            Picker("Year", selection: $year) {
                                                Text("All years").tag("")
                                                ForEach(Array(Set(player.tracks.compactMap(\.year))).sorted(by: >), id: \.self) { Text($0).tag($0) }
                                            }
                                        } label: { Text(year.isEmpty ? "Year" : year) }.accessibilityIdentifier("library.yearFilter")
                                        Spacer()
                                        if !genre.isEmpty || !year.isEmpty { Button("Clear filters") { genre = ""; year = "" } }
                                    }.font(.footnote).id("library-top")
                                }
                                if selecting {
                                    VStack(spacing: 14) {
                                        HStack {
                                            Button(selectedIDs == importedIDs ? "Deselect all" : "Select all") {
                                                selectedIDs = selectedIDs == importedIDs ? [] : importedIDs
                                            }.accessibilityIdentifier("library.selectAll")
                                            Spacer()
                                            Button("Delete (\(selectedIDs.count))", systemImage: "trash") {
                                                pendingDeletion = selectedIDs; confirmDeletion = true
                                            }.disabled(selectedIDs.isEmpty).accessibilityIdentifier("library.deleteSelected")
                                        }.font(.subheadline)
                                        Button {
                                            playlistTracks = visibleTracks.filter { selectedIDs.contains($0.id) }
                                            showPlaylistPicker = true
                                        } label: {
                                            Label("Add to playlist (\(selectedIDs.count))", systemImage: "text.badge.plus")
                                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                                        }.buttonStyle(.glass).disabled(selectedIDs.isEmpty)
                                            .accessibilityIdentifier("library.addSelectedToPlaylist")
                                    }
                                }
                                if section == .songs || section == .favorites {
                                    HStack {
                                        Menu { Picker("Sort tracks", selection: $sort) { ForEach(TrackSort.allCases, id: \.self) { Text($0.rawValue).tag($0) } } } label: {
                                            Label(sort.rawValue, systemImage: "arrow.up.arrow.down").font(.footnote)
                                        }.accessibilityLabel("Sort tracks")
                                        Spacer()
                                        if !selecting {
                                            Button { player.playCollection(displayedSongs, named: section.rawValue, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle").font(.footnote.weight(.medium)) }.disabled(displayedSongs.isEmpty)
                                        }
                                    }
                                    if displayedSongs.isEmpty {
                                        if !genre.isEmpty || !year.isEmpty {
                                            ContentUnavailableView("No matching songs", systemImage: "line.3.horizontal.decrease", description: Text("Clear the filters to see more music."))
                                        } else {
                                            ContentUnavailableView(section == .favorites ? "No favorites" : "No music", systemImage: section == .favorites ? "heart" : "music.note", description: Text(section == .favorites ? "Tap the heart on a song to add it here." : "Import audio files to get started."))
                                        }
                                    }
                                    if usesSongIndex {
                                        ForEach(songGroups) { group in
                                            alphabetHeader(group.letter)
                                            ForEach(group.items) { track in songRow(track, within: displayedSongs) }
                                        }
                                    } else {
                                        ForEach(displayedSongs) { track in songRow(track, within: displayedSongs) }
                                    }
                                } else if section == .albums {
                                    if albumGroups.isEmpty {
                                        ContentUnavailableView("No albums", systemImage: "square.stack", description: Text("Import music or clear the filters."))
                                    }
                                    ForEach(albumGroups) { group in
                                        alphabetHeader(group.letter)
                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 18)], spacing: 24) {
                                            ForEach(group.items) { album in albumTile(album) }
                                        }
                                    }
                                } else {
                                    if artistGroups.isEmpty {
                                        ContentUnavailableView("No artists", systemImage: "person.crop.circle", description: Text("Import music or clear the filters."))
                                    }
                                    ForEach(artistGroups) { group in
                                        alphabetHeader(group.letter)
                                        ForEach(group.items) { artist in
                                            artistRow(artist.name, count: artist.count)
                                        }
                                    }
                                }
                                if !selecting {
                                    NavigationLink {
                                        TrackCollectionView(title: "Recently played", subtitle: "", source: .recent, showPlayer: $showPlayer)
                                    } label: { Label("Recently played", systemImage: "clock.arrow.circlepath").font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10) }.buttonStyle(.plain)
                                    Button { showImport = true } label: { Label("Import your music", systemImage: "plus").frame(maxWidth: .infinity).padding(.vertical, 9) }
                                        .buttonStyle(.glass)
                                }
                            }.padding(.horizontal, indexLetters.isEmpty ? 24 : 16)
                                .padding(.vertical, 24).frame(maxWidth: 650).frame(maxWidth: .infinity)
                        }
                        if !indexLetters.isEmpty {
                            LibraryAlphabetIndex(available: indexLetters, selected: selectedLetter, jump: { letter in
                                selectedLetter = letter
                                // No animation: the index follows the finger without queuing transitions.
                                proxy.scrollTo("library-letter-\(letter)", anchor: .top)
                            }, goToTop: {
                                selectedLetter = nil
                                proxy.scrollTo("library-top", anchor: .top)
                            })
                        }
                    }
                    .onChange(of: section) { _, _ in
                        selectedLetter = nil
                        proxy.scrollTo("library-top", anchor: .top)
                    }
                    .onChange(of: sort) { _, _ in
                        selectedLetter = nil
                        proxy.scrollTo("library-top", anchor: .top)
                    }
                    .onChange(of: genre) { _, _ in
                        selectedLetter = nil
                        proxy.scrollTo("library-top", anchor: .top)
                    }
                    .onChange(of: year) { _, _ in
                        selectedLetter = nil
                        proxy.scrollTo("library-top", anchor: .top)
                    }
                    .onChange(of: selecting) { _, _ in selectedLetter = nil }
                    .onChange(of: indexLetters) { _, keys in
                        if let selectedLetter, !keys.contains(selectedLetter) { self.selectedLetter = nil }
                    }
                }
            }.background { AppBackground() }.navigationTitle("Library").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        if selecting {
                            Button("Done") { selecting = false; selectedIDs = [] }
                        } else {
                            Menu {
                                Toggle("Auto-download artwork", isOn: Binding(
                                    get: { player.autoDownloadArtwork },
                                    set: { player.setAutoDownloadArtwork($0) }
                                ))
                                Button("Select songs", systemImage: "checkmark.circle") {
                                    section = .songs; genre = ""; year = ""; selectedIDs = []; selecting = true
                                }.disabled(importedIDs.isEmpty || player.importing)
                                Button(player.refreshingMetadata ? "Refreshing metadata…" : "Refresh FLAC metadata", systemImage: "arrow.clockwise") {
                                    Task { await player.refreshFLACMetadata(force: true) }
                                }.disabled(player.refreshingMetadata || player.importing)
                                Button("Delete all songs", systemImage: "trash", role: .destructive) {
                                    pendingDeletion = importedIDs; confirmDeletion = true
                                }.disabled(importedIDs.isEmpty || player.importing)
                            } label: { Image(systemName: "ellipsis.circle") }
                                .accessibilityLabel("Library options").accessibilityIdentifier("library.options")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if !selecting { Button("Import music", systemImage: "plus") { showImport = true } }
                    }
                }
                .onChange(of: importedIDs) { _, ids in
                    selectedIDs.formIntersection(ids)
                    if ids.isEmpty { selecting = false }
                }
                .sheet(isPresented: $showPlaylistPicker, onDismiss: { playlistTracks = [] }) {
                    AddToPlaylistView(tracks: playlistTracks, onSave: {
                        selectedIDs = []; selecting = false
                    })
                }
                .alert("Delete \(deletionSummary) from library?", isPresented: $confirmDeletion) {
                    Button("Delete \(deletionSummary)", role: .destructive) {
                        let removed = player.removeImportedTracks(withIDs: pendingDeletion)
                        selectedIDs.subtract(removed); pendingDeletion = []
                        if selectedIDs.isEmpty { selecting = false }
                    }
                    Button("Cancel", role: .cancel) { pendingDeletion = [] }
                } message: {
                    Text("This deletes Luma’s copies, saved lyrics, and playlist entries. Original files in Files or VLC stay unchanged. This cannot be undone.")
                }
        }
    }
}

struct TrackCollectionView: View {
    @Environment(MusicPlayer.self) private var player
    let title: String
    let subtitle: String
    let source: CollectionSource
    @Binding var showPlayer: Bool
    var albumIdentity: LibraryAlbumIdentity? = nil
    var showsArtistAlbums = true
    @State private var showArtworkImporter = false
    @State private var pendingArtworkLookup: ArtworkLookup? = nil
    @State private var editingArtwork = false
    @State private var showArtworkReport = false
    @State private var artworkReport = ""

    init(title: String, subtitle: String, source: CollectionSource, showPlayer: Binding<Bool>,
         albumIdentity: LibraryAlbumIdentity? = nil, showsArtistAlbums: Bool = true) {
        self.title = title
        self.subtitle = subtitle
        self.source = source
        self._showPlayer = showPlayer
        self.albumIdentity = albumIdentity
        self.showsArtistAlbums = showsArtistAlbums
    }

    private var artworkLookup: ArtworkLookup? {
        if isArtistOverview { return ArtworkLookup.artist(title) }
        if case .album = source, let track = tracks.first { return player.albumArtworkLookup(for: track) }
        return nil
    }

    private var tracks: [Track] {
        if let albumIdentity {
            return player.tracks.filter { LibraryGrouping.albumIdentity(for: $0) == albumIdentity }
                .sorted(by: Track.albumOrder)
        }
        return source.tracks(in: player)
    }

    private var isArtistOverview: Bool {
        if case .artist = source { return showsArtistAlbums }
        return false
    }

    private func albumRow(_ album: LibraryAlbumGroup) -> some View {
        NavigationLink {
            TrackCollectionView(title: album.title, subtitle: album.subtitle, source: .album(album.title, album.artist),
                                showPlayer: $showPlayer, albumIdentity: album.id)
        } label: {
            HStack(spacing: 14) {
                TrackArtwork(track: album.representative)
                    .frame(width: 68, height: 68)
                    .clipShape(.rect(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(album.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if album.id.unlabelledImage != nil {
                        Text(album.representative.title).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    Text("\(album.tracks.count) \(album.tracks.count == 1 ? "track" : "tracks")")
                        .font(.caption).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    var body: some View {
        let collection = tracks
        let albums = isArtistOverview ? LibraryGrouping.albums(in: collection) : []

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if isArtistOverview {
                    ArtistArtworkView(artist: title, size: 170, showsCredit: true)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                } else if let track = collection.first(where: { $0.artworkFilename != nil }) ?? collection.first {
                    TrackArtwork(track: track).frame(width: 170, height: 170).clipShape(.rect(cornerRadius: 20))
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                Text(title).font(.system(size: 32, design: .serif))
                if !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(Theme.secondary) }
                if isArtistOverview {
                    Text("\(albums.count) \(albums.count == 1 ? "album" : "albums") · \(collection.count) \(collection.count == 1 ? "track" : "tracks")")
                        .font(.caption).foregroundStyle(Theme.secondary)
                } else {
                    Text("\(collection.count) tracks · \(formattedTime(collection.compactMap(\.length).reduce(0, +)))")
                        .font(.caption).foregroundStyle(Theme.secondary)
                }
                CollectionControls(tracks: collection, title: title)
                if collection.isEmpty {
                    ContentUnavailableView("No songs", systemImage: "music.note", description: Text("No songs in this collection."))
                } else if isArtistOverview {
                    NavigationLink {
                        TrackCollectionView(title: "All songs", subtitle: title, source: source,
                                            showPlayer: $showPlayer, showsArtistAlbums: false)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "music.note.list")
                                .font(.title2).frame(width: 68, height: 52)
                                .background(.white.opacity(0.06), in: .rect(cornerRadius: 10))
                            Text("All songs").font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(collection.count)").font(.caption).foregroundStyle(Theme.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    ForEach(albums) { album in albumRow(album) }
                } else {
                    ForEach(collection) { track in
                        TrackRow(track: track) { player.select(track, within: collection, named: title); showPlayer = true }
                    }
                }
            }.padding(24).frame(maxWidth: 600).frame(maxWidth: .infinity)
        }.background { AppBackground() }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let lookup = artworkLookup {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Download artwork now", systemImage: "arrow.down.circle") {
                                Task {
                                    editingArtwork = true
                                    defer { editingArtwork = false }
                                    artworkReport = await player.downloadArtworkNow(for: lookup)
                                    showArtworkReport = true
                                }
                            }
                            Button("Choose image from Files", systemImage: "photo") {
                                pendingArtworkLookup = lookup
                                showArtworkImporter = true
                            }
                            Button("Use automatic artwork", systemImage: "arrow.counterclockwise") {
                                Task {
                                    editingArtwork = true
                                    defer { editingArtwork = false }
                                    await player.resetCustomArtwork(for: lookup)
                                }
                            }
                        } label: {
                            if editingArtwork { ProgressView() }
                            else { Image(systemName: "photo") }
                        }
                        .accessibilityLabel("Artwork options")
                        .disabled(editingArtwork)
                    }
                }
            }
            .alert("Artwork", isPresented: $showArtworkReport) {
                Button("OK", role: .cancel) {}
            } message: { Text(artworkReport) }
            .fileImporter(isPresented: $showArtworkImporter, allowedContentTypes: [.image]) { result in
                guard let lookup = pendingArtworkLookup else { return }
                pendingArtworkLookup = nil
                switch result {
                case .success(let url):
                    Task {
                        editingArtwork = true
                        defer { editingArtwork = false }
                        await player.setCustomArtwork(url, for: lookup)
                    }
                case .failure(let error): player.error = error.localizedDescription
                }
            }
    }
}

private struct ArtistArtworkView: View {
    @Environment(MusicPlayer.self) private var player
    let artist: String
    let size: CGFloat
    var showsCredit = false
    @State private var asset: ArtworkAsset?
    @State private var loadedRequest: Request?

    init(artist: String, size: CGFloat, showsCredit: Bool = false) {
        self.artist = artist; self.size = size; self.showsCredit = showsCredit
    }

    private struct Request: Equatable {
        let lookup: ArtworkLookup?
        let directory: URL
        let network: Bool
        let revision: Int
    }

    private var request: Request {
        Request(lookup: ArtworkLookup.artist(artist), directory: player.onlineArtworkDirectory,
                network: player.artworkNetworkAllowed, revision: player.artworkRevision)
    }

    var body: some View {
        let current = request
        VStack(spacing: 5) {
            Group {
                if loadedRequest == current, let asset {
                    Image(uiImage: asset.image).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: size * 0.7, weight: .ultraLight))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.white.opacity(0.05))
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)

            if showsCredit, loadedRequest == current, let credit = asset?.credit {
                if !credit.author.isEmpty {
                    Text(credit.author).font(.caption2).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 8) {
                    Link("Photo: Wikimedia Commons", destination: credit.sourceURL)
                    if let url = credit.licenseURL {
                        Link(credit.license, destination: url)
                    } else { Text(credit.license) }
                }.font(.caption2)
                Text("Resized and cropped for display").font(.caption2).foregroundStyle(Theme.secondary)
            }
        }
        .task(id: current) {
            asset = nil; loadedRequest = nil
            guard let lookup = current.lookup else { return }
            let loaded = await ArtworkLoader.shared.loadArtist(lookup, directory: current.directory, allowNetwork: current.network)
            guard !Task.isCancelled else { return }
            asset = loaded; loadedRequest = current
        }
        .onDisappear { asset = nil; loadedRequest = nil }
    }
}

struct CollectionControls: View {
    @Environment(MusicPlayer.self) private var player
    let tracks: [Track]
    let title: String
    var body: some View {
        HStack(spacing: 12) {
            Button { player.playCollection(tracks, named: title) } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity).padding(.vertical, 6) }.buttonStyle(.glassProminent).tint(Theme.accent).foregroundStyle(.black)
            Button { player.playCollection(tracks, named: title, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity).padding(.vertical, 6) }.buttonStyle(.glass)
        }.disabled(tracks.isEmpty)
    }
}

struct SearchView: View {
    @Environment(MusicPlayer.self) private var player
    @Binding var showPlayer: Bool
    @State private var query = ""
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var results: [Track] { player.tracks.filter { $0.matches(term) } }
    private var playlists: [Playlist] { player.playlists.filter { !term.isEmpty && "\($0.name) \($0.description)".localizedCaseInsensitiveContains(term) } }
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    Text(term.isEmpty ? "Songs" : "Search results").font(.system(size: 34, design: .serif)).tracking(-0.8)
                    Text(term.isEmpty ? "Find a song, artist, album, or playlist." : "\(results.count) tracks · \(playlists.count) playlists").font(.subheadline).foregroundStyle(Theme.secondary)
                    ForEach(playlists) { playlist in
                        NavigationLink { PlaylistDetailView(playlistID: playlist.id, showPlayer: $showPlayer) } label: { PlaylistRow(playlist: playlist) }.buttonStyle(.plain)
                    }
                    ForEach(results) { track in TrackRow(track: track) { player.select(track, within: results, named: "Search results"); showPlayer = true } }
                    if results.isEmpty && playlists.isEmpty { ContentUnavailableView.search(text: query) }
                }.padding(24).frame(maxWidth: 600).frame(maxWidth: .infinity)
            }.background { AppBackground() }.navigationTitle("Search").navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, prompt: "Songs, artists, albums, playlists")
        }
    }
}
