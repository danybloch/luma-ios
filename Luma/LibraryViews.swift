import SwiftUI
import Foundation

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

enum CollectionSource {
    case all, favorites, recent, album(String, String), artist(String)
    @MainActor func tracks(in player: MusicPlayer) -> [Track] {
        switch self {
        case .all: player.tracks
        case .favorites: player.favoriteTracks
        case .recent: player.recentTracks
        case .album(let name, let artist): player.tracks.filter { $0.album == name && $0.albumGroupingArtist == artist }.sorted(by: Track.albumOrder)
        case .artist(let name): player.tracks.filter { $0.artist == name }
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

    private var albums: [Track] {
        var seen: Set<String> = []
        return filteredLibrary.filter { seen.insert($0.albumKey).inserted }.sorted { lhs, rhs in
            if lhs.album != rhs.album { return LibraryAlphabet.precedes(lhs.album, rhs.album) }
            if lhs.albumGroupingArtist != rhs.albumGroupingArtist {
                return LibraryAlphabet.precedes(lhs.albumGroupingArtist, rhs.albumGroupingArtist)
            }
            return lhs.albumKey < rhs.albumKey
        }
    }

    private var artists: [String] {
        Set(filteredLibrary.map(\.artist)).sorted(by: LibraryAlphabet.precedes)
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

    private func albumTile(_ album: Track) -> some View {
        NavigationLink {
            TrackCollectionView(title: album.album, subtitle: album.albumGroupingArtist, source: .album(album.album, album.albumGroupingArtist), showPlayer: $showPlayer)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                TrackArtwork(track: album).aspectRatio(1, contentMode: .fit).clipShape(.rect(cornerRadius: 14))
                Text(album.album).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(album.albumGroupingArtist).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }.buttonStyle(.plain)
    }

    private func artistRow(_ artist: String, count: Int) -> some View {
        NavigationLink {
            TrackCollectionView(title: artist, subtitle: "Artist", source: .artist(artist), showPlayer: $showPlayer)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle").font(.system(size: 38, weight: .ultraLight)).frame(width: 54, height: 54).background(.white.opacity(0.05), in: Circle())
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
        let albumGroups = section == .albums ? LibraryAlphabet.groups(albums, by: { $0.album }) : []
        let artistGroups = section == .artists ? LibraryAlphabet.groups(artists, by: { $0 }) : []
        let artistCounts = section == .artists ? Dictionary(grouping: player.tracks, by: \.artist).mapValues { $0.count } : [:]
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
                                        ForEach(group.items, id: \.self) { artist in
                                            artistRow(artist, count: artistCounts[artist] ?? 0)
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
    private var tracks: [Track] { source.tracks(in: player) }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if let track = tracks.first { TrackArtwork(track: track).frame(width: 170, height: 170).clipShape(.rect(cornerRadius: 20)).frame(maxWidth: .infinity).padding(.vertical, 12) }
                Text(title).font(.system(size: 32, design: .serif))
                if !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(Theme.secondary) }
                Text("\(tracks.count) tracks · \(formattedTime(tracks.compactMap(\.length).reduce(0, +)))").font(.caption).foregroundStyle(Theme.secondary)
                CollectionControls(tracks: tracks, title: title)
                if tracks.isEmpty { ContentUnavailableView("No songs", systemImage: "music.note", description: Text("No songs in this collection.")) }
                ForEach(tracks) { track in TrackRow(track: track) { player.select(track, within: tracks, named: title); showPlayer = true } }
            }.padding(24).frame(maxWidth: 600).frame(maxWidth: .infinity)
        }.background { AppBackground() }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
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
