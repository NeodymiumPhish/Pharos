import AppKit

// MARK: - Find Controller Delegate

protocol ResultsFindControllerDelegate: AnyObject {
    var findRows: ResultTable { get }
    var findColumns: [ColumnDef] { get }
    var findUnfilteredDisplayRows: [Int] { get }
    func findControllerDidUpdateResults(
        displayRows: [Int]?,
        matchSet: Set<CellAddress>,
        currentMatchRow: Int,
        currentMatchColId: String?
    )
    func findControllerDidClose(displayRows: [Int])
    func findControllerDidToggleVisibility(visible: Bool)
    func findControllerUpdateStatusBar()
}

// MARK: - ResultsFindController

/// Find and filter match against RAW values, never the escaped display text.
///
/// The grid escapes hostile scalars for DISPLAY only (`ResultCellText.rendered`
/// → `DisplayEscape`). Searching the escaped form would answer a different
/// question than the user asked — typing `10.0.0.1` would miss a cell drawn as
/// `10.0.0.1<U+0020>`, and typing `U+0020` would match every padded cell. So the
/// scan below reads the raw cell text off the model (`ResultTable`).
///
/// The escaping cannot shift a highlight, because this controller does not
/// compute character ranges: a match is a whole CELL (`CellAddress`), and
/// `ResultsDataSource` paints that cell's background. There is no offset into
/// the cell's text anywhere in the find path, so display length and raw length
/// never have to agree. Anything added here that DOES index into cell text must
/// index the raw string and convert, or this stops being true.
class ResultsFindController: NSObject, NSSearchFieldDelegate, ResultsTableFindRouting {

    // Find bar UI references (received at init)
    private let tableView: NSTableView
    private let findBar: NSView
    private let findField: NSSearchField
    private let filterToggleButton: NSButton
    private let findClearButton: NSButton
    private let findCountLabel: NSTextField
    private let findPrevButton: NSButton
    private let findNextButton: NSButton
    private let findCloseButton: NSButton

    /// How a cell is matched (Settings ▸ Results ▸ Find). Pushed by
    /// `ResultsGridVC` from the grid's one settings snapshot.
    private(set) var findMode: FindMode = .contains
    private(set) var findMatchCase = false

    /// Set `mode` and `matchCase` and re-run the current search, so a change
    /// in Settings is visible on the result already on screen.
    func setMatching(mode: FindMode, matchCase: Bool) {
        guard mode != findMode || matchCase != findMatchCase else { return }
        findMode = mode
        findMatchCase = matchCase
        guard isFindVisible, !findField.stringValue.isEmpty else { return }
        findFieldChanged(findField)
    }

    /// Whether the field currently holds a pattern that cannot be compiled.
    /// Only a regular expression can be invalid.
    private(set) var hasInvalidPattern = false

    // Find state
    private(set) var isFindVisible = false
    private var isFilterMode = false
    private(set) var findMatches: [(row: Int, colId: String)] = []
    private(set) var findMatchSet: Set<CellAddress> = Set()
    private(set) var currentMatchIndex: Int = -1
    private var pendingSearchWork: DispatchWorkItem?
    private let generationLock = NSLock()
    private var searchGeneration = 0

    private func nextSearchGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        searchGeneration += 1
        return searchGeneration
    }

    private func currentSearchGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return searchGeneration
    }

    weak var delegate: ResultsFindControllerDelegate?

    init(tableView: NSTableView,
         findBar: NSView, findField: NSSearchField,
         filterToggleButton: NSButton, findClearButton: NSButton,
         findCountLabel: NSTextField, findPrevButton: NSButton,
         findNextButton: NSButton, findCloseButton: NSButton) {
        self.tableView = tableView
        self.findBar = findBar
        self.findField = findField
        self.filterToggleButton = filterToggleButton
        self.findClearButton = findClearButton
        self.findCountLabel = findCountLabel
        self.findPrevButton = findPrevButton
        self.findNextButton = findNextButton
        self.findCloseButton = findCloseButton
        super.init()

        // Wire button targets to self
        findField.delegate = self
        findField.target = self
        findField.action = #selector(findFieldChanged(_:))
        filterToggleButton.target = self
        filterToggleButton.action = #selector(filterToggleChanged)
        findClearButton.target = self
        findClearButton.action = #selector(clearFindField)
        findPrevButton.target = self
        findPrevButton.action = #selector(findPrevious(_:))
        findNextButton.target = self
        findNextButton.action = #selector(findNext(_:))
        findCloseButton.target = self
        findCloseButton.action = #selector(closeFind(_:))
    }

    // MARK: - Show / Hide

    /// Whether there are rows to find in or filter: Find… and Filter Results…
    /// do nothing without them, so the menu disables both.
    var canShowFindBar: Bool {
        !(delegate?.findRows.isEmpty ?? true)
    }

    @objc func showFind() {
        guard canShowFindBar else { return }
        if isFindVisible {
            findField.window?.makeFirstResponder(findField)
            return
        }
        isFindVisible = true
        findBar.isHidden = false
        delegate?.findControllerDidToggleVisibility(visible: true)
        findField.window?.makeFirstResponder(findField)
    }

    @objc func showFilter() {
        guard canShowFindBar else { return }
        if !isFindVisible {
            isFindVisible = true
            findBar.isHidden = false
            delegate?.findControllerDidToggleVisibility(visible: true)
        }
        filterToggleButton.state = .on
        isFilterMode = true
        findField.window?.makeFirstResponder(findField)
        if !findField.stringValue.isEmpty {
            findFieldChanged(findField)
        }
    }

    @objc func closeFind(_: Any?) {
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        _ = nextSearchGeneration()
        isFindVisible = false
        isFilterMode = false
        filterToggleButton.state = .off
        findBar.isHidden = true
        findField.stringValue = ""
        findMatches = []
        findMatchSet = Set()
        currentMatchIndex = -1
        findCountLabel.stringValue = ""
        findClearButton.isHidden = true
        applyPatternValidity(true)

        // Restore unfiltered display
        let displayRows = delegate?.findUnfilteredDisplayRows ?? []
        delegate?.findControllerDidClose(displayRows: displayRows)
        delegate?.findControllerDidToggleVisibility(visible: false)
    }

    /// "Use Selection for Find" (⌘E): reveals the find bar if needed, puts
    /// `text` in the field, and runs the search immediately — mirrors the
    /// standard Cocoa Find submenu behavior.
    func setSearchString(_ text: String) {
        if !isFindVisible {
            showFind()
        }
        findField.stringValue = text
        runSearch(immediate: true)
    }

    // MARK: - Filter Toggle & Clear

    @objc private func filterToggleChanged() {
        isFilterMode = filterToggleButton.state == .on
        runSearch(immediate: true)
    }

    @objc private func clearFindField() {
        findField.stringValue = ""
        runSearch(immediate: true)
    }

    // MARK: - Search Execution

    @objc func findFieldChanged(_ sender: NSSearchField) {
        runSearch(immediate: sender.stringValue.isEmpty)
    }

    private func runSearch(immediate: Bool) {
        guard let delegate = delegate else { return }
        pendingSearchWork?.cancel()
        pendingSearchWork = nil
        let generation = nextSearchGeneration()

        // The RAW field text. `CellMatcher` owns case folding now — lowering
        // it here would have made "Match case" impossible and would break a
        // regular expression's own character classes.
        let query = findField.stringValue
        findClearButton.isHidden = query.isEmpty

        let matcher = CellMatcher(pattern: query, mode: findMode, matchCase: findMatchCase)
        applyPatternValidity(matcher.isValid)

        let rows = delegate.findRows
        let columnCount = delegate.findColumns.count
        let unfilteredRows = delegate.findUnfilteredDisplayRows
        let filterMode = isFilterMode

        // A half-typed regular expression is the normal state of the field
        // while the user types one. It must not crash, and it must not match
        // everything — the field goes red and the result is left alone.
        guard matcher.isValid else {
            findMatches = []
            findMatchSet = Set()
            currentMatchIndex = -1
            findCountLabel.stringValue = String(localized: "Invalid pattern")
            delegate.findControllerDidUpdateResults(
                displayRows: unfilteredRows,
                matchSet: Set(),
                currentMatchRow: -1,
                currentMatchColId: nil
            )
            return
        }

        guard !query.isEmpty else {
            findMatches = []
            findMatchSet = Set()
            currentMatchIndex = -1
            findCountLabel.stringValue = ""
            delegate.findControllerDidUpdateResults(
                displayRows: unfilteredRows,
                matchSet: Set(),
                currentMatchRow: -1,
                currentMatchColId: nil
            )
            return
        }

        let work = DispatchWorkItem { [weak self] in
            // Single pass over the immutable ResultTable off the main thread.
            let colIds = (0..<columnCount).map { "col_\($0)" }
            var matches: [(row: Int, colId: String)] = []
            var matchSet: Set<CellAddress> = []
            var filteredRows: [Int] = []
            if filterMode {
                filteredRows.reserveCapacity(unfilteredRows.count)
            }

            for (displayIdx, rowIdx) in unfilteredRows.enumerated() {
                if let self, self.currentSearchGeneration() != generation { return }
                var rowMatched = false
                let outRowIdx = filterMode ? filteredRows.count : displayIdx
                for colIdx in 0..<columnCount {
                    if let value = rows.string(rowIdx, colIdx), matcher.matches(value) {
                        rowMatched = true
                        let colId = colIds[colIdx]
                        matches.append((row: outRowIdx, colId: colId))
                        matchSet.insert(CellAddress(row: outRowIdx, colId: colId))
                    }
                }
                if filterMode && rowMatched {
                    filteredRows.append(rowIdx)
                }
            }

            let nextDisplayRows = filterMode ? filteredRows : unfilteredRows
            DispatchQueue.main.async {
                guard let self,
                      self.isFindVisible,
                      self.currentSearchGeneration() == generation,
                      let delegate = self.delegate else { return }
                self.pendingSearchWork = nil
                self.findMatches = matches
                self.findMatchSet = matchSet

                if matches.isEmpty {
                    self.currentMatchIndex = -1
                    self.findCountLabel.stringValue = "No matches"
                } else {
                    self.currentMatchIndex = 0
                    self.findCountLabel.stringValue = "1 of \(matches.count)"
                    self.scrollToMatch(at: 0)
                }

                let (matchRow, matchColId) = self.currentMatchAddress
                delegate.findControllerDidUpdateResults(
                    displayRows: nextDisplayRows,
                    matchSet: matchSet,
                    currentMatchRow: matchRow,
                    currentMatchColId: matchColId
                )
            }
        }

        if immediate || (rows.rowCount * columnCount <= 2_500) {
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        } else {
            pendingSearchWork = work
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
        }
    }

    /// Red text in the field while the pattern cannot be compiled. The field
    /// itself carries the state, not a separate badge — the pattern is what is
    /// wrong, and that is where the user is looking.
    private func applyPatternValidity(_ valid: Bool) {
        guard valid != !hasInvalidPattern else { return }
        hasInvalidPattern = !valid
        findField.textColor = valid ? .labelColor : .systemRed
        findField.setAccessibilityHelp(valid ? nil : String(localized: "The pattern is not a valid regular expression."))
    }

    // MARK: - Navigation

    @objc func findNext(_: Any?) {
        guard !findMatches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + 1) % findMatches.count
        findCountLabel.stringValue = "\(currentMatchIndex + 1) of \(findMatches.count)"
        scrollToMatch(at: currentMatchIndex)

        let (matchRow, matchColId) = currentMatchAddress
        delegate?.findControllerDidUpdateResults(
            displayRows: nil,
            matchSet: findMatchSet,
            currentMatchRow: matchRow,
            currentMatchColId: matchColId
        )
    }

    @objc func findPrevious(_: Any?) {
        guard !findMatches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex - 1 + findMatches.count) % findMatches.count
        findCountLabel.stringValue = "\(currentMatchIndex + 1) of \(findMatches.count)"
        scrollToMatch(at: currentMatchIndex)

        let (matchRow, matchColId) = currentMatchAddress
        delegate?.findControllerDidUpdateResults(
            displayRows: nil,
            matchSet: findMatchSet,
            currentMatchRow: matchRow,
            currentMatchColId: matchColId
        )
    }

    private func scrollToMatch(at index: Int) {
        guard index >= 0, index < findMatches.count else { return }
        let match = findMatches[index]
        tableView.scrollRowToVisible(match.row)
        if let colIndex = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == match.colId }) {
            tableView.scrollColumnToVisible(colIndex)
        }
    }

    private var currentMatchAddress: (row: Int, colId: String?) {
        if currentMatchIndex >= 0, currentMatchIndex < findMatches.count {
            return (findMatches[currentMatchIndex].row, findMatches[currentMatchIndex].colId)
        }
        return (-1, nil)
    }

    // MARK: - NSSearchFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control == findField else { return false }

        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false {
                findPrevious(nil)
            } else {
                findNext(nil)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            closeFind(nil)
            return true
        }
        return false
    }
}
