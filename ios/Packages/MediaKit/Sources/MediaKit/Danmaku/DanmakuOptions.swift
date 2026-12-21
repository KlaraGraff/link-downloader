public struct DanmakuOptions: Codable, Equatable, Sendable {
    public var enabled = true
    public var stride = 2
    public var opacity = 0.82
    public var size = 1.0
    public var area = 75
    // Older saved options have no weight field.
    private var minimumWeight: Int?
    public var blockLevel: Int {
        get { minimumWeight ?? 0 }
        set { minimumWeight = newValue }
    }

    public init() {}
}
