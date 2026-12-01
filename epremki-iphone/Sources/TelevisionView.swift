import SwiftUI
import AVKit

private struct TVStation: Decodable {
    let name: String
    let alternate: URL?
}

private struct ChannelSelection: Identifiable {
    let id: Int
}

struct TelevisionView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("tvCountry") private var country = "Polska"
    @State private var catalog: [String: [TVStation]] = [:]
    @State private var query = ""
    @State private var selected: ChannelSelection?
    @State private var loadFailed = false
    private var stations: [TVStation] {
        let all = catalog[country] ?? []
        return query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        NavigationStack {
            VStack {
                Picker("Kraj", selection: $country) {
                    ForEach(["Polska", "Niemcy", "Portugalia"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).padding(.horizontal)
                let visible = stations
                if loadFailed { Text("Nie udało się odczytać listy TV.") }
                else if catalog.isEmpty { ProgressView() }
                else if visible.isEmpty { Text("Brak pasujących kanałów.") }
                List(visible.indices, id: \.self) { index in
                    Button { selected = ChannelSelection(id: index) } label: {
                        Label(visible[index].name, systemImage: "play.tv")
                    }
                }
                .fullScreenCover(item: $selected) { selection in
                    LiveScreen(stations: visible, initial: selection.id, country: country)
                }
            }.navigationTitle("Telewizja")
            .searchable(text: $query, prompt: "Szukaj kanału")
            .toolbar { Button("Zamknij") { dismiss() } }
        }.task {
            guard catalog.isEmpty else { return }
            do {
                catalog = try await Task.detached {
                    guard let file = Bundle.main.url(forResource: "Telewizja", withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
                    return try JSONDecoder().decode([String: [TVStation]].self, from: Data(contentsOf: file))
                }.value
            } catch { loadFailed = true }
        }
    }
}

private struct LiveScreen: View {
    let stations: [TVStation]
    @State private var index: Int
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    let country: String
    @State private var error: String?
    @State private var status = ""
    @State private var attempt = UUID()

    init(stations: [TVStation], initial: Int, country: String) {
        self.country = country
        self.stations = stations
        _index = State(initialValue: initial)
    }
    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player).ignoresSafeArea()
            HStack {
                Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Zamknij")
                Text(stations[index].name).lineLimit(1)
                Spacer()
                Button { change(-1) } label: { Image(systemName: "minus") }.accessibilityLabel("Poprzedni kanał")
                Button { change(1) } label: { Image(systemName: "plus") }.accessibilityLabel("Następny kanał")
            }.buttonStyle(.bordered).padding(8).background(.black.opacity(0.65))
            if let error = error {
                VStack {
                    Text(error).multilineTextAlignment(.center)
                    Button("Ponów") { attempt = UUID() }
                }.padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxHeight: .infinity)
            }
            if !status.isEmpty && error == nil {
                Text(status).padding(10).background(.black.opacity(0.75), in: Capsule())
                    .frame(maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }.foregroundStyle(.white).statusBarHidden()
        .task(id: attempt) {
            error = nil
            let station = stations[index]
            player.replaceCurrentItem(with: nil)
            status = "Łączenie…"
            var failure = "Brak dostępnego źródła dla tej stacji."
            do {
                if let url = station.alternate {
                    do { try await play(url); return }
                    catch { try Task.checkCancellation(); failure = error.localizedDescription }
                }
                let candidates = try await TVResolver.candidates(station.name, country: country)
                for (offset, candidate) in candidates.prefix(5).enumerated() {
                    try Task.checkCancellation()
                    status = offset == 0 ? "Pobieranie adresu kanału…" : "Próba kolejnego wariantu…"
                    do {
                        let url = try await TVResolver.resolve(candidate)
                        try Task.checkCancellation()
                        try await play(url)
                        return
                    } catch { try Task.checkCancellation(); failure = error.localizedDescription }
                }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            status = ""
            player.replaceCurrentItem(with: nil)
            error = failure
        }.onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }
    @MainActor private func play(_ url: URL) async throws {
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        player.play()
        var waited = 0
        while true {
            try await Task.sleep(nanoseconds: 250_000_000)
            if item.status == .failed {
                if let code = item.errorLog()?.events.last?.errorStatusCode, (400...599).contains(code) {
                    throw TVProblem("Serwer kanału zwrócił HTTP " + String(code) + ".")
                }
                throw item.error ?? TVProblem("Odtwarzacz nie może odczytać tego strumienia.")
            }
            if player.timeControlStatus == .playing { status = ""; waited = 0 }
            else if player.rate == 0 && item.status == .readyToPlay && status.isEmpty { continue }
            else {
                waited += 1
                if waited >= 60 { throw TVProblem("Kanał nie rozpoczął odtwarzania w ciągu 15 sekund.") }
            }
        }
    }

    private func change(_ step: Int) {
        index = (index + step + stations.count) % stations.count
        attempt = UUID()
    }
}

private struct TVProblem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private enum TVResolver {
    struct Candidate: Decodable {
        let name: String
        let url: URL
        let tags: [String]?
    }
    private struct Page: Decodable { let items: [Candidate] }
    private struct Stream: Decodable { let url: URL }

    private static func baseName(_ name: String) -> String {
        name.replacingOccurrences(of: #"(?i)(?:\s*\(\d+\)|\s+(?:HD|FHD|UHD|SD))+$"#,
                                  with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func key(_ name: String) -> String {
        baseName(name).lowercased().filter { $0.isLetter || $0.isNumber }
    }
    static func candidates(_ name: String, country: String) async throws -> [Candidate] {
        let group = ["Polska":"Poland","Portugalia":"Portugal","Niemcy":"Germany"][country] ?? country
        let page: Page = try await load("/live/catalog/live/channels.json",
            [URLQueryItem(name: "search", value: baseName(name)), URLQueryItem(name: "filter[group]", value: group)])
        let matches = page.items.filter { key($0.name) == key(name) && ($0.tags?.contains(group) ?? true) }
        return matches.filter { $0.name == name } + matches.filter { $0.name != name }
    }
    static func resolve(_ candidate: Candidate) async throws -> URL {
        let stream: Stream = try await load("/live/resolve", [URLQueryItem(name: "url", value: candidate.url.absoluteString)])
        guard ["http","https"].contains(stream.url.scheme ?? "") else { throw TVProblem("Nieobsługiwany adres kanału.") }
        return stream.url
    }
    private static func load<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async throws -> T {
        var components = URLComponents()
        components.scheme = "https"; components.host = "geil.to"; components.path = path
        components.queryItems = query
        guard let url = components.url else { throw URLError(.badURL) }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else { throw TVProblem("Serwis TV zwrócił HTTP " + String(http.statusCode) + ".") }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
