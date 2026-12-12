import AppKit
import QuartzCore

@MainActor
final class FeedClock: NSObject {
    private let pump: FeedPump
    private let fallbackQueue = DispatchQueue(label: "com.termos.terminal.feed-clock", qos: .userInitiated)
    private weak var view: NSView?
    private weak var window: NSWindow?
    private var link: CADisplayLink?
    private var timer: DispatchSourceTimer?
    private var stopped = false

    init(pump: FeedPump) {
        self.pump = pump
    }

    func bind(to view: NSView) {
        guard !stopped else { return }
        self.view = view
        if window !== view.window {
            NotificationCenter.default.removeObserver(self)
            link?.invalidate()
            link = nil
            window = view.window
            if let window {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(refresh), name: NSWindow.didChangeScreenNotification, object: window)
                NotificationCenter.default.addObserver(
                    self, selector: #selector(refresh), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
        }
        refresh()
    }

    @objc func refresh() {
        guard !stopped else { return }
        if let view, let window, let screen = window.screen, !view.isHiddenOrHasHiddenAncestor,
           window.occlusionState.contains(.visible) {
            timer?.cancel()
            timer = nil
            if link == nil {
                let link = view.displayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                self.link = link
            }
            let rate = Float(screen.maximumFramesPerSecond)
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: 1, maximum: rate, preferred: rate)
        } else {
            link?.invalidate()
            link = nil
            if timer == nil {
                let timer = DispatchSource.makeTimerSource(queue: fallbackQueue)
                timer.schedule(deadline: .now() + 1 / 60, repeating: 1 / 60, leeway: .milliseconds(2))
                timer.setEventHandler { @Sendable [pump] in pump.scheduleTick() }
                timer.resume()
                self.timer = timer
            }
        }
    }

    @objc private func tick() {
        pump.scheduleTick()
    }

    func stop() {
        stopped = true
        NotificationCenter.default.removeObserver(self)
        link?.invalidate()
        link = nil
        timer?.cancel()
        timer = nil
    }
}
