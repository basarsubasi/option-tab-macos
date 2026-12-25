import AppKit

/// The horizontal icon strip panel that appears when the shortcut is pressed.
@MainActor
final class SwitcherPanel: NSPanel, SwitcherPresenting {
    private var windows: [WindowItem] = []
    private var selectedIndex = 0
    private var iconViews: [NSImageView] = []
    private var wrapperViews: [HoverWrapperView] = []
    private let badgeReader: any BadgeReading
    private var badgeRefresh: Task<Void, Never>?
    private var badges: [CGWindowID: NotificationBadge] = [:]
    private let mainStackView = NSStackView()
    private let gridStackView = NSStackView() // Vertical stack for rows
    private let appNameLabel = NSTextField(labelWithString: "")
    private let windowTitleLabel = NSTextField(labelWithString: "")
    
    private let closer = WindowCloser()
    var onSelectWindow: ((WindowItem) -> Void)?
    
    private let maxColumns = 8

    // Highlight configuration
    private let iconSize: CGFloat = 64
    private let iconPadding: CGFloat = 16
    private let highlightBorderWidth: CGFloat = 4
    private let highlightColor: NSColor = .controlAccentColor
    private let panelPadding: CGFloat = 48

    init(badgeReader: any BadgeReading = DockBadgeReader()) {
        self.badgeReader = badgeReader
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        setupStackView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Public

    func show(with windows: [WindowItem], selectedIndex: Int) {
        // Re-apply colors to ensure they adapt to theme changes if layer-backed
        appNameLabel.textColor = .labelColor
        windowTitleLabel.textColor = .secondaryLabelColor

        closer.invalidatePresentation()
        badgeRefresh?.cancel()
        badges = [:]
        self.windows = windows
        self.selectedIndex = selectedIndex

        rebuildIconViews()

        guard !windows.isEmpty else {
            // Show empty state
            appNameLabel.stringValue = "No windows"
            windowTitleLabel.stringValue = ""
            gridStackView.subviews.forEach { $0.removeFromSuperview() }
            return
        }

        updateHighlight()

        // Position centered on screen
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            
            let columns = min(windows.count, maxColumns)
            let rows = Int(ceil(Double(windows.count) / Double(maxColumns)))
            
            let gridWidth = CGFloat(columns) * iconSize + CGFloat(max(0, columns - 1)) * iconPadding
            let gridHeight = CGFloat(rows) * iconSize + CGFloat(max(0, rows - 1)) * iconPadding
            
            let panelWidth = max(300, gridWidth + panelPadding * 2)
            let panelHeight = gridHeight + panelPadding * 2 + 56 // Extra space for two labels
            
            let x = frame.midX - panelWidth / 2
            let y = frame.midY - panelHeight / 2
            setFrame(NSRect(x: x, y: y, width: panelWidth, height: panelHeight), display: true)
        }

        orderFrontRegardless()
        syncCloseButtons()
        // Badge queries must never delay the initial highlight or a quick switch.
        badgeRefresh = Task { [weak self, badgeReader] in
            while !Task.isCancelled, let items = self?.windows, !items.isEmpty {
                let latest = await badgeReader.badges(for: items)
                guard !Task.isCancelled else { return }
                self?.updateBadges(latest)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func updateBadges(_ latest: [CGWindowID: NotificationBadge]) {
        guard badges != latest else { return }
        badges = latest
        for wrapper in wrapperViews {
            wrapper.setBadge(latest[wrapper.windowItem.id])
        }
    }

    /// Hide the panel.
    func hide() {
        closer.invalidatePresentation()
        badgeRefresh?.cancel()
        badgeRefresh = nil
        orderOut(nil)
        badges = [:]
        windows = []
        wrapperViews = []
        iconViews = []
        selectedIndex = 0
    }

    /// Remove a window from the switcher dynamically.
    private func removeWindow(matching target: WindowIdentity) {
        if let index = windows.firstIndex(where: { $0.identity == target }) {
            windows.remove(at: index)
            // Keyboard selection may have moved while the app handled the click.
            if index < selectedIndex {
                selectedIndex -= 1
            } else if selectedIndex >= windows.count {
                selectedIndex = max(0, windows.count - 1)
            }
            if windows.isEmpty {
                hide()
            } else {
                rebuildIconViews()
                updateHighlight()
                // Update size without losing center
                if let screen = NSScreen.main {
                    let frame = screen.visibleFrame
                    let columns = min(windows.count, maxColumns)
                    let rows = Int(ceil(Double(windows.count) / Double(maxColumns)))
                    
                    let gridWidth = CGFloat(columns) * iconSize + CGFloat(max(0, columns - 1)) * iconPadding
                    let gridHeight = CGFloat(rows) * iconSize + CGFloat(max(0, rows - 1)) * iconPadding
                    
                    let panelWidth = max(300, gridWidth + panelPadding * 2)
                    let panelHeight = gridHeight + panelPadding * 2 + 56
                    
                    let x = frame.midX - panelWidth / 2
                    let y = frame.midY - panelHeight / 2
                    setFrame(NSRect(x: x, y: y, width: panelWidth, height: panelHeight), display: true)
                }
                syncCloseButtons()
            }
        }
    }

    /// A new icon may be under a stationary pointer without an enter event.
    /// Refresh button visibility only, preserving the keyboard selection.
    private func syncCloseButtons() {
        contentView?.layoutSubtreeIfNeeded()
        let pointer = mouseLocationOutsideOfEventStream
        for wrapper in wrapperViews {
            wrapper.syncCloseButton(at: wrapper.convert(pointer, from: nil))
        }
    }

    /// Cycle the selection to the next window.
    func cycleNext() {
        guard !windows.isEmpty else { return }
        selectedIndex = (selectedIndex + 1) % windows.count
        updateHighlight()
    }

    /// Cycle the selection to the previous window.
    func cyclePrevious() {
        guard !windows.isEmpty else { return }
        selectedIndex = (selectedIndex - 1 + windows.count) % windows.count
        updateHighlight()
    }

    /// Get the currently selected window.
    var selectedWindow: WindowItem? {
        guard !windows.isEmpty && selectedIndex < windows.count else { return nil }
        return windows[selectedIndex]
    }

    // MARK: - Private

    private func setupStackView() {
        mainStackView.orientation = .vertical
        mainStackView.alignment = .centerX
        mainStackView.spacing = 8
        mainStackView.edgeInsets = NSEdgeInsets(
            top: panelPadding,
            left: panelPadding,
            bottom: panelPadding,
            right: panelPadding
        )

        gridStackView.orientation = .vertical
        gridStackView.alignment = .centerX
        gridStackView.spacing = iconPadding

        appNameLabel.textColor = .labelColor
        appNameLabel.font = .systemFont(ofSize: 16, weight: .bold)
        appNameLabel.alignment = .center
        appNameLabel.lineBreakMode = .byTruncatingTail
        appNameLabel.maximumNumberOfLines = 1
        appNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        windowTitleLabel.textColor = .secondaryLabelColor.withAlphaComponent(0.85)
        windowTitleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        windowTitleLabel.alignment = .center
        windowTitleLabel.lineBreakMode = .byTruncatingTail
        windowTitleLabel.maximumNumberOfLines = 1
        windowTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        mainStackView.addArrangedSubview(gridStackView)
        mainStackView.setCustomSpacing(12, after: gridStackView)
        mainStackView.addArrangedSubview(appNameLabel)
        mainStackView.setCustomSpacing(2, after: appNameLabel)
        mainStackView.addArrangedSubview(windowTitleLabel)

        // Container with rounded blurred background (NSVisualEffectView handles themes automatically)
        let containerView = NSVisualEffectView()
        containerView.material = .popover
        containerView.blendingMode = .behindWindow
        containerView.state = .active
        containerView.wantsLayer = true
        containerView.layer?.cornerRadius = 18
        containerView.layer?.masksToBounds = true

        containerView.addSubview(mainStackView)

        // Layout mainStackView to fill container
        mainStackView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            mainStackView.topAnchor.constraint(equalTo: containerView.topAnchor),
            mainStackView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            mainStackView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            mainStackView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
        ])

        self.contentView = containerView
    }

    private func rebuildIconViews() {
        gridStackView.subviews.forEach { $0.removeFromSuperview() }
        iconViews = []
        wrapperViews = []
        
        var currentHorizontalStack: NSStackView? = nil

        for window in windows {
            let icon = window.appIcon ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: "Unknown app")!
            let resizedIcon = resizeIcon(icon, to: NSSize(width: iconSize, height: iconSize))

            let imageView = NSImageView()
            imageView.image = resizedIcon
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.wantsLayer = true
            imageView.layer?.cornerRadius = (iconSize + highlightBorderWidth * 2) / 2 * 0.2
            imageView.layer?.masksToBounds = true

            imageView.translatesAutoresizingMaskIntoConstraints = false

            // Wrapper for highlight border
            let wrapper = HoverWrapperView()
            wrapper.windowItem = window
            wrapper.onClose = { [weak self] item in
                self?.closer.close(item) { [weak self] accepted in
                    // A save dialog can still cancel the close. The next scan checks liveness.
                    if accepted { self?.removeWindow(matching: item.identity) }
                }
            }
            wrapper.onClick = { [weak self] item in
                self?.onSelectWindow?(item)
            }
            wrapper.onHover = { [weak self] item in
                guard let self = self else { return }
                if let index = self.windows.firstIndex(where: { $0.id == item.id }) {
                    if self.selectedIndex != index {
                        self.selectedIndex = index
                        self.updateHighlight()
                    }
                }
            }
            wrapper.wantsLayer = true
            wrapper.layer?.cornerRadius = 12
            wrapper.layer?.masksToBounds = false
            wrapper.translatesAutoresizingMaskIntoConstraints = false

            wrapper.addSubview(imageView)
            NSLayoutConstraint.activate([
                wrapper.widthAnchor.constraint(equalToConstant: iconSize + highlightBorderWidth * 2),
                wrapper.heightAnchor.constraint(equalToConstant: iconSize + highlightBorderWidth * 2),
                imageView.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
                imageView.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
                imageView.widthAnchor.constraint(equalToConstant: iconSize),
                imageView.heightAnchor.constraint(equalToConstant: iconSize),
            ])

            let closeBtn = wrapper.closeButton
            closeBtn.target = wrapper
            closeBtn.action = #selector(HoverWrapperView.closeClicked)
            wrapper.addSubview(closeBtn)

            let centerInset = IconBadgeStyle.inset + IconBadgeStyle.diameter / 2
            NSLayoutConstraint.activate([
                closeBtn.centerYAnchor.constraint(equalTo: wrapper.topAnchor, constant: centerInset),
                closeBtn.centerXAnchor.constraint(equalTo: wrapper.leftAnchor, constant: centerInset),
                closeBtn.widthAnchor.constraint(equalToConstant: 20),
                closeBtn.heightAnchor.constraint(equalToConstant: 20)
            ])

            wrapper.setBadge(badges[window.id])

            // Minimized indicator: dim the icon
            if window.isMinimized {
               imageView.contentTintColor = .secondaryLabelColor
            }
            
            wrapperViews.append(wrapper)
            iconViews.append(imageView)
            
            if iconViews.count % maxColumns == 1 || maxColumns == 1 {
                currentHorizontalStack = NSStackView()
                currentHorizontalStack?.orientation = .horizontal
                currentHorizontalStack?.alignment = .centerY
                currentHorizontalStack?.spacing = iconPadding
                gridStackView.addArrangedSubview(currentHorizontalStack!)
            }
            currentHorizontalStack?.addArrangedSubview(wrapper)
        }
    }

    private func updateHighlight() {
        for (index, wrapper) in wrapperViews.enumerated() {
            guard index < iconViews.count else { break }

            if index == selectedIndex {
                wrapper.layer?.borderColor = highlightColor.cgColor
                wrapper.layer?.borderWidth = highlightBorderWidth
                wrapper.layer?.backgroundColor = highlightColor.withAlphaComponent(0.1).cgColor
            } else {
                wrapper.layer?.borderColor = NSColor.separatorColor.cgColor
                wrapper.layer?.borderWidth = 1
                wrapper.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
        
        if let selected = selectedWindow {
            appNameLabel.stringValue = selected.appName
            windowTitleLabel.stringValue = selected.title
            windowTitleLabel.isHidden = selected.title.isEmpty
        } else {
            appNameLabel.stringValue = ""
            windowTitleLabel.stringValue = ""
            windowTitleLabel.isHidden = true
        }
    }

    private func resizeIcon(_ icon: NSImage, to size: NSSize) -> NSImage {
        let resized = NSImage(size: size)
        resized.lockFocus()
        icon.draw(
            in: NSRect(origin: .zero, size: size),
            from: NSRect(origin: .zero, size: icon.size),
            operation: .copy,
            fraction: 1.0
        )
        resized.unlockFocus()
        return resized
    }
}

final class HoverWrapperView: NSView {
    // Keep visibility and click handling in sync. During an opacity animation
    // AppKit hit-tests the final alpha while the button can still be invisible.
    let closeButton: WindowCloseButton = {
        let button = WindowCloseButton(frame: .zero)
        button.isHidden = true
        return button
    }()
    var windowItem: WindowItem!
    var onClose: ((WindowItem) -> Void)?
    var onClick: ((WindowItem) -> Void)?
    var onHover: ((WindowItem) -> Void)?

    private var badgeView: NotificationBadgeView?

    func setBadge(_ badge: NotificationBadge?) {
        guard badgeView?.badge != badge else { return }
        badgeView?.removeFromSuperview()
        badgeView = nil
        guard let badge else { return }

        let view = NotificationBadgeView(badge)
        badgeView = view
        addSubview(view)
        // Center a smaller activity dot in the same space as a count.
        let inset = IconBadgeStyle.inset + (IconBadgeStyle.diameter - view.intrinsicContentSize.height) / 2
        NSLayoutConstraint.activate([
            view.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            view.rightAnchor.constraint(equalTo: rightAnchor, constant: -inset)
        ])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    func syncCloseButton(at localPoint: NSPoint) {
        closeButton.isHidden = !isMousePoint(localPoint, in: bounds)
    }

    override func mouseEntered(with event: NSEvent) {
        closeButton.isHidden = false
    }

    override func mouseMoved(with event: NSEvent) {
        closeButton.isHidden = false
        onHover?(windowItem)
    }

    override func mouseExited(with event: NSEvent) {
        closeButton.isHidden = true
    }
    
    override func mouseDown(with event: NSEvent) {
        onClick?(windowItem)
    }
    
    @objc func closeClicked() {
        onClose?(windowItem)
    }
}