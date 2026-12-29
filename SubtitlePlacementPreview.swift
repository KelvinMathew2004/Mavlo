import SwiftUI

struct SubtitlePlacementPreview: View {
    let mode: String
    let percent: Double
    let fontSize: Int
    let design: String
    let color: String
    let backdrop: Bool
    @State private var selected = 3
    @Environment(\.mavloAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let formats: [(name: String, ratio: CGFloat)] = [
        ("4:3", 4 / 3), ("16:9", 16 / 9), ("2:1", 2), ("2.39:1", 2.39)
    ]

    private var ink: Color {
        switch color {
        case "yellow": Color(red: 0.98, green: 0.86, blue: 0.42)
        case "ivory": Color(red: 0.95, green: 0.93, blue: 0.88)
        default: .white
        }
    }

    private func frame(for ratio: CGFloat, in size: CGSize) -> CGRect {
        let w = min(size.width, size.height * ratio)
        let h = min(size.height, size.width / ratio)
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func screen(_ size: CGSize) -> some View {
        let picture = frame(for: formats[selected].ratio, in: size)
        let scale = size.width / 960
        let font = CGFloat(fontSize)
        let lineHeight = (ceil(NSFont.systemFont(ofSize: font, weight: .semibold).ascender -
                               NSFont.systemFont(ofSize: font, weight: .semibold).descender) + (backdrop ? 22 : 12)) * scale
        let bottom = SubtitlePlacement.bottom(screenHeight: size.height / scale,
            picture: picture.applying(.init(scaleX: 1 / scale, y: 1 / scale)),
            height: lineHeight / scale, percent: percent, inPicture: mode == "picture") * scale
        return ZStack {
            Color.black
            ForEach(formats.indices, id: \.self) { index in
                let rect = frame(for: formats[index].ratio, in: size)
                Rectangle()
                    .strokeBorder(.white.opacity(0.23), style: StrokeStyle(lineWidth: 0.75, dash: [4, 4]))
                    .frame(width: rect.width, height: rect.height)
            }
            Rectangle()
                .fill(.white.opacity(0.055))
                .overlay { Rectangle().strokeBorder(accent.color.opacity(0.88), lineWidth: 1.2) }
                .frame(width: picture.width, height: picture.height)
            Text("The journey begins.")
                .font(.system(size: font * scale, weight: .semibold,
                              design: design == "serif" ? .serif : design == "rounded" ? .rounded : .default))
                .foregroundStyle(ink)
                .shadow(color: .black, radius: 1, y: 1)
                .padding(.horizontal, 6)
                .frame(height: lineHeight)
                .background(.black.opacity(backdrop ? 0.8 : 0), in: RoundedRectangle(cornerRadius: 3))
                .position(x: size.width / 2, y: size.height - bottom - lineHeight / 2)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: mode)
    }

    var body: some View {
        VStack(spacing: 9) {
            GeometryReader { proxy in
                if proxy.size.width > 0 { screen(proxy.size) }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Subtitle preview, \(Int(percent)) percent from the bottom of the \(mode == "picture" ? "picture" : "screen")")
            Picker("Preview aspect ratio", selection: $selected) {
                ForEach(formats.indices, id: \.self) { i in Text(formats[i].name).tag(i) }
            }
            .labelsHidden().pickerStyle(.segmented)
            Text(mode == "speaker" ? "Speaker fallback on a 16:9 screen" :
                 mode == "picture" ? "Height from the bottom of the highlighted picture" : "Height from the bottom of the 16:9 screen")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 356)
        .frame(maxWidth: .infinity)
    }
}
