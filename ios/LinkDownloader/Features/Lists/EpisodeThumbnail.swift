import NukeUI
import SwiftUI

/// A small picture of a work, or of the author of a list.
struct EpisodeThumbnail: View {
    let address: String
    let isAvatar: Bool

    @Environment(\.palette) private var palette

    private var size: CGSize { isAvatar ? CGSize(width: 38, height: 38) : CGSize(width: 44, height: 52) }

    var body: some View {
        LazyImage(request: URL(string: address).map { CoverImagePipeline.makeRequest(url: $0, targetSize: size) }) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: isAvatar ? "person.fill" : "photo").foregroundStyle(palette.textTertiary)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(palette.subtle)
        .clipShape(RoundedRectangle(cornerRadius: isAvatar ? size.width / 2 : 6, style: .continuous))
        .accessibilityHidden(true)
    }
}
