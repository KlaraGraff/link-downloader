import CoreKit
import PhotosUI
import SwiftUI
import UIKit
import VisionKit

/// Native QR scanner sheet using `VisionKit.DataScannerViewController` + `PhotosPicker` + `Vision` (PLAN.md §10 / M11 / WO-07).
struct QRScannerView: View {
    @Environment(AppRouter.self) private var router
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel: QRScannerViewModel?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isScannerActive: Bool = true
    @State private var scanSuccessTrigger = 0

    var body: some View {
        NavigationStack {
            Group {
                if let vm = viewModel {
                    scannerContent(vm: vm)
                } else {
                    ProgressView("正在准备扫码…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("扫二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sensoryFeedback(.success, trigger: scanSuccessTrigger)
            .task {
                if viewModel == nil {
                    let vm = QRScannerViewModel(parseService: env.core.parseService)
                    vm.refreshCameraAvailability()
                    viewModel = vm
                }
            }
            .onDisappear {
                isScannerActive = false
            }
        }
    }

    @ViewBuilder
    private func scannerContent(vm: QRScannerViewModel) -> some View {
        VStack(spacing: 0) {
            ZStack {
                if vm.isCameraAvailable {
                    DataScannerRepresentable(
                        isScanning: $isScannerActive,
                        onCodeDetected: { payload in
                            isScannerActive = false
                            Task {
                                if let link = await vm.processScannedPayload(payload) {
                                    deliverLinkAndDismiss(link)
                                } else {
                                    // Resume live scanning if the QR was not a link and user dismisses banner later.
                                    isScannerActive = false
                                }
                            }
                        },
                        onUnavailable: {
                            vm.refreshCameraAvailability()
                        }
                    )
                    .ignoresSafeArea(edges: .horizontal)

                    scannerOverlayFrame
                } else {
                    cameraFallbackView(vm: vm)
                }

                if vm.isScanningPhoto {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text("正在离线识别二维码…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomPanel(vm: vm)
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                defer { selectedPhotoItem = nil }
                do {
                    if let data = try await newItem.loadTransferable(type: Data.self) {
                        if let link = await vm.scanPhotoData(data) {
                            deliverLinkAndDismiss(link)
                        }
                    } else {
                        vm.errorMessage = "无法读取所选图片"
                    }
                } catch {
                    vm.errorMessage = "读取相册图片失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private var scannerOverlayFrame: some View {
        VStack {
            Spacer()
            RoundedRectangle(cornerRadius: 20)
                .stroke(palette.brand, lineWidth: 2.5)
                .frame(width: 220, height: 220)
                .background(Color.clear)
                .accessibilityHidden(true)
            Spacer()
            Text("对准视频或网盘分享二维码")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(.bottom, 16)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func cameraFallbackView(vm: QRScannerViewModel) -> some View {
        ContentUnavailableView {
            Label(
                vm.cameraStatus == .permissionDenied ? "未开启相机权限" : "实时相机扫码不可用",
                systemImage: vm.cameraStatus == .permissionDenied ? "camera.fill" : "qrcode.viewfinder"
            )
        } description: {
            Text(vm.cameraStatus.descriptionText)
        } actions: {
            if vm.cameraStatus == .permissionNotDetermined {
                Button("授权使用相机") {
                    Task {
                        await vm.requestCameraPermission()
                        isScannerActive = vm.isCameraAvailable
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
            } else if vm.cameraStatus == .permissionDenied {
                Button("前往系统设置") {
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        openURL(settingsURL)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
    }

    @ViewBuilder
    private func bottomPanel(vm: QRScannerViewModel) -> some View {
        VStack(spacing: 12) {
            if let error = vm.errorMessage, !error.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.error)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(palette.error.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            }

            if let nonLink = vm.detectedNonLinkText, !nonLink.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("识别到文本（非链接）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.warning)
                    Text(nonLink)
                        .font(.footnote)
                        .foregroundStyle(palette.text)
                        .lineLimit(3)
                    HStack(spacing: 10) {
                        Button("复制文本") {
                            UIPasteboard.general.string = nonLink
                            router.showToast("已复制二维码文本")
                        }
                        .buttonStyle(.bordered)

                        Button("仍发送到首页") {
                            deliverLinkAndDismiss(nonLink)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)

                        if vm.isCameraAvailable {
                            Button("继续扫") {
                                vm.detectedNonLinkText = nil
                                isScannerActive = true
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .font(.footnote)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
            }

            PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                Label("从相册选图片识别二维码", systemImage: "photo.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(vm.isScanningPhoto ? palette.textTertiary : palette.onPrimary)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .tint(palette.primary)
            .disabled(vm.isScanningPhoto)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider().overlay(palette.border)
        }
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.errorMessage)
        .animation(Motion.resolve(Motion.cardAppear, reduceMotion: reduceMotion), value: vm.detectedNonLinkText)
    }

    private func deliverLinkAndDismiss(_ text: String) {
        scanSuccessTrigger += 1
        router.pendingInputText = text
        router.navigate(to: .home)
        router.showToast("已识别二维码链接")
        dismiss()
    }
}

// MARK: - VisionKit DataScannerViewController Wrapper

private struct DataScannerRepresentable: UIViewControllerRepresentable {
    @Binding var isScanning: Bool
    let onCodeDetected: (String) -> Void
    let onUnavailable: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeDetected: onCodeDetected, onUnavailable: onUnavailable)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        if isScanning {
            context.coordinator.resetDetectionLock()
            if !uiViewController.isScanning {
                do {
                    try uiViewController.startScanning()
                } catch {
                    onUnavailable()
                }
            }
        } else if uiViewController.isScanning {
            uiViewController.stopScanning()
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        if uiViewController.isScanning {
            uiViewController.stopScanning()
        }
        uiViewController.delegate = nil
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onCodeDetected: (String) -> Void
        private let onUnavailable: () -> Void
        private var didEmitCurrentSession = false

        init(onCodeDetected: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
            self.onCodeDetected = onCodeDetected
            self.onUnavailable = onUnavailable
        }

        func resetDetectionLock() {
            didEmitCurrentSession = false
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            emitFirstQRCode(from: addedItems, scanner: dataScanner)
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didTapOn item: RecognizedItem
        ) {
            emitFirstQRCode(from: [item], scanner: dataScanner)
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            onUnavailable()
        }

        private func emitFirstQRCode(from items: [RecognizedItem], scanner: DataScannerViewController) {
            guard !didEmitCurrentSession else { return }
            for item in items {
                if case .barcode(let barcode) = item,
                   let payload = barcode.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !payload.isEmpty {
                    didEmitCurrentSession = true
                    scanner.stopScanning()
                    onCodeDetected(payload)
                    return
                }
            }
        }
    }
}

#Preview {
    QRScannerView()
        .environment(AppRouter())
        .environment(AppEnvironment.preview)
}
