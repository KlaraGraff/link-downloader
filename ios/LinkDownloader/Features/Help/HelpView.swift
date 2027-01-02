import CoreKit
import SwiftUI

/// Dynamic help screen backed by `HelpService.loadHelpGuide()` (`app/help_guide.py`) with `.searchable` & tour cards (PLAN.md §10 / M11 / WO-07).
struct HelpView: View {
    let showsMenuButton: Bool
    var externalViewModel: HelpViewModel? = nil

    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var localViewModel: HelpViewModel?
    @State private var feedbackTrigger = 0

    private var activeViewModel: HelpViewModel? {
        externalViewModel ?? localViewModel
    }

    var body: some View {
        Group {
            if let vm = activeViewModel {
                helpContent(vm: vm)
            } else {
                ProgressView("正在加载帮助…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("新手帮助")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if showsMenuButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation(Motion.resolve(Motion.drawerSpring, reduceMotion: reduceMotion)) {
                            router.isSidebarOpen = true
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(palette.text)
                    }
                    .accessibilityLabel("打开侧边栏")
                }
            }
        }
        .sensoryFeedback(Motion.Feedback.buttonTap, trigger: feedbackTrigger)
        .task(id: env.isEngineReady) {
            guard activeViewModel == nil, env.isEngineReady else { return }
            let vm = HelpViewModel(helpService: env.core.helpService)
            localViewModel = vm
            await vm.load()
        }
    }

    @ViewBuilder
    private func helpContent(vm: HelpViewModel) -> some View {
        @Bindable var bindableVM = vm

        List {
            if let error = vm.errorMessage, !error.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("加载帮助文档失败：\(error)", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(palette.error)
                        Button("重试") {
                            Task { await vm.load() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            if vm.isLoading && !vm.hasAnyVisibleContent {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取帮助内容…")
                            .font(.subheadline)
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.vertical, 6)
                }
            } else if vm.isSearching && !vm.hasAnyVisibleContent {
                Section {
                    ContentUnavailableView.search(text: vm.searchQuery)
                }
                .listRowBackground(Color.clear)
            } else {
                if !vm.filteredTour.isEmpty {
                    tourSection(vm: vm)
                }

                if !vm.filteredUsage.isEmpty {
                    Section("使用说明（\(vm.filteredUsage.count)）") {
                        ForEach(vm.filteredUsage) { entry in
                            helpEntryDisclosure(entry: entry, vm: vm)
                        }
                    }
                }

                if !vm.filteredFAQ.isEmpty {
                    Section("常见问题（\(vm.filteredFAQ.count)）") {
                        ForEach(vm.filteredFAQ) { entry in
                            helpEntryDisclosure(entry: entry, vm: vm)
                        }
                    }
                }

                if !vm.isSearching {
                    Section("非官方 iOS 移植提示") {
                        Text("本分支为非官方 iOS 移植版本（GPL-3.0），遇到 iOS 专属问题请仅在当前 fork 仓库反馈。")
                            .font(.footnote)
                            .foregroundStyle(palette.textTertiary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .searchable(
            text: $bindableVM.searchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索帮助：登录、代理、字幕、保存位置…"
        )
        .refreshable {
            await vm.load()
        }
        .sheet(isPresented: $bindableVM.isTourSheetPresented) {
            HelpTourSheet(viewModel: vm)
                .presentationDetents(RootModalPresentation.presentationDetents(for: RootModalPresentation.helpTourDetents))
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(24)
        }
    }

    // MARK: - Onboarding Tour Cards Section

    @ViewBuilder
    private func tourSection(vm: HelpViewModel) -> some View {
        Section {
            if !vm.isSearching {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        SparkMark(size: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("新手引导")
                                .font(.headline)
                                .foregroundStyle(palette.text)
                            Text("快速了解粘贴解析、网站登录与文件保存位置（共 \(vm.guide.tour.count) 步）")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(vm.guide.tour.enumerated()), id: \.element.id) { index, step in
                                Button {
                                    feedbackTrigger += 1
                                    vm.openTour(at: index)
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("第 \(index + 1) 步")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(palette.accent)
                                        Text(step.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(palette.text)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text(step.body.replacingOccurrences(of: "**", with: ""))
                                            .font(.caption)
                                            .foregroundStyle(palette.textTertiary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .frame(width: 210, alignment: .leading)
                                    .padding(12)
                                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14)
                                            .stroke(palette.border, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(ClaudePressButtonStyle())
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Button {
                        feedbackTrigger += 1
                        vm.openTour(at: 0)
                    } label: {
                        Label("分步查看新手引导", systemImage: "book.pages")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .padding(.vertical, 4)
            } else {
                ForEach(vm.filteredTour) { entry in
                    helpEntryDisclosure(entry: entry, vm: vm)
                }
            }
        } header: {
            Text("快速上手")
        }
    }

    // MARK: - Expandable Help Row

    @ViewBuilder
    private func helpEntryDisclosure(entry: HelpGuideEntry, vm: HelpViewModel) -> some View {
        let binding = Binding<Bool>(
            get: { vm.isExpanded(entry) },
            set: { newValue in
                withAnimation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion)) {
                    vm.setExpanded(newValue, for: entry)
                }
            }
        )

        DisclosureGroup(isExpanded: binding) {
            HelpRichBodyView(text: entry.body)
                .padding(.top, 6)
                .padding(.bottom, 4)
        } label: {
            Text(entry.title)
                .font(.body.weight(vm.isExpanded(entry) ? .semibold : .regular))
                .foregroundStyle(palette.text)
        }
    }
}

// MARK: - Rich Paragraph Renderer (**bold** + bullet paragraphs)

private struct HelpRichBodyView: View {
    private final class CachedParagraphs: NSObject {
        let items: [(isIndented: Bool, attributed: AttributedString)]
        init(items: [(isIndented: Bool, attributed: AttributedString)]) {
            self.items = items
        }
    }

    private static let cache: NSCache<NSString, CachedParagraphs> = {
        let store = NSCache<NSString, CachedParagraphs>()
        store.countLimit = 128
        return store
    }()

    let text: String

    @Environment(\.palette) private var palette

    private var paragraphs: [(isIndented: Bool, attributed: AttributedString)] {
        let key = text as NSString
        if let cached = Self.cache.object(forKey: key) {
            return cached.items
        }
        let parsed = text
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { line -> (isIndented: Bool, attributed: AttributedString) in
                let isIndented = line.hasPrefix("   ")
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return (isIndented, Self.attributedLine(trimmed))
            }
        Self.cache.setObject(CachedParagraphs(items: parsed), forKey: key)
        return parsed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(paragraph.attributed)
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .lineSpacing(3)
                    .padding(.leading, paragraph.isIndented ? 14 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private static func attributedLine(_ line: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: line,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(line.replacingOccurrences(of: "**", with: ""))
    }
}

// MARK: - Interactive Onboarding Tour Sheet

private struct HelpTourSheet: View {
    let viewModel: HelpViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var bindableVM = viewModel
        let steps = viewModel.guide.tour
        let currentIndex = min(max(viewModel.activeTourStepIndex, 0), max(steps.count - 1, 0))
        let isLast = steps.isEmpty || currentIndex >= steps.count - 1

        NavigationStack {
            VStack(spacing: 0) {
                if steps.isEmpty {
                    ContentUnavailableView("暂无新手引导内容", systemImage: "book")
                } else {
                    TabView(selection: $bindableVM.activeTourStepIndex) {
                        ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    HStack(spacing: 8) {
                                        SparkMark(size: 24)
                                        Text("第 \(index + 1) / \(steps.count) 步")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.accent)
                                    }

                                    Text(step.title)
                                        .font(AppTypography.serif(size: 24, weight: .regular, relativeTo: .title2))
                                        .foregroundStyle(palette.text)

                                    HelpRichBodyView(text: step.body)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(20)
                            }
                            .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .always))

                    Divider().overlay(palette.border)

                    HStack {
                        if currentIndex > 0 {
                            Button("上一步") {
                                withAnimation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion)) {
                                    viewModel.activeTourStepIndex = max(0, currentIndex - 1)
                                }
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button("跳过") {
                                dismiss()
                            }
                            .foregroundStyle(palette.textTertiary)
                        }

                        Spacer()

                        Button(isLast ? "开始使用" : "下一步") {
                            if isLast {
                                dismiss()
                            } else {
                                withAnimation(Motion.resolve(Motion.sheetTransition, reduceMotion: reduceMotion)) {
                                    viewModel.activeTourStepIndex = min(steps.count - 1, currentIndex + 1)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("新手引导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        HelpView(showsMenuButton: false)
    }
    .environment(AppRouter())
    .environment(AppEnvironment.preview)
}
