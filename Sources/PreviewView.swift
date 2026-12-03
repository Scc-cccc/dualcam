import AVFoundation
import SwiftUI
import UIKit

/// 承载两路预览的 SwiftUI 包装视图：
/// 主画面全屏铺满，副画面是右下角带圆角白边的小窗（约 30% 宽）。
/// 注意：多摄模式下预览 Layer 不能直接设置 session，
/// 必须由引擎通过 AVCaptureConnection(inputPort:videoPreviewLayer:) 连接。
struct PreviewView: UIViewRepresentable {
    let engine: MultiCamEngine

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.onTapPiP = { [weak engine] in
            engine?.swapCameras()
        }
        engine.attachPreviewLayers(main: view.mainPreviewLayer, pip: view.pipPreviewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {}
}

final class PreviewContainerView: UIView {
    let mainPreviewLayer = AVCaptureVideoPreviewLayer()
    let pipPreviewLayer = AVCaptureVideoPreviewLayer()
    var onTapPiP: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        mainPreviewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(mainPreviewLayer)

        pipPreviewLayer.videoGravity = .resizeAspectFill
        pipPreviewLayer.cornerRadius = 12
        pipPreviewLayer.borderWidth = 2
        pipPreviewLayer.borderColor = UIColor.white.cgColor
        pipPreviewLayer.masksToBounds = true
        layer.addSublayer(pipPreviewLayer)

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tapGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        mainPreviewLayer.frame = bounds
        // 画中画小窗：宽为屏幕的 30%，按竖屏视频 9:16 的比例取高，固定在右下角。
        let pipWidth = bounds.width * 0.30
        let pipHeight = pipWidth * 16 / 9
        let margin: CGFloat = 12
        pipPreviewLayer.frame = CGRect(x: bounds.width - margin - pipWidth,
                                       y: bounds.height - margin - pipHeight,
                                       width: pipWidth,
                                       height: pipHeight)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        if pipPreviewLayer.frame.contains(point) {
            onTapPiP?()
        }
    }
}
