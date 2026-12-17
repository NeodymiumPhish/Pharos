import AppKit

// MARK: - Custom Cell View

/// One row of the schema browser: icon, name, and — trailing on the SAME line
/// — the short caption (row count, column type, partition bound) plus the
/// RANGE/LIST/HASH pill for a partitioned parent.
///
/// Ordinary rows are one line, at the height the user chose in System Settings
/// > Appearance > Sidebar icon size. What the caption cannot spell out — a
/// table's exact row count and its size on disk — is in the row's tooltip and
/// in the Inspector, both of which have the room for it. While an import,
/// export or clone runs on a table, the row expands to two lines to show the
/// job progress directly beneath the table name.
class SchemaTreeCellView: NSTableCellView {

    private let iconView = NSImageView()
    /// In the icon's place on a `.loading` row whose read is running.
    private let spinner = NSProgressIndicator()
    private let primaryLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let secondaryLabel = NSTextField(labelWithString: "")
    /// Second-line job progress label shown directly under `primaryLabel`
    /// while an import, export, or clone is active on the table. Direct subview
    /// (not inside an NSStackView) so NSTableCellView forwards `backgroundStyle`.
    private let jobStatusLabel = NSTextField(labelWithString: "")
    /// Stops the row's import or export (D9). Shown only while a job that
    /// can be stopped runs; it posts `.tableJobStopRequested` with the node.
    private let stopButton = NSButton()
    private weak var node: SchemaTreeNode?
    /// Active while the stop button shows: the caption stops before it.
    private var secondaryTrailingToStop: NSLayoutConstraint!

    /// Active when a partition badge is shown: the caption stops before the badge.
    private var secondaryTrailingToBadge: NSLayoutConstraint!
    /// Active when no badge: the caption extends to the cell's trailing edge.
    private var secondaryTrailingToCell: NSLayoutConstraint!
    /// Active only while the caption has something to say — a zero-text caption
    /// must not reserve its floor width and truncate the name for nothing.
    private var secondaryMinimumWidth: NSLayoutConstraint!

    /// Vertical text-block closing constraints: one-line rows close at
    /// `primaryLabel`, two-line job rows close at `jobStatusLabel`.
    private var primaryClosesBlock: NSLayoutConstraint!
    private var jobClosesBlock: NSLayoutConstraint!
    /// Trailing constraints for the second-line job status label.
    private var jobTrailingToStop: NSLayoutConstraint!
    private var jobTrailingToCell: NSLayoutConstraint!

    /// The caption never gives up more than this. A column's row is the only
    /// place its type appears in the tree, and "timestamp w…" still says more
    /// than an empty trailing gap; the NAME truncates first instead, because a
    /// name is recognisable from its head.
    static let minimumCaptionWidth: CGFloat = 60

    static let jobStatusFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    static let jobLineGap: CGFloat = 2
    static let jobRowExtraHeight: CGFloat = {
        let lineHeight = ceil(jobStatusFont.ascender - jobStatusFont.descender + jobStatusFont.leading)
        return lineHeight + 1 + jobLineGap
    }()

    static func rowHeight(base: CGFloat, hasJob: Bool) -> CGFloat {
        hasJob ? base + jobRowExtraHeight : base
    }

    private static let importGlowAnimationKey = "pharosImportGlowPulse"

    /// Cached so we can re-render the secondary and job status labels when
    /// `backgroundStyle` changes (i.e. row goes from unselected to selected)
    /// without needing the node again.
    private var currentBaseSubtitle: String?
    private var currentJobStatus: String?

    convenience init(identifier: NSUserInterfaceItemIdentifier) {
        self.init()
        self.identifier = identifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        // The row's own text says what is being read.
        spinner.setAccessibilityElement(false)

        primaryLabel.lineBreakMode = .byTruncatingTail
        primaryLabel.maximumNumberOfLines = 1
        primaryLabel.translatesAutoresizingMaskIntoConstraints = false
        primaryLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 250. The caption (249, below) is squeezed to its floor before this
        // one gives up a character.
        primaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Handing the label to NSTableCellView lets the table set its font from
        // the row size style, which is the whole point of a source list: no
        // hard-coded point size here fights the user's sidebar setting.
        textField = primaryLabel

        badgeLabel.font = .systemFont(ofSize: 9, weight: .semibold)
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 3
        badgeLabel.isHidden = true
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)

        secondaryLabel.lineBreakMode = .byTruncatingTail
        secondaryLabel.maximumNumberOfLines = 1
        secondaryLabel.font = .systemFont(ofSize: 11)
        secondaryLabel.textColor = .secondaryLabelColor
        secondaryLabel.alignment = .right
        secondaryLabel.translatesAutoresizingMaskIntoConstraints = false
        secondaryLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        secondaryLabel.setContentCompressionResistancePriority(
            .init(rawValue: NSLayoutConstraint.Priority.defaultLow.rawValue - 1), for: .horizontal)

        jobStatusLabel.lineBreakMode = .byTruncatingTail
        jobStatusLabel.maximumNumberOfLines = 1
        jobStatusLabel.font = Self.jobStatusFont
        jobStatusLabel.alignment = .left
        jobStatusLabel.isHidden = true
        jobStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        jobStatusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        jobStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        jobStatusLabel.wantsLayer = true

        stopButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        stopButton.imageScaling = .scaleProportionallyDown
        stopButton.isBordered = false
        stopButton.bezelStyle = .regularSquare
        stopButton.contentTintColor = .secondaryLabelColor
        stopButton.target = self
        stopButton.action = #selector(stopPressed)
        stopButton.isHidden = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.setAccessibilityIdentifier("schema.row.stopJob")

        addSubview(iconView)
        addSubview(spinner)
        addSubview(primaryLabel)
        addSubview(secondaryLabel)
        addSubview(jobStatusLabel)
        addSubview(badgeLabel)
        addSubview(stopButton)

        let textBlock = NSLayoutGuide()
        addLayoutGuide(textBlock)

        secondaryTrailingToBadge = secondaryLabel.trailingAnchor.constraint(
            equalTo: badgeLabel.leadingAnchor, constant: -6)
        secondaryTrailingToCell = secondaryLabel.trailingAnchor.constraint(
            equalTo: trailingAnchor, constant: -4)
        secondaryTrailingToStop = secondaryLabel.trailingAnchor.constraint(
            equalTo: stopButton.leadingAnchor, constant: -4)
        secondaryMinimumWidth = secondaryLabel.widthAnchor.constraint(
            greaterThanOrEqualToConstant: Self.minimumCaptionWidth)
        // Below required, so an absurdly narrow sidebar collapses the caption
        // rather than breaking the row apart.
        secondaryMinimumWidth.priority = .init(rawValue: 900)

        primaryClosesBlock = primaryLabel.bottomAnchor.constraint(equalTo: textBlock.bottomAnchor)
        jobClosesBlock = jobStatusLabel.bottomAnchor.constraint(equalTo: textBlock.bottomAnchor)
        jobTrailingToStop = jobStatusLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: stopButton.leadingAnchor, constant: -4)
        jobTrailingToCell = jobStatusLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingAnchor, constant: -4)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            spinner.centerXAnchor.constraint(equalTo: iconView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),

            textBlock.centerYAnchor.constraint(equalTo: centerYAnchor),
            textBlock.leadingAnchor.constraint(equalTo: primaryLabel.leadingAnchor),
            textBlock.widthAnchor.constraint(equalToConstant: 0),

            primaryLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            primaryLabel.topAnchor.constraint(equalTo: textBlock.topAnchor),
            primaryClosesBlock,

            secondaryLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: primaryLabel.trailingAnchor, constant: 8),
            secondaryLabel.firstBaselineAnchor.constraint(equalTo: primaryLabel.firstBaselineAnchor),

            jobStatusLabel.leadingAnchor.constraint(equalTo: primaryLabel.leadingAnchor),
            jobStatusLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: Self.jobLineGap),

            badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            badgeLabel.centerYAnchor.constraint(equalTo: primaryLabel.centerYAnchor),

            stopButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stopButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 14),
            stopButton.heightAnchor.constraint(equalToConstant: 14),
        ])
        // Default (no badge, no job) trailing constraints; configure() swaps as needed.
        secondaryTrailingToCell.isActive = true
        jobTrailingToCell.isActive = true
    }

    func configure(node: SchemaTreeNode) {
        iconView.image = node.icon
        showsSpinner = node.isReading
        iconView.isHidden = showsSpinner
        updateSpinner()
        iconView.contentTintColor = node.tintColor
        primaryLabel.stringValue = node.title
        // The exact row count and the size on disk no longer fit on the row;
        // this is where they went.
        toolTip = node.tooltip

        self.node = node
        let stoppable = node.jobCancellable && node.hasRunningJob
        stopButton.isHidden = !stoppable
        if stoppable {
            let title = (node.job ?? .importing).cancelTitle
            stopButton.toolTip = title
            stopButton.setAccessibilityLabel(title)
        }
        if stoppable {
            // The stop button takes the trailing place; a partition pill
            // waits until the job ends.
            badgeLabel.isHidden = true
            secondaryTrailingToBadge.isActive = false
            secondaryTrailingToCell.isActive = false
            secondaryTrailingToStop.isActive = true
            jobTrailingToCell.isActive = false
            jobTrailingToStop.isActive = true
        } else if let badge = node.partitionBadge {
            secondaryTrailingToStop.isActive = false
            badgeLabel.stringValue = " \(badge) "
            badgeLabel.isHidden = false
            secondaryTrailingToCell.isActive = false
            secondaryTrailingToBadge.isActive = true
            jobTrailingToStop.isActive = false
            jobTrailingToCell.isActive = true
            renderBadge()
        } else {
            secondaryTrailingToStop.isActive = false
            badgeLabel.isHidden = true
            secondaryTrailingToBadge.isActive = false
            secondaryTrailingToCell.isActive = true
            jobTrailingToStop.isActive = false
            jobTrailingToCell.isActive = true
        }

        // The " " sentinel that reserved the second line in the old two-line
        // cell means nothing here — a caption with no characters is no caption.
        let sub = node.subtitle
        let hasCaption = !(sub ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        if hasCaption, let sub {
            currentBaseSubtitle = sub
            renderSecondaryText()
            secondaryLabel.isHidden = false
            secondaryMinimumWidth.isActive = true
        } else {
            currentBaseSubtitle = nil
            secondaryLabel.stringValue = ""
            secondaryLabel.isHidden = true
            secondaryMinimumWidth.isActive = false
        }

        currentJobStatus = node.importingSubtitle
        if currentJobStatus != nil {
            jobStatusLabel.isHidden = false
            primaryClosesBlock.isActive = false
            jobClosesBlock.isActive = true
            renderJobStatusText()
        } else {
            jobStatusLabel.stringValue = ""
            jobStatusLabel.isHidden = true
            jobClosesBlock.isActive = false
            primaryClosesBlock.isActive = true
            removeImportGlow()
        }

        if case .loading = node.kind {
            // Secondary, not tertiary: the line says what is being read (or
            // that it failed) and must stay readable beside the spinner.
            primaryLabel.textColor = .secondaryLabelColor
        } else if case .partition(let info) = node.kind,
                  PartitionDisplay.boundSummary(info.partitionBound) == "DEFAULT" {
            primaryLabel.textColor = .secondaryLabelColor
        } else {
            primaryLabel.textColor = .labelColor
        }
    }

    /// The row is a read that is still running.
    private var showsSpinner = false

    /// Animate only while the row is on screen: a reused or removed cell
    /// stops its spinner.
    private func updateSpinner() {
        if showsSpinner && window != nil {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSpinner()
    }

    /// Test seam: the row shows the spinner in place of its icon.
    var isShowingSpinnerForTesting: Bool { showsSpinner && iconView.isHidden }

    @objc private func stopPressed() {
        guard let node else { return }
        NotificationCenter.default.post(name: .tableJobStopRequested, object: node)
    }

    /// Colour the badge as an accent-tinted pill, switching to a light-on-selection
    /// treatment when the row is selected+focused (backgroundStyle == .emphasized).
    private func renderBadge() {
        guard !badgeLabel.isHidden else { return }
        if backgroundStyle == .emphasized {
            badgeLabel.textColor = .alternateSelectedControlTextColor
            badgeLabel.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        } else {
            badgeLabel.textColor = .controlAccentColor
            badgeLabel.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        }
    }

    /// Render the trailing caption using the cached subtitle string and the
    /// cell's current `backgroundStyle`.
    private func renderSecondaryText() {
        guard let base = currentBaseSubtitle else {
            secondaryLabel.stringValue = ""
            return
        }
        secondaryLabel.stringValue = base
        secondaryLabel.textColor = (backgroundStyle == .emphasized)
            ? .alternateSelectedControlTextColor
            : .secondaryLabelColor
    }

    /// Render the second-line job status label in an accent or
    /// selection-contrasting colour with a pulsing tinted shadow.
    private func renderJobStatusText() {
        guard let status = currentJobStatus else {
            jobStatusLabel.stringValue = ""
            removeImportGlow()
            return
        }
        let isEmphasized = backgroundStyle == .emphasized
        jobStatusLabel.stringValue = status
        jobStatusLabel.textColor = isEmphasized
            ? .alternateSelectedControlTextColor
            : .controlAccentColor
        applyImportGlow(emphasized: isEmphasized)
    }

    private func applyImportGlow(emphasized: Bool) {
        guard let layer = jobStatusLabel.layer else { return }
        // Pulse accent over normal background, white over the accent-colored selection.
        let glowColor: NSColor = emphasized ? .white : .controlAccentColor
        layer.shadowColor = glowColor.cgColor
        layer.shadowOffset = .zero
        layer.shadowRadius = 4
        layer.masksToBounds = false

        // Re-add the animation if absent OR if the shadow color changed (animation
        // captures shadowOpacity but we want a fresh start when switching contexts).
        if layer.animation(forKey: Self.importGlowAnimationKey) == nil {
            let pulse = CABasicAnimation(keyPath: "shadowOpacity")
            pulse.fromValue = 0.25
            pulse.toValue = 0.75
            pulse.duration = 1.4
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.shadowOpacity = 0.5
            layer.add(pulse, forKey: Self.importGlowAnimationKey)
        }
    }

    private func removeImportGlow() {
        guard let layer = jobStatusLabel.layer else { return }
        layer.removeAnimation(forKey: Self.importGlowAnimationKey)
        layer.shadowOpacity = 0
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            // Re-render so colors track selection state. (didSet only fires on change,
            // and we cache the strings so we don't need the node here.)
            renderSecondaryText()
            renderJobStatusText()
            renderBadge()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentBaseSubtitle = nil
        currentJobStatus = nil
        jobStatusLabel.stringValue = ""
        jobStatusLabel.isHidden = true
        jobClosesBlock.isActive = false
        primaryClosesBlock.isActive = true
        jobTrailingToStop.isActive = false
        jobTrailingToCell.isActive = true
        removeImportGlow()
        toolTip = nil
        badgeLabel.isHidden = true
        badgeLabel.stringValue = ""
        stopButton.isHidden = true
        showsSpinner = false
        iconView.isHidden = false
        updateSpinner()
        node = nil
        secondaryTrailingToBadge.isActive = false
        secondaryTrailingToStop.isActive = false
        secondaryTrailingToCell.isActive = true
    }

    // MARK: - Test seams

    /// `scripts/test-schema-cell-one-line.sh` measures these directly: a
    /// rendered screenshot cannot tell a truncated label from a short one.
    var nameLabelForTesting: NSTextField { primaryLabel }
    var captionLabelForTesting: NSTextField { secondaryLabel }
    var jobStatusLabelForTesting: NSTextField { jobStatusLabel }
    var badgeLabelForTesting: NSTextField { badgeLabel }
    var iconViewForTesting: NSImageView { iconView }
    var stopButtonForTesting: NSButton { stopButton }
}

extension Notification.Name {
    /// A schema row's stop button: object is the row's `SchemaTreeNode`.
    static let tableJobStopRequested = Notification.Name("PharosTableJobStopRequested")
}
