extension HomeResultCard {
    var isParsing: Bool {
        if case .parsing = state { return true }
        return false
    }

    /// The user stops a waiting or running parse. Its late answer no longer counts.
    func pause() {
        guard isParsing else { return }
        endRun?()
        endRun = nil
        state = .paused
    }
}
