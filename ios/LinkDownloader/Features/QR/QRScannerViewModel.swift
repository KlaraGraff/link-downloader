import AVFoundation
import CoreImage
import CoreKit
import CoreML
import Foundation
import Observation
import Vision
import VisionKit

/// Camera availability status for graceful degradation on simulators, unsupported devices, or denied permissions.
enum QRCameraStatus: Equatable, Sendable {
    case available
    case permissionNotDetermined
    case permissionDenied
    case unsupportedHardware
    case unavailable

    var descriptionText: String {
        switch self {
        case .available:
            return "将二维码放入取景框即可自动识别"
        case .permissionNotDetermined:
            return "需要相机权限才能实时扫码，也可以直接从相册选图识别"
        case .permissionDenied:
            return "未开启相机权限。可在系统设置中开启，或直接从相册选择二维码图片识别"
        case .unsupportedHardware:
            return "当前设备或模拟器不支持实时相机扫码，请使用下方「从相册选图片」离线识别二维码"
        case .unavailable:
            return "相机扫码暂不可用，请使用下方「从相册选图片」离线识别二维码"
        }
    }
}

/// ViewModel contract for `QRScannerView` (owned and completed by WO-07).
@Observable
@MainActor
final class QRScannerViewModel {
    private let parseService: any ParseService

    var isCameraAvailable: Bool = false
    var lastDetectedPayload: String?
    var extractedLinks: [String] = []
    var isScanningPhoto: Bool = false
    var errorMessage: String?

    // Extended UI state for camera availability, permission prompts, and non-link QR fallback.
    var cameraStatus: QRCameraStatus = .unavailable
    var detectedNonLinkText: String?

    init(parseService: any ParseService = FakeParseService()) {
        self.parseService = parseService
    }

    func refreshCameraAvailability() {
        guard DataScannerViewController.isSupported else {
            cameraStatus = .unsupportedHardware
            isCameraAvailable = false
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if DataScannerViewController.isAvailable {
                cameraStatus = .available
                isCameraAvailable = true
            } else {
                cameraStatus = .unavailable
                isCameraAvailable = false
            }
        case .notDetermined:
            cameraStatus = .permissionNotDetermined
            isCameraAvailable = false
        case .denied, .restricted:
            cameraStatus = .permissionDenied
            isCameraAvailable = false
        @unknown default:
            cameraStatus = .unavailable
            isCameraAvailable = false
        }
    }

    func requestCameraPermission() async {
        guard DataScannerViewController.isSupported else {
            refreshCameraAvailability()
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        if granted {
            refreshCameraAvailability()
        } else {
            cameraStatus = .permissionDenied
            isCameraAvailable = false
        }
    }

    func handleDetectedPayload(_ rawText: String) async -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lastDetectedPayload = trimmed
        errorMessage = nil
        detectedNonLinkText = nil

        let unwrapped = await parseService.unwrapLinks(in: trimmed)
        let urls = await parseService.extractURLs(from: unwrapped)
        extractedLinks = urls

        if let firstURL = urls.first {
            return firstURL
        }
        if Self.isRecognizedLinkText(unwrapped) {
            return unwrapped
        }
        return unwrapped
    }

    /// Evaluates a scanned payload and returns a routeable link if it looks like a URL / magnet / share link,
    /// otherwise stores `detectedNonLinkText` so the user can copy or send it manually.
    func processScannedPayload(_ rawText: String) async -> String? {
        guard let resolved = await handleDetectedPayload(rawText) else {
            errorMessage = "二维码内容为空"
            return nil
        }
        if !extractedLinks.isEmpty || Self.isRecognizedLinkText(resolved) {
            detectedNonLinkText = nil
            return resolved
        }
        detectedNonLinkText = resolved
        return nil
    }

    /// Offline QR decoding for album photos via `Vision.VNDetectBarcodesRequest` on a background thread.
    func scanPhotoData(_ imageData: Data) async -> String? {
        isScanningPhoto = true
        errorMessage = nil
        detectedNonLinkText = nil
        defer { isScanningPhoto = false }

        let decodeResult: Result<[String], Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try Self.detectQRCodes(in: imageData))
            } catch {
                return .failure(error)
            }
        }.value

        switch decodeResult {
        case .failure(let error):
            errorMessage = "识别图片失败：\(error.localizedDescription)"
            return nil
        case .success(let payloads):
            guard !payloads.isEmpty else {
                errorMessage = "图片里没有找到二维码。微信小程序码（圆形）暂不支持；二维码太小或模糊时可裁切后重试。"
                return nil
            }
            // Prefer the first payload containing a link if multiple QR codes exist in a poster.
            let preferred = payloads.first(where: { Self.isRecognizedLinkText($0) }) ?? payloads[0]
            return await processScannedPayload(preferred)
        }
    }

    /// Pure offline QR code detector running off the main thread.
    /// Uses `Vision.VNDetectBarcodesRequest` first, with a CPU-backed `CoreImage.CIDetector` fallback
    /// for environments where Vision cannot create a GPU inference context (e.g. headless Simulator).
    nonisolated static func detectQRCodes(in imageData: Data) throws -> [String] {
        var visionError: Error?
        do {
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            #if targetEnvironment(simulator)
            if let cpuDevice = MLComputeDevice.allComputeDevices.first(where: {
                if case .cpu = $0 { return true }
                return false
            }) {
                request.setComputeDevice(cpuDevice, for: .main)
            }
            #endif
            let handler = VNImageRequestHandler(data: imageData, options: [:])
            try handler.perform([request])

            let payloads = deduplicatedPayloads(
                (request.results ?? []).compactMap(\.payloadStringValue)
            )
            if !payloads.isEmpty {
                return payloads
            }
        } catch {
            visionError = error
        }

        // Software CoreImage fallback: works reliably when Vision GPU/ANE inference context is unavailable.
        if let ciImage = CIImage(data: imageData) {
            let softwareContext = CIContext(options: [.useSoftwareRenderer: true])
            if let detector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: softwareContext,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
            ) {
                let features = detector.features(in: ciImage).compactMap { $0 as? CIQRCodeFeature }
                let payloads = deduplicatedPayloads(features.compactMap(\.messageString))
                if !payloads.isEmpty {
                    return payloads
                }
            }
            // Valid image decoded with zero QR codes present (not an error even if Vision lacked GPU context).
            return []
        }

        if let visionError {
            throw visionError
        }
        return []
    }

    private nonisolated static func deduplicatedPayloads(_ rawPayloads: [String]) -> [String] {
        var seen: Set<String> = []
        var results: [String] = []
        for raw in rawPayloads {
            let payload = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty, seen.insert(payload).inserted else { continue }
            results.append(payload)
        }
        return results
    }

    /// Checks whether a decoded QR payload contains a web URL, magnet link, thunder link, or Bilibili BV ID.
    nonisolated static func isRecognizedLinkText(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("http://") || lower.contains("https://")
            || lower.contains("magnet:?") || lower.contains("thunder://")
            || lower.contains("tg://") {
            return true
        }
        return text.range(of: #"\bBV[0-9A-Za-z]{10}\b"#, options: .regularExpression) != nil
    }
}
