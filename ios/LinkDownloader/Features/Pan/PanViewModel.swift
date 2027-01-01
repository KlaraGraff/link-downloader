import CoreKit
import Foundation
import Observation
import PanKit
import SwiftUI

/// Tri-state selection for directory tree nodes (mirrors Android `ToggleableState`).
enum PanTriCheckState: String, Sendable, Equatable {
    case off
    case mixed
    case on
}

/// Tree node representing one file or folder in a Pan share with lazy expansion and tri-state selection.
@Observable
@MainActor
final class PanTreeNode: Identifiable {
    let id: String
    let entry: PanShareEntry
    let depth: Int
    weak var parent: PanTreeNode?

    var checkState: PanTriCheckState
    /// Selection state to apply to lazily loaded children when this folder is later expanded.
    var restCheckState: PanTriCheckState
    var isExpanded: Bool = false
    var isLoading: Bool = false
    var isLoaded: Bool = false
    var loadNote: String = ""
    var children: [PanTreeNode] = []

    var isDirectory: Bool { entry.isDirectory }
    var name: String { entry.name }
    var lowercaseName: String { entry.name.lowercased() }
    var sizeBytes: Int64 { entry.sizeBytes }

    init(
        entry: PanShareEntry,
        depth: Int,
        parent: PanTreeNode?,
        initialState: PanTriCheckState = .on
    ) {
        self.id = entry.id
        self.entry = entry
        self.depth = depth
        self.parent = parent
        self.checkState = initialState
        self.restCheckState = initialState
    }
}

/// Interactive share browsing state for one Pan share link.
@Observable
@MainActor
final class PanShareSessionModel: Identifiable {
    let id: String
    let link: PanLink
    var sessionID: String = ""
    var title: String
    var entries: [PanShareEntry] = []
    var rootNodes: [PanTreeNode] = []
    var selectedEntryIDs: Set<String> = []
    var needPassword: Bool = false
    var passwordLabel: String = "提取码"
    var wrongPassword: Bool = false
    var passwordInput: String = ""
    var downloadNote: String = ""
    var stageNote: PanStageNote = PanStageNote()
    var searchQuery: String = ""
    /// The running `listTree` request of a search.
    var treeScan: Task<Void, Never>?
    var isSearchingTree: Bool { treeScan != nil }
    var treeSearchNote: String = ""
    var isAddingTasks: Bool = false
    var addProgressNote: String = ""
    var isLoading: Bool = false
    var errorMessage: String?

    var treeAskedDirIDs: Set<String> = []
    var autoExpandedNodeIDs: Set<String> = []
    var stageRequestSeq: Int = 0

    init(id: String = UUID().uuidString, link: PanLink) {
        self.id = id
        self.link = link
        self.title = link.url
        self.passwordInput = link.pwd
    }

    var trimmedLowerQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// ViewModel contract for `PanView` (owned and completed by WO-06).
@Observable
@MainActor
final class PanViewModel {
    static let stageProviders: Set<PanProvider> = [.baidu, .quark, .pikpak]
    static let browserAuthProviders: Set<PanProvider> = [.pikpak]

    private let panEngine: any PanEngine
    private let library: any Library

    var inputText: String = ""
    var shares: [PanShareSessionModel] = []
    var accounts: [PanAccount] = []
    var activeQRLogin: (provider: PanProvider, qr: PanQRLogin)?
    var activeQRStatusMessage: String = ""
    var isActiveQRExpired: Bool = false
    var activeCaptcha: PanCaptchaChallenge?
    var isRefreshingCaptcha: Bool = false
    var isRefreshingAccounts: Bool = false
    var errorMessage: String?

    private var eventTask: Task<Void, Never>?

    init(
        panEngine: any PanEngine = FakePanEngine(),
        library: any Library = FakeLibrary()
    ) {
        self.panEngine = panEngine
        self.library = library
    }

    // MARK: - Event Streaming (captchaAsked, listProgress, addProgress)

    func startEventListener() {
        guard eventTask == nil else { return }
        let engine = panEngine
        eventTask = Task.detached(priority: .utility) { [weak self] in
            let stream = await engine.events()
            for await event in stream {
                guard !Task.isCancelled else { break }
                switch event {
                case .captchaAsked, .listProgress, .addProgress, .fatal, .ready:
                    await self?.handleEngineEvent(event)
                case .progress, .tasksUpdated, .tgScanProgress:
                    continue
                }
            }
        }
    }

    func stopEventListener() {
        eventTask?.cancel()
        eventTask = nil
    }

    func handleEngineEvent(_ event: PanEngineEvent) async {
        switch event {
        case .captchaAsked:
            await checkPendingCaptchas()
        case .listProgress(let progress):
            applyListProgress(progress)
        case .addProgress(let progress):
            applyAddProgress(progress)
        case .fatal(let message):
            errorMessage = message
        case .ready:
            await refreshAccounts()
        default:
            break
        }
    }

    // MARK: - Link Detection & Share Sessions

    @discardableResult
    func submitInput(_ rawText: String? = nil) async -> Int {
        let text = (rawText ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return 0 }

        let detected = await panEngine.detectAll(text: text).filter { $0.provider != .telegram }
        guard !detected.isEmpty else {
            errorMessage = "未识别到支持的网盘或磁力链接（支持百度、夸克、123、Mega、PikPak、磁力）"
            return 0
        }

        errorMessage = nil
        var openedCount = 0
        for link in detected {
            if let existing = shares.first(where: { shareKey(for: $0.link) == shareKey(for: link) }) {
                if existing.needPassword || existing.errorMessage != nil {
                    let pwd = link.pwd.isEmpty ? existing.passwordInput : link.pwd
                    await submitPassword(shareID: existing.id, password: pwd)
                    openedCount += 1
                }
                continue
            }
            await openShare(link: link, password: link.pwd.isEmpty ? nil : link.pwd)
            openedCount += 1
        }
        if rawText == nil {
            inputText = ""
        }
        return openedCount
    }

    func openShare(link: PanLink, password: String? = nil) async {
        let model = PanShareSessionModel(link: link)
        model.isLoading = true
        shares.insert(model, at: 0)
        await loadShare(model: model, password: password)
    }

    func submitPassword(shareID: String, password: String) async {
        guard let model = shares.first(where: { $0.id == shareID }) else { return }
        model.passwordInput = password
        model.isLoading = true
        await loadShare(model: model, password: password)
    }

    func closeShare(shareID: String, animation: Animation? = nil) async {
        guard let idx = shares.firstIndex(where: { $0.id == shareID }) else { return }
        let sid = shares[idx].sessionID
        shares[idx].treeScan?.cancel()
        if let animation {
            withAnimation(animation) {
                _ = shares.remove(at: idx)
            }
        } else {
            shares.remove(at: idx)
        }
        if !sid.isEmpty {
            await panEngine.closeShare(sessionID: sid)
        }
    }

    // MARK: - Directory Tree Expansion & Tri-State Selection

    func toggleExpand(shareID: String, nodeID: String, animation: Animation? = nil) async {
        guard let share = shares.first(where: { $0.id == shareID }),
              let node = findNode(in: share.rootNodes, id: nodeID),
              node.isDirectory else { return }

        if let animation {
            withAnimation(animation) {
                node.isExpanded.toggle()
            }
        } else {
            node.isExpanded.toggle()
        }
        guard node.isExpanded, !node.isLoaded, !node.isLoading, !share.sessionID.isEmpty else { return }

        node.isLoading = true
        node.loadNote = "正在读取…"
        defer {
            node.isLoading = false
            node.loadNote = ""
        }

        do {
            let childrenEntries = try await panEngine.listDir(sessionID: share.sessionID, dirID: node.id)
            let nextChildren = childNodes(childrenEntries, of: node)
            let applyChildren = {
                node.children = nextChildren
                node.isLoaded = true
            }
            if let animation {
                withAnimation(animation, applyChildren)
            } else {
                applyChildren()
            }
            updateAncestors(from: node)
            syncSelectedEntryIDs(for: share)
            await refreshStageNoteIfNeeded(for: share)
        } catch {
            guard !node.isLoaded else { return } // a search has read this folder meanwhile
            let rollback = {
                node.isExpanded = false
                node.children = []
            }
            if let animation {
                withAnimation(animation, rollback)
            } else {
                rollback()
            }
            if node.checkState == .mixed {
                node.checkState = node.restCheckState
            }
            share.errorMessage = "读取目录失败：\(error.localizedDescription)"
        }
    }

    func toggleCheck(shareID: String, nodeID: String) async {
        guard let share = shares.first(where: { $0.id == shareID }),
              let node = findNode(in: share.rootNodes, id: nodeID) else { return }

        let nextState: PanTriCheckState = (node.checkState == .on) ? .off : .on
        setSubtreeState(node, to: nextState)
        updateAncestors(from: node.parent)
        syncSelectedEntryIDs(for: share)
        await refreshStageNoteIfNeeded(for: share)
    }

    func setAllSelection(shareID: String, selected: Bool) async {
        guard let share = shares.first(where: { $0.id == shareID }) else { return }
        let target: PanTriCheckState = selected ? .on : .off
        if share.trimmedLowerQuery.isEmpty {
            for root in share.rootNodes {
                setSubtreeState(root, to: target)
            }
        } else {
            let matched = matchingNodes(for: share)
            for node in matched {
                setSubtreeState(node, to: target)
                updateAncestors(from: node.parent)
            }
        }
        syncSelectedEntryIDs(for: share)
        await refreshStageNoteIfNeeded(for: share)
    }

    func selectOnlySearchMatches(shareID: String) async {
        guard let share = shares.first(where: { $0.id == shareID }) else { return }
        let matched = matchingNodes(for: share)
        for root in share.rootNodes {
            setSubtreeState(root, to: .off)
        }
        for node in matched {
            setSubtreeState(node, to: .on)
            updateAncestors(from: node.parent)
        }
        syncSelectedEntryIDs(for: share)
        await refreshStageNoteIfNeeded(for: share)
    }

    // MARK: - In-Directory Search (`listTree`)

    func searchInShare(shareID: String, query: String) async {
        guard let share = shares.first(where: { $0.id == shareID }) else { return }
        share.searchQuery = query
        let q = share.trimmedLowerQuery

        if q.isEmpty {
            collapseAutoExpandedNodes(in: share)
            share.treeSearchNote = ""
            return
        }

        // Typing another letter cancels the caller, not the scan: it goes on, and the newer search waits for it.
        while let scan = share.treeScan {
            share.treeSearchNote = "正在扫描子目录…"
            await scan.value
            guard !Task.isCancelled else { return }
        }
        let unloadedIDs = collectUnloadedDirIDs(in: share.rootNodes).filter { !share.treeAskedDirIDs.contains($0) }
        if !unloadedIDs.isEmpty, !share.sessionID.isEmpty {
            share.treeSearchNote = "正在扫描子目录…"
            let scan = Task { await scanTree(of: share, dirIDs: unloadedIDs) }
            share.treeScan = scan
            await scan.value
        } else {
            share.treeSearchNote = partialSearchNote(for: share)
        }

        autoExpandMatchingFolders(in: share)
    }

    private func scanTree(of share: PanShareSessionModel, dirIDs: [String]) async {
        let sessionID = share.sessionID
        defer { share.treeScan = nil }
        do {
            let tree = try await panEngine.listTree(sessionID: sessionID, ids: dirIDs)
            guard share.sessionID == sessionID else { return } // the share was opened again meanwhile
            attachTree(tree.folders, to: share.rootNodes)
            if tree.isTruncated { // too big to read as a whole: don't start again on every letter
                share.treeAskedDirIDs.formUnion(collectUnloadedDirIDs(in: share.rootNodes))
            }
            let note = partialSearchNote(for: share)
            share.treeSearchNote = share.trimmedLowerQuery.isEmpty ? "" :
                note.isEmpty && tree.hasFailures ? "部分目录扫描失败" : note
        } catch {
            guard share.sessionID == sessionID else { return }
            share.treeSearchNote = share.trimmedLowerQuery.isEmpty ? "" : "部分目录扫描失败：\(error.localizedDescription)"
        }
    }

    /// Not empty while folders are left that the engine didn't reach before its limit of 20,000 entries.
    private func partialSearchNote(for share: PanShareSessionModel) -> String {
        guard !share.treeAskedDirIDs.isEmpty,
              collectUnloadedDirIDs(in: share.rootNodes).contains(where: share.treeAskedDirIDs.contains) else { return "" }
        return "文件太多，只搜了前 2 万个"
    }

    func visibleNodes(for share: PanShareSessionModel) -> [PanTreeNode] {
        var result: [PanTreeNode] = []
        let q = share.trimmedLowerQuery

        if !q.isEmpty {
            var foldersWithDescendantHit: Set<String> = []
            func mark(_ nodes: [PanTreeNode]) -> Bool {
                var any = false
                for node in nodes {
                    let childHit = !node.children.isEmpty && mark(node.children)
                    if childHit {
                        foldersWithDescendantHit.insert(node.id)
                    }
                    if childHit || node.lowercaseName.contains(q) {
                        any = true
                    }
                }
                return any
            }
            _ = mark(share.rootNodes)

            func walkFiltered(_ nodes: [PanTreeNode], showAllDescendants: Bool) {
                for node in nodes {
                    let directHit = node.lowercaseName.contains(q)
                    if !showAllDescendants && !directHit && !foldersWithDescendantHit.contains(node.id) {
                        continue
                    }
                    result.append(node)
                    if node.isExpanded {
                        walkFiltered(node.children, showAllDescendants: showAllDescendants || directHit)
                    }
                }
            }
            walkFiltered(share.rootNodes, showAllDescendants: false)
            return result
        }

        func walk(_ nodes: [PanTreeNode]) {
            for node in nodes {
                result.append(node)
                if node.isExpanded {
                    walk(node.children)
                }
            }
        }
        walk(share.rootNodes)
        return result
    }

    func searchHitCount(for share: PanShareSessionModel) -> Int {
        let q = share.trimmedLowerQuery
        guard !q.isEmpty else { return 0 }
        func count(_ nodes: [PanTreeNode]) -> Int {
            nodes.reduce(0) { acc, node in
                acc + (node.lowercaseName.contains(q) ? 1 : 0) + count(node.children)
            }
        }
        return count(share.rootNodes)
    }

    func pickedEntries(for share: PanShareSessionModel) -> [PanShareEntry] {
        var picked: [PanShareEntry] = []
        func walk(_ nodes: [PanTreeNode]) {
            for node in nodes {
                switch node.checkState {
                case .on:
                    picked.append(node.entry)
                case .mixed:
                    walk(node.children)
                case .off:
                    break
                }
            }
        }
        if share.rootNodes.isEmpty {
            return share.entries.filter { share.selectedEntryIDs.contains($0.id) }
        }
        walk(share.rootNodes)
        return picked
    }

    func selectedSummary(for share: PanShareSessionModel) -> (count: Int, knownBytes: Int64, unknownFolders: Int) {
        if share.rootNodes.isEmpty {
            let picked = share.entries.filter { share.selectedEntryIDs.contains($0.id) }
            let total = picked.reduce(Int64(0)) { $0 + (!$1.isDirectory && $1.sizeBytes > 0 ? $1.sizeBytes : 0) }
            return (picked.count, total, 0)
        }
        var pickedCount = 0
        var knownBytes: Int64 = 0
        var unloadedFolders = 0

        func sumSubtreeMetrics(_ list: [PanTreeNode]) {
            for node in list {
                if node.checkState == .off { continue }
                if !node.isDirectory {
                    knownBytes += max(0, node.sizeBytes)
                } else {
                    if !node.isLoaded {
                        unloadedFolders += 1
                    }
                    sumSubtreeMetrics(node.children)
                }
            }
        }

        func walk(_ list: [PanTreeNode]) {
            for node in list {
                switch node.checkState {
                case .on:
                    pickedCount += 1
                    if !node.isDirectory {
                        knownBytes += max(0, node.sizeBytes)
                    } else {
                        if !node.isLoaded {
                            unloadedFolders += 1
                        }
                        sumSubtreeMetrics(node.children)
                    }
                case .mixed:
                    walk(node.children)
                case .off:
                    break
                }
            }
        }
        walk(share.rootNodes)
        return (pickedCount, knownBytes, unloadedFolders)
    }

    // MARK: - Enqueue & Stage Note

    func enqueueSelected(shareID: String, saveDir: String = "") async throws -> PanAddTasksResult? {
        guard let model = shares.first(where: { $0.id == shareID }), !model.sessionID.isEmpty else { return nil }
        let chosen = pickedEntries(for: model)
        guard !chosen.isEmpty else { return PanAddTasksResult() }

        model.isAddingTasks = true
        model.addProgressNote = "正在加入下载队列…"
        defer {
            model.isAddingTasks = false
            model.addProgressNote = ""
        }
        return try await panEngine.addShareTasks(sessionID: model.sessionID, entries: chosen, saveDir: saveDir)
    }

    func refreshStageNoteIfNeeded(for share: PanShareSessionModel) async {
        guard !share.sessionID.isEmpty, Self.stageProviders.contains(share.link.provider) else { return }
        let (sizes, unknownFolders) = pickedSizesAndUnloadedFolders(in: share.rootNodes)
        guard !sizes.isEmpty || unknownFolders > 0 else {
            share.stageNote = PanStageNote()
            return
        }
        share.stageRequestSeq += 1
        let seq = share.stageRequestSeq
        if let note = try? await panEngine.stageNote(sessionID: share.sessionID, sizes: sizes, folders: unknownFolders),
           seq == share.stageRequestSeq {
            share.stageNote = note
        }
    }

    // MARK: - Accounts, QR / Browser Login & Captcha

    func refreshAccounts(force: Bool = false) async {
        isRefreshingAccounts = true
        defer { isRefreshingAccounts = false }
        do {
            accounts = try await panEngine.accounts()
            if force {
                for account in accounts where account.loggedIn {
                    _ = try? await panEngine.refreshAccount(provider: account.provider, force: true)
                }
                accounts = try await panEngine.accounts()
            }
            for share in shares where !share.sessionID.isEmpty {
                await refreshStageNoteIfNeeded(for: share)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startQRLogin(provider: PanProvider) async throws {
        isActiveQRExpired = false
        activeQRStatusMessage = Self.browserAuthProviders.contains(provider) ? "请在浏览器完成授权…" : "正在获取二维码…"
        let qr = try await panEngine.startQRLogin(provider: provider)
        try Task.checkCancellation() // the sheet was closed meanwhile
        activeQRLogin = (provider, qr)
        activeQRStatusMessage = qr.hint.isEmpty ? "等待扫码确认" : qr.hint
    }

    func pollQRLogin() async throws -> PanQRPollResult? {
        guard let active = activeQRLogin else { return nil }
        let res = try await panEngine.pollQRLogin(provider: active.provider, qrID: active.qr.id)
        activeQRStatusMessage = res.message.isEmpty ? defaultPollStatusText(res.status) : res.message
        isActiveQRExpired = (res.status == .expired)
        if res.status == .confirmed {
            activeQRLogin = nil
            activeQRStatusMessage = ""
            isActiveQRExpired = false
            await refreshAccounts()
        }
        return res
    }

    /// Asks until the login is confirmed (true), or the code expired, was rejected or cancelled, or errors last (false).
    func waitForQRLogin(interval: Duration = .seconds(2)) async -> Bool {
        var failures = 0
        while !Task.isCancelled, activeQRLogin != nil, failures < maxFailedLoginChecks {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return false }
            do {
                guard let result = try await pollQRLogin() else { return false }
                if result.status == .confirmed { return true }
                if result.status == .expired || result.status == .error { return false }
                failures = 0
            } catch {
                failures += 1
            }
        }
        return false
    }

    func cancelQRLogin() {
        activeQRLogin = nil
        activeQRStatusMessage = ""
        isActiveQRExpired = false
    }

    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = try await panEngine.loginWithToken(provider: provider, token: trimmed)
        activeQRLogin = nil
        await refreshAccounts()
        return account
    }

    func logout(provider: PanProvider) async throws {
        try await panEngine.logout(provider: provider)
        await refreshAccounts()
    }

    func checkPendingCaptchas() async {
        if let list = try? await panEngine.pendingCaptchas(), let first = list.first {
            activeCaptcha = first
        }
    }

    func submitCaptcha(code: String) async throws {
        guard let captcha = activeCaptcha else { return }
        try await panEngine.submitCaptcha(id: captcha.id, code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        activeCaptcha = nil
        await checkPendingCaptchas()
    }

    func refreshCaptcha() async throws {
        guard let captcha = activeCaptcha else { return }
        isRefreshingCaptcha = true
        defer { isRefreshingCaptcha = false }
        try await panEngine.refreshCaptcha(id: captcha.id)
        await checkPendingCaptchas()
    }

    func cancelCaptcha() async throws {
        guard let captcha = activeCaptcha else { return }
        try await panEngine.cancelCaptcha(id: captcha.id)
        activeCaptcha = nil
        await checkPendingCaptchas()
    }

    // MARK: - Private Helpers

    private func loadShare(model: PanShareSessionModel, password: String?) async {
        defer { model.isLoading = false }
        do {
            let result = try await panEngine.openShare(link: model.link, password: password)
            model.needPassword = result.needPassword
            model.passwordLabel = result.passwordLabel.isEmpty ? "提取码" : result.passwordLabel
            model.wrongPassword = result.wrongPassword
            model.sessionID = result.sessionID
            model.title = result.title.isEmpty ? (result.entries.first?.name ?? model.link.url) : result.title
            model.entries = result.entries
            model.rootNodes = result.entries.map { PanTreeNode(entry: $0, depth: 0, parent: nil, initialState: .on) }
            model.selectedEntryIDs = Set(result.entries.map(\.id))
            model.downloadNote = result.downloadNote
            model.searchQuery = ""
            model.treeSearchNote = ""
            model.treeAskedDirIDs = []
            model.autoExpandedNodeIDs = []
            model.errorMessage = nil

            if !result.needPassword {
                let files = result.entries.filter { !$0.isDirectory }
                let dirsCount = result.entries.count - files.count
                let knownSize = files.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
                let parts: [String] = [
                    dirsCount > 0 ? "\(dirsCount) 个文件夹" : nil,
                    !files.isEmpty ? "\(files.count) 个文件" : nil,
                    knownSize > 0 ? knownSize.formatted(.byteCount(style: .file)) : nil
                ].compactMap { $0 }

                _ = try? await library.addParseRecord(
                    kind: .pan,
                    parseKey: "pan:\(model.link.provider.rawValue):\(model.link.id)",
                    title: model.title,
                    platform: result.providerName,
                    uploader: "",
                    sourceURL: model.link.url,
                    summaryInfo: parts.isEmpty ? "\(result.entries.count) 项" : parts.joined(separator: " · "),
                    count: result.entries.count,
                    sizeBytes: knownSize
                )
                await refreshStageNoteIfNeeded(for: model)
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func shareKey(for link: PanLink) -> String {
        "\(link.provider.rawValue):\(link.id.isEmpty ? link.url : link.id)"
    }

    private func findNode(in nodes: [PanTreeNode], id: String) -> PanTreeNode? {
        for node in nodes {
            if node.id == id { return node }
            if !node.children.isEmpty, let found = findNode(in: node.children, id: id) {
                return found
            }
        }
        return nil
    }

    private func setSubtreeState(_ node: PanTreeNode, to state: PanTriCheckState) {
        node.checkState = state
        node.restCheckState = state
        for child in node.children {
            setSubtreeState(child, to: state)
        }
    }

    private func updateAncestors(from node: PanTreeNode?) {
        var current = node
        while let parent = current {
            guard !parent.children.isEmpty else {
                current = parent.parent
                continue
            }
            if parent.children.allSatisfy({ $0.checkState == .on }) {
                parent.checkState = .on
            } else if parent.children.allSatisfy({ $0.checkState == .off }) {
                parent.checkState = .off
            } else {
                parent.checkState = .mixed
            }
            current = parent.parent
        }
    }

    private func syncSelectedEntryIDs(for share: PanShareSessionModel) {
        share.selectedEntryIDs = Set(pickedEntries(for: share).map(\.id))
    }

    private func collectUnloadedDirIDs(in nodes: [PanTreeNode]) -> [String] {
        var ids: [String] = []
        for node in nodes where node.isDirectory {
            if node.isLoaded || node.isLoading {
                ids.append(contentsOf: collectUnloadedDirIDs(in: node.children))
            } else {
                ids.append(node.id)
            }
        }
        return ids
    }

    /// Puts the entries of each folder read by `listTree` under that folder, level by level.
    /// A folder missing from `dirs` could not be read: it stays unloaded, and opening it reads it.
    private func attachTree(_ dirs: [String: [PanShareEntry]], to nodes: [PanTreeNode]) {
        var unused = dirs
        func walk(_ nodes: [PanTreeNode]) {
            for node in nodes where node.isDirectory {
                if !node.isLoaded, let entries = unused.removeValue(forKey: node.id) {
                    node.children = childNodes(entries, of: node)
                    node.isLoaded = true
                }
                walk(node.children)
            }
        }
        walk(nodes)
    }

    /// Nodes already listed keep what the user ticked; new ones start like their folder.
    private func childNodes(_ entries: [PanShareEntry], of node: PanTreeNode) -> [PanTreeNode] {
        let existing = Dictionary(node.children.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.map { entry in
            existing[entry.id]
                ?? PanTreeNode(entry: entry, depth: node.depth + 1, parent: node, initialState: node.restCheckState)
        }
    }

    private func autoExpandMatchingFolders(in share: PanShareSessionModel) {
        let q = share.trimmedLowerQuery
        guard !q.isEmpty else { return }

        @discardableResult
        func walk(_ nodes: [PanTreeNode], ancestorMatched: Bool) -> Bool {
            var any = false
            for node in nodes {
                let hit = node.lowercaseName.contains(q)
                let childHit = !node.children.isEmpty && walk(node.children, ancestorMatched: ancestorMatched || hit)
                if childHit && !hit && !ancestorMatched && !node.isExpanded {
                    node.isExpanded = true
                    share.autoExpandedNodeIDs.insert(node.id)
                }
                if hit || childHit { any = true }
            }
            return any
        }
        walk(share.rootNodes, ancestorMatched: false)
    }

    private func collapseAutoExpandedNodes(in share: PanShareSessionModel) {
        for id in share.autoExpandedNodeIDs {
            if let node = findNode(in: share.rootNodes, id: id) {
                node.isExpanded = false
            }
        }
        share.autoExpandedNodeIDs.removeAll()
    }

    private func matchingNodes(for share: PanShareSessionModel) -> [PanTreeNode] {
        let q = share.trimmedLowerQuery
        guard !q.isEmpty else { return [] }
        var out: [PanTreeNode] = []
        func walk(_ nodes: [PanTreeNode]) {
            for node in nodes {
                if node.lowercaseName.contains(q) {
                    out.append(node)
                } else if node.isDirectory {
                    walk(node.children)
                }
            }
        }
        walk(share.rootNodes)
        return out
    }

    private func pickedSizesAndUnloadedFolders(in nodes: [PanTreeNode]) -> ([Int64], Int) {
        var sizes: [Int64] = []
        var unloadedFolders = 0
        func walk(_ list: [PanTreeNode]) {
            for node in list {
                if node.checkState == .off { continue }
                if !node.isDirectory {
                    sizes.append(max(0, node.sizeBytes))
                    continue
                }
                if !node.isLoaded {
                    unloadedFolders += 1
                }
                walk(node.children)
            }
        }
        walk(nodes)
        return (sizes, unloadedFolders)
    }

    private func applyListProgress(_ progress: PanListProgress) {
        guard let share = shares.first(where: { !$0.sessionID.isEmpty && $0.sessionID == progress.sessionID }),
              let node = findNode(in: share.rootNodes, id: progress.dirID),
              node.isLoading, !node.isLoaded else { return }

        node.loadNote = progress.total > 0
            ? "读取中 \(progress.loaded)/\(progress.total)"
            : "读取中 \(progress.loaded) 项"

        if node.children.isEmpty && !progress.firstPageEntries.isEmpty {
            node.children = progress.firstPageEntries.map { entry in
                PanTreeNode(entry: entry, depth: node.depth + 1, parent: node, initialState: node.restCheckState)
            }
        }
    }

    private func applyAddProgress(_ progress: PanAddProgress) {
        guard let share = shares.first(where: { $0.sessionID == progress.sessionID }) else { return }
        if share.isAddingTasks {
            share.addProgressNote = "正在读取文件夹：已读 \(progress.folders) 个，找到 \(progress.files) 个文件"
        } else if share.isSearchingTree {
            share.treeSearchNote = "正在扫描文件夹：已读 \(progress.folders) 个…"
        }
    }

    private func defaultPollStatusText(_ status: PanQRPollStatus) -> String {
        switch status {
        case .waiting: return "等待扫码…"
        case .scanned: return "已扫码，请在手机上确认登录"
        case .expired: return "二维码已过期，请点击刷新"
        case .confirmed: return "登录成功"
        case .error: return "登录状态异常，请重试"
        }
    }
}
