import AppKit
import CoreGraphics

@MainActor
final class KeepAwakeNoticeController {
    private var panel: KeepAwakeNoticePanel?
    private var lastNoticedSessionID: String?
    private var pendingMessage: String?
    private var pendingTitle = String(localized: "Keep Awake stopped")
    private var onStop: (() -> Void)?
    private var suspended = false
    private var screenLocked = false
    private var sessionInactive = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObservers: [NSObjectProtocol] = []

    init() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.sessionInactive = true
                self?.deferVisibleNotice()
            }
        })
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.sessionInactive = false
                self?.presentPendingNotice()
            }
        })
        // These system notifications cover screen locking without asking for
        // notification permission or polling the foreground application.
        let distributed = DistributedNotificationCenter.default()
        screenObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.screenLocked = true
                self?.deferVisibleNotice()
            }
        })
        screenObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.screenLocked = false
                self?.presentPendingNotice()
            }
        })
    }

    /// `onStop` adds a button that ends the session the notice is about.
    func show(sessionID: String, message: String, title: String = String(localized: "Keep Awake stopped"),
              onStop: (() -> Void)? = nil) {
        guard lastNoticedSessionID != sessionID else { return }
        lastNoticedSessionID = sessionID
        panel?.close()
        panel = nil
        suspended = false
        pendingMessage = message
        pendingTitle = title
        self.onStop = onStop
        presentPendingNotice()
    }

    func dismiss() {
        pendingMessage = nil
        suspended = false
        panel?.close()
        panel = nil
    }

    @objc private func stopSession() {
        let onStop = onStop
        dismiss()
        onStop?()
    }

    private func deferVisibleNotice() {
        // Keep the same notice for unlock; never create another notice for
        // the same stopped session. A manually closed panel stays closed.
        if panel?.isVisible == true {
            suspended = true
            panel?.orderOut(nil)
        }
    }

    private func presentPendingNotice() {
        guard !screenLocked, !sessionInactive,
            let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            session[kCGSessionOnConsoleKey as String] as? Bool == true else { return }
        if let panel, suspended {
            suspended = false
            panel.orderFrontRegardless()
            return
        }
        guard let message = pendingMessage else { return }
        let panel = KeepAwakeNoticePanel(
            contentRect: NSRect(x: 0, y: 0, width: 410, height: 100),
            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered, defer: false)
        panel.title = "Battistics"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .utilityWindow
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // Only closing works here.
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let title = NSTextField(labelWithString: pendingTitle)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: message)
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 0
        detail.preferredMaxLayoutWidth = 366
        let stack = NSStackView(views: [title, detail])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for label in [title, detail] { label.widthAnchor.constraint(equalToConstant: 366).isActive = true }
        if onStop != nil {
            stack.addArrangedSubview(NSButton(title: String(localized: "Stop Keep Awake"),
                                              target: self, action: #selector(stopSession)))
            stack.setCustomSpacing(16, after: detail)
        }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 24, y: visible.maxY - 24))
        }
        self.panel = panel
        pendingMessage = nil
        panel.orderFrontRegardless()
        // The panel never takes focus, so VoiceOver would not notice it.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(pendingTitle). \(message)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}
