import SwiftUI
import UIKit

/// Step-1 debug screen: live feed, lens list, debug shutter and timings. Removed in step 2 (ticket 2.6).
struct DebugCameraView: View {
    @Bindable var model: CameraModel

    var body: some View {
        Group {
            switch model.access {
            case .checking: Color.black
            case .denied: NoAccessPlaceholder()
            case .allowed: camera
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private var camera: some View {
        VStack(spacing: 0) {
            PreviewView(renderer: model.renderer)
                .aspectRatio(3 / 4, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    lenses
                    formats
                    shutter
                    readouts
                }
                .padding(16)
            }
        }
    }

    private var lenses: some View {
        HStack(spacing: 8) {
            ForEach(model.capabilities?.backLenses ?? []) { lens in
                let selected = lens.id == model.lens?.id
                Button(model.capabilities?.label(for: lens) ?? "") { model.select(lens) }
                    .buttonStyle(.bordered)
                    .tint(selected ? .orange : .gray)
            }
            Spacer()
            if model.capabilities?.frontLens != nil {
                Button(model.lens?.position == .front ? "Back" : "Front") { model.toggleFront() }
                    .buttonStyle(.bordered)
                    .tint(.gray)
            }
        }
    }

    @ViewBuilder private var formats: some View {
        if let lens = model.lens {
            Picker("Format", selection: $model.rawKind) {
                if lens.supportsBayerRAW { Text("Bayer RAW").tag(RawKind.bayer) }
                if lens.supportsProRAW { Text("ProRAW").tag(RawKind.proRAW) }
            }
            .pickerStyle(.segmented)
        }
    }

    private var shutter: some View {
        HStack {
            Spacer()
            Button(action: model.shutter) {
                Circle()
                    .fill(model.ready ? Color.white : Color.gray)
                    .frame(width: 72, height: 72)
            }
            .disabled(!model.ready)
            .accessibilityLabel("Shutter")
            Spacer()
        }
    }

    private var readouts: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(format: "Preview %.1f fps · GPU %.2f ms avg, %.2f ms max",
                        model.preview.fps, model.preview.gpuMs, model.preview.maxGpuMs))
            if let lens = model.lens {
                Text("\(lens.name) · \(Int(lens.equivalentFocalLength.rounded())) mm eq · f/\(lens.aperture, specifier: "%.2g") · \(Int(lens.maxPreviewFrameRate)) fps max")
            }
            Text("Photos received \(model.photosReceived)")
            if let worst = model.worstRecentReadyMs {
                Text(String(format: "Worst press-to-ready, last 5: %.1f ms", worst))
                    .foregroundStyle(worst < 100 ? Color.primary : Color.orange)
            }
            ForEach(model.shots) { shot in
                Text(Self.describe(shot))
            }
            if let notice = model.notice {
                Text(notice).foregroundStyle(.orange)
            }
            if let table = model.capabilities {
                ShareLink(item: table.json(), preview: SharePreview("\(table.model).json")) {
                    Text("Share capability table")
                }
                .padding(.top, 8)
            }
        }
        .font(.system(.footnote, design: .monospaced))
        .foregroundStyle(.primary)
    }

    private static func describe(_ s: ShotTiming) -> String {
        let ready = s.pressToReadyMs.map { String(format: "%.1f", $0) } ?? "–"
        let photo = s.pressToPhotoMs.map { String(format: "%.0f", $0) } ?? "–"
        let kind = s.kind == .bayer ? "Bayer " : "ProRAW"
        return "#\(s.id) \(kind) ready \(ready) ms · photo \(photo) ms · \(s.width)×\(s.height)"
    }
}

/// Placeholder until the no-access screen in ticket 3.4.
private struct NoAccessPlaceholder: View {
    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        } label: {
            VStack(spacing: 4) {
                Text("No access to Camera")
                Text("Allow it in Settings").foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}
