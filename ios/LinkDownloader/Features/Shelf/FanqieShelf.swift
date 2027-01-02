import CoreKit
import Foundation
import Observation

struct FanqieBook: Identifiable, Equatable, Decodable, Sendable {
    let title: String
    let url: String
    let group: String
    let cover: String

    var id: String { url }
}

struct FanqieShelf: Equatable, Sendable {
    let account: String
    let books: [FanqieBook]
    let skipped: Int

    /// In shelf order, books without a group last.
    var groups: [String] {
        var seen = Set<String>()
        let names = books.map(\.group).filter { seen.insert($0).inserted }
        return names.filter { !$0.isEmpty } + names.filter(\.isEmpty)
    }

    func books(matching query: String, in group: String?) -> [FanqieBook] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return books.filter {
            (group == nil || $0.group == group)
                && (key.isEmpty || $0.title.localizedCaseInsensitiveContains(key) || $0.group.localizedCaseInsensitiveContains(key))
        }
    }
}

struct FanqieShelfFailure: Error, Equatable {
    var message: String
    var needsLogin = false
    var needsVerification = false
}

protocol FanqieShelfReading: Sendable {
    func shelf(refresh: Bool) async -> Result<FanqieShelf, FanqieShelfFailure>
    /// False when the saved login is no longer the one the shelf was read with.
    func isCurrent(account: String) async -> Bool
}

struct PythonFanqieShelfService: FanqieShelfReading {
    let runtime: any PythonRuntime

    private struct ShelfReply: Decodable, Sendable {
        var account: String?
        var books: [FanqieBook]?
        var skipped: Int?
        var error: String?
        var login: Bool?
        var verify: Bool?
    }

    private struct CurrentReply: Decodable, Sendable {
        let current: Bool
    }

    func shelf(refresh: Bool) async -> Result<FanqieShelf, FanqieShelfFailure> {
        let answer: ShelfReply? = try? await call("fanqie_shelf", ["refresh": refresh])
        guard let reply = answer else {
            return .failure(FanqieShelfFailure(message: "读取书架失败，请稍后重试"))
        }
        if let account = reply.account, let books = reply.books, reply.error == nil {
            return .success(FanqieShelf(account: account, books: books, skipped: reply.skipped ?? 0))
        }
        return .failure(FanqieShelfFailure(
            message: reply.error ?? "读取书架失败，请稍后重试",
            needsLogin: reply.login ?? false,
            needsVerification: reply.verify ?? false
        ))
    }

    func isCurrent(account: String) async -> Bool {
        let reply: CurrentReply? = try? await call("fanqie_shelf_current", ["account": account])
        return reply?.current ?? false
    }

    /// Not on the main actor: a long shelf is decoded here.
    private func call<Arguments: Encodable, Value: Decodable & Sendable>(_ name: String, _ arguments: Arguments) async throws -> Value? {
        let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        let raw = try await runtime.call(function: name, argsJSON: json)
        return try JSONDecoder().decode(PythonBridgeEnvelope<Value>.self, from: Data(raw.utf8)).data
    }
}

@Observable
@MainActor
final class FanqieShelfViewModel {
    enum State: Equatable {
        case loading
        case failed(FanqieShelfFailure)
        case ready(FanqieShelf)
    }

    private(set) var state: State = .loading
    private(set) var isSubmitting = false
    private(set) var picked: Set<String> = []
    var query = ""
    var group: String?

    private let service: any FanqieShelfReading
    /// Goes up with every read and when the page closes: an answer to an older one is dropped.
    private var request = 0

    init(service: any FanqieShelfReading) {
        self.service = service
    }

    func load(refresh: Bool = false) async {
        request += 1
        let mine = request
        state = .loading
        isSubmitting = false
        picked = []
        query = ""
        group = nil
        let result = await service.shelf(refresh: refresh)
        guard mine == request else { return }
        switch result {
        case .success(let shelf): state = .ready(shelf)
        case .failure(let failure): state = .failed(failure)
        }
    }

    func close() {
        request += 1
        isSubmitting = false
    }

    func toggle(_ book: FanqieBook) {
        guard !isSubmitting else { return }
        if picked.remove(book.url) == nil { picked.insert(book.url) }
    }

    func clearPicked() {
        guard !isSubmitting else { return }
        picked = []
    }

    /// The picked addresses in shelf order. Nil when the page was closed meanwhile or the login changed: nothing is added then.
    func submit() async -> [String]? {
        guard case .ready(let shelf) = state, !isSubmitting else { return nil }
        let urls = shelf.books.map(\.url).filter(picked.contains)
        guard !urls.isEmpty else { return nil }
        isSubmitting = true
        let mine = request
        let isCurrent = await service.isCurrent(account: shelf.account)
        guard mine == request else { return nil }
        isSubmitting = false
        guard isCurrent else {
            state = .failed(FanqieShelfFailure(message: "番茄登录已变化，请重新读取书架"))
            return nil
        }
        return urls
    }
}
