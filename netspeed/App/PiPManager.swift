import AVKit
import UIKit

/// Picture-in-Picture floating window (VideoCall content source, same
/// approach as GlobalRefresh-PiP): keeps the process alive in the
/// background and shows the current speed in a small overlay window.
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    static let shared = PiPManager()

    private var controller: AVPictureInPictureController?
    private var contentController: AVPictureInPictureVideoCallViewController?
    weak var sourceView: UIView?

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func start() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let sourceView else { return }
        if controller == nil {
            let content = AVPictureInPictureVideoCallViewController()
            content.preferredContentSize = CGSize(width: 100, height: 0.1)
            content.view.backgroundColor = .clear
            content.view.isOpaque = false

            contentController = content

            let source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: content
            )
            controller = AVPictureInPictureController(contentSource: source)
            controller?.delegate = self
            controller?.requiresLinearPlayback = true
            // Hide PiP controls via the private controlsStyle (same trick
            // GlobalRefresh-PiP uses); harmless if unsupported.
            let styleSelector = NSSelectorFromString("setControlsStyle:")
            if let controller, controller.responds(to: styleSelector),
               let method = class_getInstanceMethod(type(of: controller), styleSelector) {
                typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(method_getImplementation(method), to: Setter.self)(controller, styleSelector, 2)
            }
            if #available(iOS 14.2, *) {
                controller?.canStartPictureInPictureAutomaticallyFromInline = true
            }
        }
        controller?.startPictureInPicture()
    }

    func stop() {
        controller?.stopPictureInPicture()
    }

    func update(down: String, up: String) {
        // Window is hidden (0.1pt) and only used for keep-alive.
    }
}
