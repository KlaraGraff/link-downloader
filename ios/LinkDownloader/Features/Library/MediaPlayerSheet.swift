import AVKit
import Photos
import SwiftUI
import UIKit

/// Target opened in `MediaPlayerSheet` (Photos asset via AVKit `VideoPlayer`, or fallback local video).
struct MediaPlayerTarget: Identifiable, Equatable {
    enum Source: Equatable {
        case photoLibrary(localIdentifier: String)
        case localFile(URL)
    }

    let id = UUID()
    let title: String
    let source: Source
}

/// Native media playback sheet: plays Photos library assets via `AVKit.VideoPlayer` (or image preview for photos).
struct MediaPlayerSheet: View {
    let target: MediaPlayerTarget

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    @State private var player: AVPlayer?
    @State private var photoImage: UIImage?
    @State private var isLoading: Bool = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                } else if let photoImage {
                    Image(uiImage: photoImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("正在加载媒体…")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                } else {
                    ContentUnavailableView {
                        Label("无法打开媒体", systemImage: "film.slash")
                    } description: {
                        Text(errorMessage ?? "该相册项目可能已被删除，或尚未授予相册访问权限。")
                    }
                    .foregroundStyle(.white)
                }
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
            .task(id: target.id) {
                await loadMedia()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }

    private func loadMedia() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        switch target.source {
        case .localFile(let url):
            let avPlayer = AVPlayer(url: url)
            player = avPlayer
            avPlayer.play()

        case .photoLibrary(let localIdentifier):
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if auth == .notDetermined {
                let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                guard granted == .authorized || granted == .limited else {
                    errorMessage = "需要相册读取权限才能播放保存在相册中的视频。"
                    return
                }
            } else if auth == .denied || auth == .restricted {
                errorMessage = "尚未开启相册读取权限，请在系统设置中允许访问「照片」。"
                return
            }

            let asset: PHAsset? = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
            }.value
            guard let asset else {
                errorMessage = "在系统相册中找不到该项目（可能已被删除）。"
                return
            }

            if asset.mediaType == .video {
                let item = await requestPlayerItem(for: asset)
                if let item {
                    let avPlayer = AVPlayer(playerItem: item)
                    player = avPlayer
                    avPlayer.play()
                } else {
                    errorMessage = "无法从相册加载视频流（可能正在从 iCloud 同步）。"
                }
            } else {
                let image = await requestImage(for: asset)
                if let image {
                    photoImage = image
                } else {
                    errorMessage = "无法从相册读取图片。"
                }
            }
        }
    }

    private func requestPlayerItem(for asset: PHAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
                continuation.resume(returning: playerItem)
            }
        }
    }

    private func requestImage(for asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.isSynchronous = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}
