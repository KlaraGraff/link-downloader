import SwiftUI

/// The star on a parsed card. Takes no room on a card whose link can't be kept.
struct FavoriteButton: View {
    let candidate: FavoriteCandidate
    let store: FavoritesStore

    var body: some View {
        FavoriteStar(candidate: candidate, store: store)
            .id(candidate.card)
    }
}

private struct FavoriteStar: View {
    let candidate: FavoriteCandidate
    let store: FavoritesStore

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @State private var tapCount = 0

    var body: some View {
        let mark = store.mark(for: candidate)
        let isOn = mark?.saved.isEmpty == false
        // Not a Group: that would watch the card again each time the branch changes.
        ZStack {
            if mark?.link.isEmpty != true {
                Button {
                    tapCount += 1
                    Task {
                        if let message = await store.toggle(candidate) { router.showToast(message) }
                    }
                } label: {
                    Image(systemName: isOn ? "star.fill" : "star")
                        .font(.body)
                        .foregroundStyle(isOn ? palette.accent : palette.textSecondary)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Keeps its place while the first check runs, so the title beside it doesn't move.
                .opacity(mark == nil ? 0 : 1)
                .disabled(mark == nil || store.isWriting)
                .accessibilityHidden(mark == nil)
                .accessibilityLabel(isOn ? "取消收藏" : "收藏")
                .accessibilityIdentifier("favorite.star")
                .sensoryFeedback(Motion.Feedback.selection, trigger: tapCount)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .onAppear { store.watch(candidate) }
        .onChange(of: env.isEngineReady) { store.checkNewCards() }
        .onDisappear { store.unwatch(candidate) }
    }
}
