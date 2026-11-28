import AVFoundation
import SwiftUI
import UIKit

/// Shows the program camera full-screen and the other camera as picture-in-picture.
/// Both preview layers live in one UIView so swapping them is just a frame change.
struct DualPreviewView: UIViewRepresentable {
    let wideLayer: AVCaptureVideoPreviewLayer
    let teleLayer: AVCaptureVideoPreviewLayer
    let program: CameraRole
    /// Set with a single camera: that camera full screen, no picture-in-picture.
    var single: CameraRole? = nil
    let onTapPiP: (CameraRole) -> Void

    func makeUIView(context: Context) -> DualPreviewUIView {
        let view = DualPreviewUIView(wide: wideLayer, tele: teleLayer)
        view.onTapPiP = onTapPiP
        return view
    }

    func updateUIView(_ view: DualPreviewUIView, context: Context) {
        view.onTapPiP = onTapPiP
        view.single = single
        view.program = single ?? program
    }
}

final class DualPreviewUIView: UIView {
    private let wide: AVCaptureVideoPreviewLayer
    private let tele: AVCaptureVideoPreviewLayer
    private let pipBorder = CALayer()
    var onTapPiP: ((CameraRole) -> Void)?

    var program: CameraRole = .tele {
        didSet { if program != oldValue { setNeedsLayout() } }
    }
    var single: CameraRole? {
        didSet { if single != oldValue { setNeedsLayout() } }
    }

    init(wide: AVCaptureVideoPreviewLayer, tele: AVCaptureVideoPreviewLayer) {
        self.wide = wide
        self.tele = tele
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(wide)
        layer.addSublayer(tele)
        pipBorder.borderColor = UIColor.white.withAlphaComponent(0.8).cgColor
        pipBorder.borderWidth = 2
        pipBorder.cornerRadius = 8
        layer.addSublayer(pipBorder)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var pipRole: CameraRole { program.other }

    private var pipFrame: CGRect {
        let width = bounds.width * 0.28
        let height = width * 9 / 16
        return CGRect(x: bounds.maxX - width - 16 - safeAreaInsets.right,
                      y: bounds.maxY - height - 96,
                      width: width, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.2)
        let main = program == .wide ? wide : tele
        let pip = program == .wide ? tele : wide
        main.frame = bounds
        main.cornerRadius = 0
        main.zPosition = 0
        pip.frame = pipFrame
        pip.cornerRadius = 8
        pip.masksToBounds = true
        pip.zPosition = 1
        pipBorder.frame = pipFrame
        pipBorder.zPosition = 2
        pip.isHidden = single != nil
        pipBorder.isHidden = single != nil
        main.isHidden = false
        CATransaction.commit()
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if single == nil, pipFrame.contains(gesture.location(in: self)) {
            onTapPiP?(pipRole)
        }
    }
}
