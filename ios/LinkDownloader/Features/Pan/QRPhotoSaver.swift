import Photos
import UIKit

enum QRPhotoSaveError: Error, Equatable, LocalizedError {
    case invalidImage
    case permissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "二维码尚未生成"
        case .permissionDenied:
            return "未获得相册写入权限，可直接截屏后扫码"
        case .saveFailed(let message):
            return "保存二维码失败（\(message)），可直接截屏后扫码"
        }
    }
}

/// Saves QR code data-URI images into the system Photos library using add-only permission.
enum QRPhotoSaver {
    static func saveDataURI(
        _ dataURI: String,
        requestAuthorization: @escaping @Sendable () async -> PHAuthorizationStatus = {
            await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        },
        performSave: @escaping @Sendable (UIImage) async throws -> Void = { image in
            try await Task.detached(priority: .userInitiated) {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
            }.value
        }
    ) async -> Result<Void, QRPhotoSaveError> {
        guard let image = DataURIImageDecoder.decode(dataURI) else {
            return .failure(.invalidImage)
        }
        let status = await requestAuthorization()
        guard status == .authorized || status == .limited else {
            return .failure(.permissionDenied)
        }
        do {
            try await performSave(image)
            return .success(())
        } catch {
            return .failure(.saveFailed(error.localizedDescription))
        }
    }
}
