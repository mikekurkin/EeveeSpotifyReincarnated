import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// The cover or Canvas blurred and darkened, to fill the TV behind everything. Of Canvas it is a few pictures of its
/// loop that fade into each other.
@available(iOS 16.0, *)
final class KaraokeBackdrop {
    let pictures: [CGImage]
    /// What they take together, in seconds.
    let duration: Double
    /// When Canvas began, by Core Animation's clock, so that they go along with it.
    let began: Double

    private init?(_ pictures: [CGImage], duration: Double = 0, began: Double = 0) {
        // small, as they are blurred, and on the processor, as iOS keeps the graphics chip from apps in the background.
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let blurred = pictures.map { picture -> CIImage in
            let scale = Self.width / CGFloat(picture.width)
            let small = CIImage(cgImage: picture).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return small.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 7])
                .applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.3])
                .cropped(to: small.extent.integral.insetBy(dx: 1, dy: 1))
        }
        // white lyrics have to be read over a white cover too; a dark one keeps more of itself.
        let light = blurred.map { Self.light(of: $0, context) }.max() ?? 0
        let kept = min(0.55, 0.12 / max(light, 0.001))
        self.pictures = blurred.compactMap { picture in
            let dark = picture.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: kept, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: kept, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: kept, w: 0),
            ])
            return context.createCGImage(dark, from: picture.extent)
        }
        self.duration = duration
        self.began = began
        if self.pictures.isEmpty { return nil }
    }

    private static let width: CGFloat = 120

    /// How much light it gives, from 0 to 1.
    private static func light(of picture: CIImage, _ context: CIContext) -> CGFloat {
        let mean = picture.applyingFilter("CIAreaAverage", parameters: ["inputExtent": CIVector(cgRect: picture.extent)])
        var color = [Float](repeating: 0, count: 4)
        context.render(mean, toBitmap: &color, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return CGFloat(0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2])
    }

    static func make(from cover: UIImage, then: @escaping (KaraokeBackdrop?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let made = cover.cgImage.flatMap { KaraokeBackdrop([$0]) }
            DispatchQueue.main.async { then(made) }
        }
    }

    static func make(fromCanvas file: URL, began: Double, then: @escaping (KaraokeBackdrop?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let asset = AVURLAsset(url: file), duration = asset.duration.seconds
            guard duration > 0, duration.isFinite else { return DispatchQueue.main.async { then(nil) } }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: width * 2, height: 0)
            // else it gives the nearest key frame, and a Canvas can have a single one.
            let near = CMTime(value: 1, timescale: 10)
            generator.requestedTimeToleranceBefore = near
            generator.requestedTimeToleranceAfter = near
            let count = min(16, max(1, Int(duration * 2)))
            let times = (0..<count).map { CMTime(seconds: duration * Double($0) / Double(count), preferredTimescale: 600) }
            var pictures: [(at: CMTime, picture: CGImage)] = [], left = count
            // one after another, and holding on to the generator until the last.
            generator.generateCGImagesAsynchronously(forTimes: times.map(NSValue.init)) { at, picture, _, _, _ in
                if let picture { pictures.append((at, picture)) }
                left -= 1
                guard left == 0 else { return }
                _ = generator
                let made = KaraokeBackdrop(pictures.sorted { $0.at < $1.at }.map(\.picture), duration: duration, began: began)
                DispatchQueue.main.async { then(made) }
            }
        }
    }
}

/// Core Animation moves it by itself, without it being drawn again.
@available(iOS 16.0, *)
struct KaraokeBackdropView: UIViewRepresentable {
    let backdrop: KaraokeBackdrop?

    func makeUIView(context: Context) -> Backdrop { Backdrop() }
    func updateUIView(_ view: Backdrop, context: Context) { view.backdrop = backdrop }

    final class Backdrop: UIView {
        var backdrop: KaraokeBackdrop? {
            didSet { if backdrop !== oldValue { change() } }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            clipsToBounds = true
            backgroundColor = UIColor(red: 0.03, green: 0.07, blue: 0.12, alpha: 1)
        }

        required init?(coder: NSCoder) { nil }

        private func change() {
            let old = layer.sublayers ?? []
            let new = CALayer()
            new.frame = bounds
            new.contentsGravity = .resizeAspectFill
            if let backdrop {
                new.contents = backdrop.pictures.first
                if backdrop.pictures.count > 1 {
                    let turn = CAKeyframeAnimation(keyPath: "contents")
                    turn.values = backdrop.pictures + backdrop.pictures.prefix(1)
                    turn.duration = backdrop.duration
                    turn.beginTime = backdrop.began
                    turn.repeatCount = .infinity
                    turn.isRemovedOnCompletion = false
                    new.add(turn, forKey: "turn")
                }
            } else {
                new.backgroundColor = backgroundColor?.cgColor
            }
            CATransaction.begin()
            CATransaction.setCompletionBlock { old.forEach { $0.removeFromSuperlayer() } }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = 1.2
            new.add(fade, forKey: "fade")
            layer.addSublayer(new)
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
}
