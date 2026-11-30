import SwiftUI

enum MangaDexRoute: Hashable {
    case manga(UUID, String)
    case chapter(UUID)
}

struct MangaDexScreen: View {
    @Binding var path: [MangaDexRoute]
    @State private var query = ""
    @State private var results: [MangaDex.Manga]?
    @State private var search: Task<Void, Never>?
    @State private var isSearching = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                HStack {
                    TextField(L("Manga title or chapter link"), text: $query)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .onSubmit(submit)
                    Button(L("Go"), systemImage: "arrow.forward", action: submit)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if isSearching { ProgressView().frame(maxWidth: .infinity) }
            if let error { Text(error).foregroundStyle(.red) }
            if let results {
                if results.isEmpty {
                    ContentUnavailableView(L("No matching manga"), systemImage: "magnifyingglass")
                }
                ForEach(results) { manga in
                    NavigationLink(value: MangaDexRoute.manga(manga.id, manga.title)) {
                        Text(manga.title)
                    }
                }
            }
        }
        .navigationTitle("MangaDex")
        .onDisappear {
            search?.cancel()
            isSearching = false
        }
    }

    private func submit() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        search?.cancel()
        error = nil
        if let chapter = MangaDex.chapterID(text) {
            isSearching = false
            path.append(.chapter(chapter))
            return
        }
        results = nil
        guard !text.contains("://") else {
            isSearching = false
            error = L("Enter a MangaDex chapter link")
            return
        }
        isSearching = true
        search = Task {
            do {
                let matches = try await MangaDex.search(text)
                try Task.checkCancellation()
                results = matches
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { isSearching = false }
        }
    }
}

struct MangaDexChaptersScreen: View {
    let id: UUID
    let title: String
    @State private var chapters: [MangaDex.Entry] = []
    @State private var nextOffset: Int? = 0
    @State private var isLoading = false
    @State private var error: String?

    var body: some View {
        List {
            Section(L("Chapters")) {
                ForEach(chapters) { chapter in
                    NavigationLink(value: MangaDexRoute.chapter(chapter.id)) {
                        VStack(alignment: .leading, spacing: 5) {
                            if let number = chapter.number, !number.isEmpty {
                                Text("\(L("Chapter")) \(number)").font(.headline)
                                if !chapter.title.isEmpty { Text(chapter.title).font(.subheadline) }
                            } else {
                                Text(chapter.title.isEmpty ? L("Chapter") : chapter.title).font(.headline)
                            }
                            let language = AppLocalization.shared.locale.localizedString(forIdentifier: chapter.language) ?? chapter.language
                            Text(([language] + chapter.groups).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                }
                if isLoading { ProgressView().frame(maxWidth: .infinity) }
                if let error {
                    Text(error).foregroundStyle(.red)
                    Button(L("Reload")) { Task { await load() } }
                } else if chapters.isEmpty && nextOffset == nil {
                    ContentUnavailableView(L("No chapters available"), systemImage: "book.closed")
                } else if !isLoading && (nextOffset ?? 0) > 0 {
                    Button(L("Load more chapters")) { Task { await load() } }
                }
            }
        }
        .navigationTitle(title)
        .task { if nextOffset == 0 { await load() } }
    }

    private func load() async {
        guard !isLoading, let offset = nextOffset else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            let page = try await MangaDex.chapters(for: id, offset: offset)
            try Task.checkCancellation()
            var seen = Set(chapters.map(\.id))
            chapters.append(contentsOf: page.entries.filter { seen.insert($0.id).inserted })
            nextOffset = page.nextOffset
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct MangaDexChapterScreen: View {
    @Environment(MangaLibrary.self) private var library
    let id: UUID
    var showLibrary: (UUID) -> Void
    @State private var chapter: SourceChapter?
    @State private var isLoading = false
    @State private var error: String?
    @State private var revalidate = true
    @State private var newCopy = false

    var body: some View {
        List {
            if let chapter {
                Section {
                    Text("\(chapter.images.count) \(L("pages"))")
                    MangaDexCredit(groups: chapter.scanlationGroups ?? [])
                    if let url = URL(string: chapter.url) {
                        Link(destination: url) { Label(L("Open on MangaDex"), systemImage: "safari") }
                    }
                }
                Section {
                    Button(L("Translate this chapter"), systemImage: "translate") {
                        library.importChapter(chapter, revalidate: revalidate, newCopy: newCopy, onReady: showLibrary)
                    }.disabled(library.busy)
                    Toggle(L("Check source updates"), isOn: $revalidate)
                    Toggle(L("New copy"), isOn: $newCopy)
                }
            } else if let error {
                Text(error).foregroundStyle(.red)
                Button(L("Reload")) { Task { await load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(chapter?.title ?? L("Chapter"))
        .task { if chapter == nil { await load() } }
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            let result = try await MangaDex.chapter(id)
            try Task.checkCancellation()
            chapter = result
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct MangaDexCredit: View {
    let groups: [String]

    var body: some View {
        let text = groups.isEmpty ? "MangaDex" : "MangaDex · " + String(format: L("Translation by %@"), groups.joined(separator: ", "))
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}
