import UIKit

// MARK: - Rotation

extension WatchViewController {
    override func viewWillTransition(
        to size: CGSize,
        with coordinator:
        UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(
            to: size,
            with: coordinator
        )
        coordinator.animate(
            alongsideTransition: { [weak self] _ in
                guard let self else {
                    return
                }
                // On iPhone landscape *is* fullscreen: the rotation itself
                // drives entering and leaving it.
                syncFullscreenWithRotation(isLandscape: size.width > size.height)
                // While in fullscreen the player view lives directly in the
                // window; keep its frame in sync with the rotating window.
                if fullscreenSnapshot != nil,
                   let window = view.window {
                    videoPlayerView?.frame = window.bounds
                    videoPlayerView?.setNeedsLayout()
                } else {
                    updateLayoutForSize(size)
                }
                view.layoutIfNeeded()
            },
            completion: { [weak self] _ in
                // UIKit's collection bounds settle after the transition; keep
                // this one deliberate final pass even when the requested size
                // matches the size seen during the animation.
                self?.updateLayoutForSize(force: true)
            }
        )
    }
}
