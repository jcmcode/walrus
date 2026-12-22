import SwiftUI

/// Start with the whole image visible. Larger screenshots can be inspected at the
/// preview's full resolution and scrolled in either direction.
struct FileImageView: View {
  let image: CGImage
  let name: String
  @State private var zoomed = false

  var body: some View {
    GeometryReader { geo in
      let width = CGFloat(image.width), height = CGFloat(image.height)
      let fits = width <= geo.size.width && height <= geo.size.height
      ZStack(alignment: .bottomTrailing) {
        if zoomed && !fits {
          ScrollView([.horizontal, .vertical]) {
            picture.frame(width: width, height: height)
              .frame(minWidth: geo.size.width, minHeight: geo.size.height)
          }
        } else {
          picture.scaledToFit()
            .frame(maxWidth: width, maxHeight: height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if !fits {
          Button {
            zoomed.toggle()
          } label: {
            Label(zoomed ? "Fit image" : "Zoom in", systemImage: zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass")
          }
          .controlSize(.small)
          .padding(8)
        }
      }
    }
    .background(Theme.bg)
  }

  private var picture: Image {
    Image(image, scale: 1, label: Text(name)).resizable()
  }
}
