import SwiftUI
import AVKit

private struct TVStation: Decodable {
    let name: String
    let url: URL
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
                    LiveScreen(stations: visible, initial: selection.id)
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
    @State private var error = false
    @State private var attempt = UUID()

    init(stations: [TVStation], initial: Int) {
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
            if error {
                VStack {
                    Text("Kanał jest chwilowo niedostępny.")
                    Button("Ponów") { attempt = UUID() }
                }.padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxHeight: .infinity)
            }
        }.foregroundStyle(.white).statusBarHidden()
        .task(id: attempt) {
            error = false
            let item = AVPlayerItem(url: stations[index].url)
            player.replaceCurrentItem(with: item)
            player.play()
            var started = false
            var elapsed = 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                if player.timeControlStatus == .playing { started = true }
                elapsed += 1
                if item.status == .failed || (!started && elapsed >= 50) {
                    player.pause()
                    error = true
                    return
                }
            }
        }.onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }
    private func change(_ step: Int) {
        index = (index + step + stations.count) % stations.count
        attempt = UUID()
    }
}
