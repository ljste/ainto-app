import SwiftUI
import AppKit

/// SwiftUI pages opened from the launcher.
struct MainView: View {
    @ObservedObject var viewModel: SearchViewModel

    var body: some View {
        Group {
            switch viewModel.page {
            case .main:
                EmptyView()
            case .clipboard:
                ClipboardView(viewModel: viewModel)
            case .snippets:
                SnippetView(viewModel: viewModel)
            }
        }
        .panelChrome()
    }
}

/// Keyboard shortcut hint badge.
struct KeyHint: View {
    let keys: [String]
    let label: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(keys, id: \.self) { key in
                Keycap(key: key)
            }
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 3)
        }
    }
}

/// NSVisualEffectView wrapper for SwiftUI — real macOS vibrancy blur.
struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
