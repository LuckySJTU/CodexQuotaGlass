import SwiftUI

extension View {
  @ViewBuilder
  func quotaGlass(cornerRadius: CGFloat = 18, interactive: Bool = false) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

    if #available(macOS 26.0, *) {
      self.glassEffect(.regular.interactive(interactive), in: shape)
    } else {
      self
        .background(.regularMaterial, in: shape)
        .overlay {
          shape.stroke(.quaternary, lineWidth: 1)
        }
    }
  }

  @ViewBuilder
  func quotaGlassGroup() -> some View {
    if #available(macOS 26.0, *) {
      // Batch glass rendering without merging separate cards and controls.
      GlassEffectContainer(spacing: 0) {
        self
      }
    } else {
      self
    }
  }

  @ViewBuilder
  func quotaGlassButton(prominent: Bool = false) -> some View {
    if #available(macOS 26.0, *) {
      if prominent {
        self.buttonStyle(.glassProminent)
      } else {
        self.buttonStyle(.glass)
      }
    } else if prominent {
      self.buttonStyle(.borderedProminent)
    } else {
      self.buttonStyle(.bordered)
    }
  }
}
