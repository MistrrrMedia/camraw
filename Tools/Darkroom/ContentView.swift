import SwiftUI
import PhotosUI

struct ContentView: View {
    @StateObject private var m = DarkroomModel()
    @State private var pick: PhotosPickerItem?
    @State private var showOriginal = false
    private let accent = Color(red: 0.93, green: 0.27, blue: 0.29)

    var body: some View {
        VStack(spacing: 0) {
            viewer
            controls
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .tint(accent)
        .onChange(of: pick) { _, item in Task { await m.load(item) } }
    }

    // MARK: photo

    private var viewer: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            if let img = showOriginal ? (m.original ?? m.developed) : (m.developed ?? m.original) {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in showOriginal = true }
                        .onEnded { _ in showOriginal = false })
                    .accessibilityLabel(showOriginal ? "Original photo" : "Developed photo")
                    .accessibilityHint("Touch and hold to compare with the original")
            } else {
                PhotosPicker(selection: $pick, matching: .images) {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle").font(.system(size: 44))
                        Text("Choose a photo to develop").font(.headline)
                        Text("HDR photos from iPhone keep their real highlight values.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
            }
            if showOriginal || m.busy {
                Text(showOriginal ? "Original" : "Developing…")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                PhotosPicker(selection: $pick, matching: .images) { Label("Photo", systemImage: "photo") }
                Spacer()
                Button { m.reroll() } label: { Label("New grain", systemImage: "dice") }
                    .disabled(m.developed == nil)
                Button { Task { await m.saveFullSize() } } label: { Label("Save", systemImage: "square.and.arrow.down") }
                    .disabled(m.developed == nil || m.busy)
            }
            .lineLimit(1)
            .buttonStyle(.bordered)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Film.stocks) { s in
                        Button(s.name) { m.apply(s) }
                            .buttonStyle(.borderedProminent)
                            .tint(m.stockName == s.name ? accent : Color(white: 0.22))
                    }
                }
            }

            Text(m.statsLine).font(.caption).foregroundStyle(.secondary).lineLimit(2)

            ScrollView {
                VStack(spacing: 14) {
                    Picker("Film format", selection: Binding(get: { m.params.fmt }, set: { m.params.fmt = $0; m.edited() })) {
                        ForEach(Film.formats.indices, id: \.self) { i in
                            Text("\(Film.formats[i].name) (\(Film.formats[i].mm, specifier: "%g") mm)").tag(i)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    row("Film speed", "ISO \(Film.isos[m.params.iso])") {
                        Slider(value: Binding(get: { Double(m.params.iso) }, set: { m.params.iso = Int($0.rounded()); m.edited() }), in: 0...8, step: 1)
                    }
                    ForEach(Film.sliders) { s in
                        row(s.name, s.label(m.params[keyPath: s.key])) {
                            Slider(value: bind(s.key), in: s.range, step: s.step)
                        }
                        .opacity(s.key == \FilmParams.hl && m.hasGainMap ? 0.4 : 1)
                    }
                }
                .padding(.bottom, 8)
            }
            .frame(maxHeight: 300)
        }
        .padding()
        .background(Color(white: 0.08))
    }

    private func row<C: View>(_ name: String, _ value: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(accent)
            }
            .font(.subheadline)
            c()
        }
    }

    private func bind(_ k: WritableKeyPath<FilmParams, Double>) -> Binding<Double> {
        Binding(get: { m.params[keyPath: k] }, set: { m.params[keyPath: k] = $0; m.edited() })
    }
}
