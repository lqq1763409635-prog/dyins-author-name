import AVKit
import UIKit

/// Picture-in-Picture floating window (VideoCall content source, same
/// approach as GlobalRefresh-PiP): keeps the process alive in the
/// background and shows the current speed in a small overlay window.
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    static let shared = PiPManager()

    private var controller: AVPictureInPictureController?
    private var contentController: AVPictureInPictureVideoCallViewController?
    private var label: UILabel?
    weak var sourceView: UIView?

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func start() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let sourceView else { return }
        if controller == nil {
            let content = AVPictureInPictureVideoCallViewController()
            content.preferredContentSize = CGSize(width: 180, height: 64)
            content.view.backgroundColor = UIColor.black.withAlphaComponent(0.85)

            let label = UILabel()
            label.textColor = .white
            label.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
            label.numberOfLines = 2
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            content.view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: content.view.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: content.view.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: content.view.centerYAnchor)
            ])
            self.label = label
            contentController = content

            let source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: content
            )
            controller = AVPictureInPictureController(contentSource: source)
            controller?.delegate = self
            controller?.requiresLinearPlayback = true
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
        label?.text = "↓ \(down)\n↑ \(up)"
    }
}
