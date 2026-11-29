import SwiftUI

enum InstrumentSkin {
    static let ink = Color(red: 0.14, green: 0.15, blue: 0.15)
    static let muted = Color(red: 0.32, green: 0.34, blue: 0.34)
    static let face = Color(red: 0.92, green: 0.93, blue: 0.92)
    static let edge = Color(red: 0.66, green: 0.68, blue: 0.67)
    static let well = Color(red: 0.80, green: 0.82, blue: 0.81)
    static let red = Color(red: 200.0 / 255, green: 51.0 / 255, blue: 34.0 / 255)
    static let preview = Color(white: 0.065)
}

struct InstrumentPanel: View {
    let seam: VerticalEdge
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        LinearGradient(colors: [Color(white: 0.956), InstrumentSkin.face, Color(white: 0.887)],
                       startPoint: .top, endPoint: .bottom)
            .overlay(alignment: seam == .top ? .top : .bottom) {
                VStack(spacing: 0) {
                    InstrumentSkin.edge.frame(height: 1 / displayScale)
                    Color.white.opacity(0.65).frame(height: 1 / displayScale)
                }
            }
            .accessibilityHidden(true)
    }
}

enum InstrumentKeyFace {
    case raised, inset, primary, disabled

    private var tones: [Color] {
        switch self {
        case .raised: [Color(white: 0.985), Color(white: 0.885)]
        case .inset: [InstrumentSkin.well, Color(white: 0.884)]
        case .primary: [Color(white: 0.235), Color(white: 0.145)]
        case .disabled: [Color(white: 0.925), Color(white: 0.85)]
        }
    }

    var text: Color {
        switch self {
        case .primary: Color(white: 0.98)
        case .disabled: InstrumentSkin.muted
        case .raised, .inset: InstrumentSkin.ink
        }
    }

    func bezel(corner: CGFloat = 4) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner)
        return shape
            .fill(LinearGradient(colors: tones, startPoint: .top, endPoint: .bottom))
            .overlay {
                shape.strokeBorder(self == .primary ? Color(white: 0.09) : InstrumentSkin.edge, lineWidth: 0.75)
            }
            .overlay {
                shape.inset(by: 1)
                    .strokeBorder(
                        LinearGradient(colors: [.white.opacity(self == .primary ? 0.23 : 0.78), .clear],
                                       startPoint: self == .inset ? .bottom : .top,
                                       endPoint: self == .inset ? .top : .bottom),
                        lineWidth: 0.75
                    )
            }
    }
}

struct InstrumentButtonStyle: ButtonStyle {
    var primary = false
    var selected = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        let face: InstrumentKeyFace = !enabled ? .disabled : primary ? .primary
            : configuration.isPressed || selected ? .inset : .raised
        return configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(face.text)
            .padding(.horizontal, primary ? 11 : 7)
            .frame(minWidth: 27, minHeight: primary ? 27 : 23)
            .background(face.bezel())
            .contentShape(Rectangle())
    }
}

struct InstrumentToggleStyle: ToggleStyle {
    func makeBody(configuration: ToggleStyleConfiguration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
        }
        .buttonStyle(InstrumentButtonStyle(selected: configuration.isOn))
        .accessibilityValue(configuration.isOn ? "开启" : "关闭")
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

struct InstrumentMenuStyle: MenuStyle {
    var showsArrow = true
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: MenuStyleConfiguration) -> some View {
        let face: InstrumentKeyFace = enabled ? .raised : .disabled
        return Menu(configuration)
            .menuStyle(.borderlessButton)
            .menuIndicator(showsArrow ? .visible : .hidden)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(face.text)
            .tint(face.text)
            .padding(.horizontal, 4)
            .frame(minWidth: 27, minHeight: 23)
            .background(face.bezel())
    }
}
