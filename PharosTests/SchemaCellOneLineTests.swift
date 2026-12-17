// Standalone tests for the schema browser's one-line row cell.
//
// The outline view is a system source list now, so its row height comes from
// the user's "Sidebar icon size" setting rather than from this app — measured
// at 24, 28 and 32 points. The cell has to hold icon, name, caption and pill on
// ONE line at every one of them, and when the name is too long to fit it is the
// NAME that truncates: a column's type is only written in this one place, so
// losing it loses the information the row carried.
//
// Compiled by scripts/test-schema-cell-one-line.sh.
import AppKit

private var failures = 0

private func expectTrue(_ actual: Bool, _ name: String) {
    if actual { print("PASS \(name)") } else {
        failures += 1
        print("FAIL \(name)")
    }
}

private func expectEqual(_ actual: String, _ expected: String, _ name: String) {
    if actual == expected { print("PASS \(name)") } else {
        failures += 1
        print("FAIL \(name)\n  expected: \(expected.debugDescription)\n  actual:   \(actual.debugDescription)")
    }
}

// MARK: - Harness

private let longColumnName = "customer_subscription_renewal_reminder_sent_at_utc_timestamp"
private let longType = "timestamp with time zone"

private func makeColumnNode(name: String, type: String) -> SchemaTreeNode {
    SchemaTreeNode(.column(ColumnInfo(
        name: name, dataType: type, isNullable: false,
        isPrimaryKey: false, ordinalPosition: 1, columnDefault: nil
    )))
}

private func makeTableNode(
    name: String, rows: Int64?, bytes: Int64?
) -> SchemaTreeNode {
    let info = TableInfo(
        name: name, schemaName: "public", tableType: .table,
        rowCountEstimate: rows, totalSizeBytes: bytes,
        isPartitioned: false, isPartition: false,
        partitionStrategy: nil, partitionKey: nil,
        partitionBound: nil, partitionCount: nil
    )
    let node = SchemaTreeNode(.table(info))
    node.hasRowCount = rows != nil
    return node
}

/// Lay the cell out at `width` × `height`, the way the outline view would.
private func layout(_ cell: SchemaTreeCellView, width: CGFloat, height: CGFloat) {
    cell.frame = NSRect(x: 0, y: 0, width: width, height: height)
    cell.layoutSubtreeIfNeeded()
}

/// The rect Auto Layout actually placed. An NSTextField label's FRAME sits a
/// couple of points outside its alignment rect on each side (room for a focus
/// ring it never draws), so a frame-based edge test reports an overflow that is
/// not there — and, worse, passes a real one by the same margin.
private func placed(_ view: NSView) -> NSRect {
    view.alignmentRect(forFrame: view.frame)
}

/// How wide the label needs to be for its full text — anything less truncates.
private func intrinsicWidth(_ label: NSTextField) -> CGFloat {
    label.intrinsicContentSize.width
}

private func isTruncated(_ label: NSTextField) -> Bool {
    placed(label).width + 0.5 < intrinsicWidth(label)
}

// MARK: - Tests

func runTests() {
    let sidebarWidth: CGFloat = 240

    for height in [CGFloat(24), 28, 32] {
        let cell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
        cell.configure(node: makeColumnNode(name: longColumnName, type: longType))
        layout(cell, width: sidebarWidth, height: height)

        let name = cell.nameLabelForTesting
        let caption = cell.captionLabelForTesting

        // --- One line: both labels share a row, neither leaves it ---
        expectTrue(placed(name).height <= height && placed(name).minY >= -0.5
                       && placed(name).maxY <= height + 0.5,
                   "h=\(Int(height)): the name stays inside the row")
        expectTrue(placed(caption).height <= height && placed(caption).minY >= -0.5
                       && placed(caption).maxY <= height + 0.5,
                   "h=\(Int(height)): the caption stays inside the row")
        expectTrue(abs(placed(name).midY - placed(caption).midY) < height,
                   "h=\(Int(height)): name and caption are on the same line, not stacked")
        expectTrue(placed(cell.iconViewForTesting).maxY <= height + 0.5,
                   "h=\(Int(height)): the icon stays inside the row")

        // --- Nothing overflows sideways either ---
        expectTrue(placed(caption).maxX <= sidebarWidth + 0.5,
                   "h=\(Int(height)): nothing runs past the trailing edge — "
                       + "\(placed(caption))")
        expectTrue(placed(name).minX >= placed(cell.iconViewForTesting).maxX - 0.5,
                   "h=\(Int(height)): the name starts after the icon")

        // --- The name yields, the type does not ---
        expectTrue(isTruncated(name),
                   "h=\(Int(height)): a name too long for the row truncates")
        expectTrue(placed(caption).width >= SchemaTreeCellView.minimumCaptionWidth - 0.5,
                   "h=\(Int(height)): the type keeps at least "
                       + "\(Int(SchemaTreeCellView.minimumCaptionWidth)) pt — got \(placed(caption).width)")
        expectTrue(placed(caption).width > 0 && !caption.isHidden,
                   "h=\(Int(height)): the type is still on the row")
    }

    // --- A short name leaves the type its full width ---
    // A wider sidebar than the 240 above: "timestamp with time zone, NOT NULL"
    // alone is ~190 pt, so at 240 the row is genuinely full and the caption is
    // entitled to clip. This check is about what happens when there IS room.
    let roomy = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    roomy.configure(node: makeColumnNode(name: "id", type: longType))
    layout(roomy, width: 340, height: 28)
    expectTrue(!isTruncated(roomy.nameLabelForTesting),
               "a short name is not truncated")
    expectTrue(!isTruncated(roomy.captionLabelForTesting),
               "with room to spare the type is written out in full — caption "
                   + "\(placed(roomy.captionLabelForTesting).width) of "
                   + "\(intrinsicWidth(roomy.captionLabelForTesting))")

    // --- The caption says what the column is ---
    expectEqual(roomy.captionLabelForTesting.stringValue, "\(longType), NOT NULL",
                "the caption carries the type and the markers")

    // --- No caption: the name gets the whole row, no reserved gap ---
    // A long name, because the point is that the caption's 60 pt floor is NOT
    // held open on a row that has no caption to put in it.
    let schemaCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    schemaCell.configure(node: SchemaTreeNode(
        .schema(SchemaInfo(name: "tenant_0f3a9c21_reporting_warehouse", owner: nil))))
    layout(schemaCell, width: 240, height: 28)
    expectTrue(schemaCell.captionLabelForTesting.isHidden,
               "a schema row has no caption")
    expectTrue(placed(schemaCell.nameLabelForTesting).maxX > 200,
               "with no caption the name runs to the trailing edge, no 60 pt gap "
                   + "held open — got \(placed(schemaCell.nameLabelForTesting).maxX)")

    // --- A table's exact figures moved to the tooltip ---
    let table = makeTableNode(name: "events", rows: 1_234_567, bytes: 92_274_688)
    let tableCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    tableCell.configure(node: table)
    layout(tableCell, width: 240, height: 28)
    let tip = tableCell.toolTip ?? "(none)"
    expectTrue(tip.contains("rows") && tip.contains("\u{00B7}"),
               "the tooltip carries both the row count and the size — got \(tip)")
    expectTrue(tip.contains("567"),
               "the tooltip carries the EXACT row count, not the row's abbreviation — got \(tip)")
    expectEqual(tableCell.captionLabelForTesting.stringValue, "1.2M rows",
                "the row itself keeps the short form")

    // One row reads "1 row", in the caption and in the tooltip; 0 and 2 keep "rows".
    for (count, caption) in [(Int64(0), "0 rows"), (1, "1 row"), (2, "2 rows")] {
        let node = makeTableNode(name: "t\(count)", rows: count, bytes: nil)
        node.hasRowCount = true
        expectEqual(node.subtitle ?? "(none)", caption, "a \(count)-row table's caption")
        expectEqual(node.tooltip ?? "(none)", caption, "a \(count)-row table's tooltip")
    }

    // A table with neither figure has nothing to say in a tooltip.
    let bare = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    bare.configure(node: makeTableNode(name: "empty", rows: nil, bytes: nil))
    expectTrue(bare.toolTip == nil, "no figures, no tooltip")

    // --- Reuse does not carry a previous row's tooltip or pill ---
    tableCell.prepareForReuse()
    expectTrue(tableCell.toolTip == nil, "prepareForReuse clears the tooltip")
    expectTrue(tableCell.badgeLabelForTesting.isHidden, "prepareForReuse clears the pill")

    // --- D9: a running job's second-line progress, and its stop button ---
    for baseHeight in [CGFloat(24), 28, 32, 40] {
        let jobNode = makeTableNode(name: "flows_raw", rows: 2_800_000, bytes: nil)
        jobNode.importingRowCount = 1_080_000
        jobNode.job = .exporting
        jobNode.jobCancellable = true

        let jobHeight = SchemaTreeCellView.rowHeight(base: baseHeight, hasJob: true)
        expectTrue(jobHeight > baseHeight + 10,
                   "base=\(Int(baseHeight)): running job row grows to hold second line (\(jobHeight) vs \(baseHeight))")

        let jobCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
        jobCell.configure(node: jobNode)
        layout(jobCell, width: sidebarWidth, height: jobHeight)

        let name = jobCell.nameLabelForTesting
        let caption = jobCell.captionLabelForTesting
        let job = jobCell.jobStatusLabelForTesting
        let stop = jobCell.stopButtonForTesting

        expectEqual(caption.stringValue, "2.8M rows",
                    "base=\(Int(baseHeight)): Line 1 caption keeps only the row count")
        expectEqual(job.stringValue, "Exporting: 1,080,000 rows",
                    "base=\(Int(baseHeight)): Line 2 shows full export progress")
        expectTrue(!job.isHidden, "base=\(Int(baseHeight)): job status label is visible")
        expectTrue(placed(job).maxY <= placed(name).minY + 0.5,
                   "base=\(Int(baseHeight)): job status sits below table name — job=\(placed(job)) name=\(placed(name))")
        expectTrue(abs(placed(job).minX - placed(name).minX) <= 0.5,
                   "base=\(Int(baseHeight)): job status aligns with table name leading edge")
        expectTrue(placed(name).minY >= -0.5 && placed(name).maxY <= jobHeight + 0.5,
                   "base=\(Int(baseHeight)): table name fits inside expanded row — \(placed(name)) in \(jobHeight)")
        expectTrue(placed(job).minY >= -0.5 && placed(job).maxY <= jobHeight + 0.5,
                   "base=\(Int(baseHeight)): job status fits inside expanded row without clipping — \(placed(job)) in \(jobHeight)")
        expectTrue(placed(job).height <= 16.0,
                   "base=\(Int(baseHeight)): job status stays on one line — h=\(placed(job).height)")
        expectTrue(!isTruncated(job),
                   "base=\(Int(baseHeight)): export progress is not truncated at 240 pt (\(placed(job).width) of \(intrinsicWidth(job)))")
        expectTrue(!stop.isHidden, "base=\(Int(baseHeight)): stoppable job shows the stop button")
        expectTrue(placed(caption).maxX <= placed(stop).minX + 0.5,
                   "base=\(Int(baseHeight)): caption stops before the stop button")
        expectTrue(placed(job).maxX <= placed(stop).minX + 0.5,
                   "base=\(Int(baseHeight)): job status stops before the stop button")
    }

    let jobNode = makeTableNode(name: "events", rows: 10, bytes: nil)
    jobNode.importingRowCount = 12_000
    jobNode.job = .exporting
    jobNode.jobCancellable = true
    let jobCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    jobCell.configure(node: jobNode)
    layout(jobCell, width: sidebarWidth, height: SchemaTreeCellView.rowHeight(base: 28, hasJob: true))
    expectTrue(jobNode.importingSubtitle == "Exporting: 12,000 rows", "an export says its row count")
    expectTrue(jobCell.stopButtonForTesting.accessibilityLabel() == "Cancel Export", "the stop button says what it stops")
    jobNode.job = .casting
    expectTrue(jobNode.importingSubtitle == "Importing: casting rows…", "the import's last phase says so")
    jobNode.job = .exportingWhole
    expectTrue(jobNode.importingSubtitle == "Exporting…", "a Parquet export has no count")
    jobNode.jobCancellable = false
    jobCell.configure(node: jobNode)
    layout(jobCell, width: sidebarWidth, height: SchemaTreeCellView.rowHeight(base: 28, hasJob: true))
    expectTrue(jobCell.stopButtonForTesting.isHidden, "a job that cannot stop shows no button")
    expectTrue(placed(jobCell.jobStatusLabelForTesting).maxX <= sidebarWidth + 0.5,
               "non-stoppable job status fits inside the cell")

    // Unanalyzed table without row count: Line 2 shows job status, Line 1 caption stays hidden.
    let unanalyzedJobNode = makeTableNode(name: "raw_events", rows: nil, bytes: nil)
    unanalyzedJobNode.importingRowCount = 500
    unanalyzedJobNode.job = .exporting
    let unanalyzedJobCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("cell"))
    unanalyzedJobCell.configure(node: unanalyzedJobNode)
    layout(unanalyzedJobCell, width: sidebarWidth, height: SchemaTreeCellView.rowHeight(base: 28, hasJob: true))
    expectTrue(unanalyzedJobCell.captionLabelForTesting.isHidden,
               "an unanalyzed table does not fabricate '0 rows' while exporting")
    expectEqual(unanalyzedJobCell.jobStatusLabelForTesting.stringValue, "Exporting: 500 rows",
                "an unanalyzed table still shows its export progress on Line 2")

    // Clearing the job or reusing the cell restores centered 1-line layout.
    jobNode.importingRowCount = nil
    jobNode.job = nil
    jobNode.jobCancellable = false
    jobCell.configure(node: jobNode)
    layout(jobCell, width: sidebarWidth, height: 28)
    expectTrue(jobCell.jobStatusLabelForTesting.isHidden, "clearing the job hides the job status label")
    expectTrue(abs(placed(jobCell.nameLabelForTesting).midY - 14.0) <= 1.0,
               "clearing the job re-centers the table name in the 1-line row")
    jobCell.configure(node: unanalyzedJobNode)
    jobCell.prepareForReuse()
    expectTrue(jobCell.jobStatusLabelForTesting.isHidden && jobCell.jobStatusLabelForTesting.stringValue.isEmpty,
               "prepareForReuse clears the job status label")

    // --- NSOutlineView + SchemaDataSource height transition integration ---
    do {
        let _ = NSApplication.shared
        let schemaNode = SchemaTreeNode(.schema(SchemaInfo(name: "public", owner: nil)))
        let flowsRawNode = makeTableNode(name: "flows_raw", rows: 2_800_000, bytes: nil)
        flowsRawNode.isLoaded = true
        let startTimeNode = SchemaTreeNode(.column(ColumnInfo(
            name: "start_time", dataType: "timestamp without time zone",
            isNullable: true, isPrimaryKey: false, ordinalPosition: 1, columnDefault: nil
        )), parent: flowsRawNode)
        flowsRawNode.addChild(startTimeNode)
        let otherNode = makeTableNode(name: "flows_other", rows: 0, bytes: nil)
        schemaNode.addChild(otherNode)
        schemaNode.addChild(flowsRawNode)
        schemaNode.isLoaded = true

        let outline = NSOutlineView()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Schema"))
        col.width = 240
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.usesAutomaticRowHeights = false
        outline.autoresizesOutlineColumn = false
        outline.indentationPerLevel = 16

        let dataSource = SchemaDataSource(outlineView: outline)
        dataSource.rootNodes = [schemaNode]

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 300))
        scroll.documentView = outline
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 240, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        outline.reloadData()
        outline.expandItem(schemaNode)
        outline.expandItem(flowsRawNode)
        let tableRow = outline.row(forItem: flowsRawNode)
        outline.selectRowIndexes(IndexSet(integer: tableRow), byExtendingSelection: false)
        outline.layoutSubtreeIfNeeded()

        let baseHeight = outline.rowHeight
        expectEqual(String(format: "%.1f", outline.rect(ofRow: tableRow).height),
                    String(format: "%.1f", baseHeight),
                    "outline: idle table row uses base source-list height")

        // Start export job -> row expands cleanly without overlapping child column row
        flowsRawNode.importingRowCount = 1_080_000
        flowsRawNode.job = .exporting
        flowsRawNode.jobCancellable = true
        outline.noteHeightOfRows(withIndexesChanged: IndexSet(integer: tableRow))
        outline.reloadItem(flowsRawNode)
        outline.layoutSubtreeIfNeeded()

        let expandedHeight = SchemaTreeCellView.rowHeight(base: baseHeight, hasJob: true)
        let tableRect = outline.rect(ofRow: tableRow)
        let colRow = outline.row(forItem: startTimeNode)
        let childRect = outline.rect(ofRow: colRow)

        expectTrue(abs(tableRect.height - expandedHeight) < 0.5 && tableRect.height > baseHeight + 10,
                   "outline: exporting table row expands to two-line height (\(tableRect.height) vs \(expandedHeight))")
        expectTrue(outline.isItemExpanded(flowsRawNode), "outline: exporting row remains expanded")
        expectTrue(outline.selectedRow == tableRow, "outline: exporting row remains selected")
        expectTrue(childRect.minY >= tableRect.maxY - 0.5,
                   "outline: child column starts below expanded table row (\(childRect.minY) >= \(tableRect.maxY))")

        if let renderedCell = outline.view(atColumn: 0, row: tableRow, makeIfNecessary: true) as? SchemaTreeCellView {
            renderedCell.layoutSubtreeIfNeeded()
            let jobRect = placed(renderedCell.jobStatusLabelForTesting)
            let nameRect = placed(renderedCell.nameLabelForTesting)
            expectTrue(!renderedCell.jobStatusLabelForTesting.isHidden,
                       "outline: rendered cell shows job status label")
            expectEqual(renderedCell.jobStatusLabelForTesting.stringValue, "Exporting: 1,080,000 rows",
                        "outline: rendered cell displays export progress")
            expectTrue(jobRect.minY >= -0.5 && nameRect.maxY <= renderedCell.bounds.height + 0.5,
                       "outline: both lines fit inside rendered cell bounds (\(renderedCell.bounds.height))")
            expectTrue(jobRect.maxY <= nameRect.minY + 0.5,
                       "outline: job status is below table name in rendered cell")
        } else {
            expectTrue(false, "outline: rendered cell view exists for exporting row")
        }

        // End export job -> row shrinks back to base height and child shifts back up
        flowsRawNode.importingRowCount = nil
        flowsRawNode.job = nil
        flowsRawNode.jobCancellable = false
        outline.reloadItem(flowsRawNode)
        outline.noteHeightOfRows(withIndexesChanged: IndexSet(integer: tableRow))
        outline.layoutSubtreeIfNeeded()

        let resetTableRect = outline.rect(ofRow: tableRow)
        let resetChildRect = outline.rect(ofRow: colRow)
        expectTrue(abs(resetTableRect.height - baseHeight) < 0.5,
                   "outline: finished table row shrinks back to base height (\(resetTableRect.height))")
        expectTrue(abs(resetChildRect.minY - resetTableRect.maxY) < 0.5,
                   "outline: child column shifts back up cleanly (\(resetChildRect.minY) == \(resetTableRect.maxY))")
    }

    // MARK: Loading rows and the pane's waiting form (2026-10-23)

    let schemaInfo = SchemaInfo(name: "public", owner: nil)
    let schemaNode = SchemaTreeNode(.schema(schemaInfo))
    let readingTables = SchemaTreeNode(.loading, parent: schemaNode)
    schemaNode.addChild(readingTables)
    let loadingCell = SchemaTreeCellView(identifier: NSUserInterfaceItemIdentifier("SchemaCell"))
    loadingCell.configure(node: readingTables)
    expectEqual(loadingCell.textField?.stringValue ?? "", "Reading tables…", "a schema's loading row says what it reads")
    expectTrue(loadingCell.isShowingSpinnerForTesting, "a loading row shows the spinner in place of its icon")
    let tableNode = makeTableNode(name: "orders", rows: 1, bytes: 1)
    let readingColumns = SchemaTreeNode(.loading, parent: tableNode)
    tableNode.addChild(readingColumns)
    loadingCell.configure(node: readingColumns)
    expectEqual(loadingCell.textField?.stringValue ?? "", "Reading columns…", "a table's loading row reads columns")
    schemaNode.loadError = "permission denied for schema public"
    loadingCell.configure(node: readingTables)
    expectEqual(loadingCell.textField?.stringValue ?? "", "Couldn’t read the tables", "a failed read says so")
    expectTrue(!loadingCell.isShowingSpinnerForTesting, "a failed read does not spin")
    loadingCell.configure(node: tableNode)
    expectTrue(!loadingCell.isShowingSpinnerForTesting, "a reused cell on an ordinary row shows its icon again")

    let pane = EmptyStateView()
    pane.frame = NSRect(x: 0, y: 0, width: 280, height: 600)
    pane.showProgress("Reading the tables in public…")
    expectTrue(pane.isShowingProgress, "the pane's waiting form shows the spinner")
    expectEqual(pane.messageText, "Reading the tables in public…", "the waiting form says what it reads")
    expectEqual(pane.accessibilityLabel() ?? "", "Reading the tables in public…", "VoiceOver reads the same line")
    pane.show(symbol: "exclamationmark.triangle", title: "Couldn’t Read the Tables in public", message: "timeout",
              actionTitle: "Try Again", action: {})
    expectTrue(!pane.isShowingProgress, "an error replaces the spinner")
    expectTrue(!pane.actionButtonForTesting.isHidden, "the error offers Try Again")

    print(failures == 0 ? "\nAll tests passed" : "\n\(failures) test(s) failed")
    exit(failures == 0 ? 0 : 1)
}
