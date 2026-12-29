import AppKit

// MARK: - Column Filter Controller Delegate

protocol ResultsColumnFilterControllerDelegate: AnyObject {
    var filterableRows: ResultTable { get }
    var filterableColumnCategories: [PGTypeCategory] { get }
}

// MARK: - ResultsColumnFilterController

/// Column filters evaluate RAW values, never the escaped display text.
///
/// The grid escapes hostile scalars for DISPLAY only (`ResultCellText.rendered`
/// → `DisplayEscape`). `distinctValues` below therefore keys its checklist by
/// the raw cell text, and `FilterValueListView` keys its CHECKED SET by
/// that same raw string — so the value-picker's own labels are still drawn
/// unescaped today. That is a known remaining display surface, listed apart
/// from this change because escaping it means escaping the LABEL only while the
/// key stays raw, which is a separate edit with its own way to go wrong.
class ResultsColumnFilterController {

    private(set) var activeFilters: [String: ColumnFilter] = [:]

    weak var delegate: ResultsColumnFilterControllerDelegate?

    /// Every tag matching a DATA row, or an empty list. Set by the grid.
    var rowTagIds: ((Int) -> [String])?

    var hasActiveFilters: Bool { !activeFilters.isEmpty }
    var activeFilterCount: Int { activeFilters.count }

    // MARK: - Set / Clear Filters

    func setFilter(_ filter: ColumnFilter, forColumn column: String) {
        activeFilters[column] = filter
    }

    func clearFilter(forColumn column: String) {
        activeFilters.removeValue(forKey: column)
    }

    func clearAll() {
        activeFilters.removeAll()
    }

    func filter(forColumn column: String) -> ColumnFilter? {
        activeFilters[column]
    }

    // MARK: - Apply Filters

    /// Stage 2: every filter EXCEPT the tag funnel. The funnel is stage 1 —
    /// see `applyTagFilter` — so force-show cannot resurrect what it hides.
    func applyFilters(inputDisplayRows: [Int]) -> [Int] {
        matchingRows(activeFilters.filter { !TagFunnel.isTagFilter(columnId: $0.key) },
                     inputDisplayRows: inputDisplayRows)
    }

    /// Stage 1: only the tag funnel. Input and output are DATA row indices,
    /// like every other stage.
    func applyTagFilter(inputDisplayRows: [Int]) -> [Int] {
        guard let filter = activeFilters[TagFunnel.columnId],
              filter.op == .isAnyOf, let values = filter.values, !values.isEmpty
        else { return inputDisplayRows }
        let allowed = Set(values)
        return inputDisplayRows.filter {
            TagFunnel.passes(tagIds: rowTagIds?($0) ?? [], allowed: allowed)
        }
    }

    private struct PreparedFilter {
        let colIdx: Int
        let filter: ColumnFilter
        let category: PGTypeCategory
        let anyOfSet: Set<String>?
        let numericVal: Double?
        let numericVal2: Double?
        let numericAnyOf: [Double]?
        let lowercasedVal: String
        let lowercasedAnyOf: [String]?
        let isInterval: Bool
        let rangeLo: Double?
        let rangeHi: Double?
        let strLo: String?
        let strHi: String?

        init(colIdx: Int, filter: ColumnFilter, category: PGTypeCategory) {
            self.colIdx = colIdx
            self.filter = filter
            self.category = category
            self.anyOfSet = filter.op == .isAnyOf ? Set(filter.values ?? []) : nil
            let n1 = Double(filter.value)
            let n2 = filter.value2.flatMap(Double.init)
            self.numericVal = n1
            self.numericVal2 = n2
            if category == .numeric && filter.op == .containsAnyOf, let vals = filter.values {
                self.numericAnyOf = vals.compactMap(Double.init)
            } else {
                self.numericAnyOf = nil
            }
            self.lowercasedVal = filter.value.lowercased()
            if filter.op == .containsAnyOf || filter.op == .notContainsAnyOf, let vals = filter.values {
                self.lowercasedAnyOf = vals.map { $0.lowercased() }
            } else {
                self.lowercasedAnyOf = nil
            }
            self.isInterval = filter.dataType.lowercased() == "interval"
            if let n1, let n2 {
                self.rangeLo = min(n1, n2)
                self.rangeHi = max(n1, n2)
            } else {
                self.rangeLo = nil
                self.rangeHi = nil
            }
            if let v2 = filter.value2 {
                self.strLo = min(filter.value, v2)
                self.strHi = max(filter.value, v2)
            } else {
                self.strLo = nil
                self.strHi = nil
            }
        }
    }

    private func prepareFilters(_ filters: [String: ColumnFilter], categories: [PGTypeCategory]) -> [PreparedFilter] {
        filters.compactMap { colId, filter in
            guard let idx = colIndex(from: colId) else { return nil }
            let category = idx < categories.count ? categories[idx] : .string
            return PreparedFilter(colIdx: idx, filter: filter, category: category)
        }
    }

    /// Non-mutating: the subset of `inputDisplayRows` passing an explicit filter
    /// set (independent of `activeFilters`). Used to preview which loaded rows a
    /// chart selection matches, using the same evaluation the grid commit uses.
    func matchingRows(_ filters: [String: ColumnFilter], inputDisplayRows: [Int]) -> [Int] {
        guard let delegate = delegate, !filters.isEmpty else { return inputDisplayRows }
        let rows = delegate.filterableRows
        let prepared = prepareFilters(filters, categories: delegate.filterableColumnCategories)
        guard !prepared.isEmpty else { return inputDisplayRows }
        return inputDisplayRows.filter { rowIdx in
            for pf in prepared {
                let value = rows.string(rowIdx, pf.colIdx)
                if !evaluate(pf, value: value) { return false }
            }
            return true
        }
    }

    // MARK: - Distinct Values (for the value-picker checklist)

    /// Distinct display-string values for a column plus per-value row counts, for the filter checklist.
    struct DistinctValuesResult {
        let values: [String]                       // shown values, type-aware ascending
        let hasBlanks: Bool                         // any null/empty in rows passing other filters
        let counts: [String: FilterValueCount]      // keyed by display string + blanksSentinel
    }

    private struct Tally { var total = 0; var filtered = 0 }

    /// Distinct display-string values for a column, computed over rows that pass
    /// every OTHER column's active filter (cascading). Also tallies, per value,
    /// `filtered` (rows passing the other filters) and `total` (all rows). Values
    /// are sorted type-aware ascending. `hasBlanks` is true if any null/empty cell
    /// appeared among rows passing the other filters (caller adds a "(Blanks)" row).
    func distinctValues(forColumnIndex idx: Int,
                        excludingColumnId colId: String,
                        category: PGTypeCategory) -> DistinctValuesResult {
        guard let delegate = delegate else {
            return DistinctValuesResult(values: [], hasBlanks: false, counts: [:])
        }
        let rows = delegate.filterableRows
        let categories = delegate.filterableColumnCategories

        // Every active filter except the column being edited (so all of this
        // column's values stay selectable even when it already has a filter).
        //
        // The tag funnel does not cascade into a data column's value list: the
        // funnel is stage 1 of the display pipeline, not a per-column filter,
        // and its rows are not resolvable here (no column index). Excluding it
        // explicitly keeps that decision visible instead of riding on
        // colIndex(from:) returning nil.
        let otherFilters = activeFilters.filter {
            $0.key != colId && !TagFunnel.isTagFilter(columnId: $0.key)
        }

        let preparedOthers = prepareFilters(otherFilters, categories: categories)

        var tallies: [String: Tally] = [:]

        for row in 0..<rows.rowCount {
            // Does this row pass every OTHER column's filter?
            var passes = true
            for pf in preparedOthers {
                if !evaluate(pf, value: rows.string(row, pf.colIdx)) { passes = false; break }
            }

            let key: String
            if let cell = rows.string(row, idx), !cell.isEmpty {
                key = cell
            } else {
                key = ColumnFilter.blanksSentinel
            }
            tallies[key, default: Tally()].total += 1
            if passes { tallies[key, default: Tally()].filtered += 1 }
        }

        // Only values appearing in >=1 row passing the other filters are shown; a
        // value present only in filtered-out rows has total > 0 but filtered == 0
        // and is intentionally excluded from `counts`/`values`.
        var counts: [String: FilterValueCount] = [:]
        for (key, t) in tallies where t.filtered >= 1 {
            counts[key] = FilterValueCount(filtered: t.filtered, total: t.total)
        }
        let blanks = ColumnFilter.blanksSentinel
        let sorted = sortValues(counts.keys.filter { $0 != blanks }, category: category)
        let hasBlanks = counts[blanks] != nil
        return DistinctValuesResult(values: sorted, hasBlanks: hasBlanks, counts: counts)
    }

    /// Type-aware ascending sort of distinct display strings.
    private func sortValues(_ values: [String], category: PGTypeCategory) -> [String] {
        switch category {
        case .numeric:
            return values.sorted { a, b in
                switch (Double(a), Double(b)) {
                case let (x?, y?): return x < y
                case (nil, _?):    return false   // non-numeric strings sort after numeric
                case (_?, nil):    return true
                case (nil, nil):   return a.localizedStandardCompare(b) == .orderedAscending
                }
            }
        default:
            // Temporal display strings are ISO-ish, so natural compare is chronological;
            // strings/json/boolean use the same natural, case-insensitive ordering.
            return values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    // MARK: - Evaluation

    /// `value` is the cell's text, nil for a SQL NULL (and for a column past
    /// the last one).
    private func evaluate(_ pf: PreparedFilter, value: String?) -> Bool {
        let filter = pf.filter
        switch filter.op {
        case .isNull:
            return value == nil
        case .isNotNull:
            return value != nil
        case .isTrue:
            return boolValue(value) == true
        case .isFalse:
            return boolValue(value) == false
        case .isAnyOf:
            let set = pf.anyOfSet ?? []
            guard let value, !value.isEmpty else { return set.contains(ColumnFilter.blanksSentinel) }
            return set.contains(value)
        default:
            break
        }

        // Remaining operators require a non-null value
        guard let value else { return false }

        switch pf.category {
        case .numeric:
            return evaluateNumeric(pf, value: value)
        case .boolean:
            return evaluateText(pf, value: value)
        case .temporal:
            return evaluateTemporal(pf, value: value)
        default:
            return evaluateText(pf, value: value)
        }
    }

    private func evaluateNumeric(_ pf: PreparedFilter, value: String) -> Bool {
        // Multi-value: match if cell value equals any of the provided values
        if pf.filter.op == .containsAnyOf {
            guard let cellNum = Double(value), let nums = pf.numericAnyOf else { return false }
            return nums.contains(cellNum)
        }

        guard let cellNum = Double(value), let filterNum = pf.numericVal else {
            return evaluateText(pf, value: value)
        }

        switch pf.filter.op {
        case .equals: return cellNum == filterNum
        case .notEquals: return cellNum != filterNum
        case .lessThan: return cellNum < filterNum
        case .lessOrEqual: return cellNum <= filterNum
        case .greaterThan: return cellNum > filterNum
        case .greaterOrEqual: return cellNum >= filterNum
        case .between:
            guard let lo = pf.rangeLo, let hi = pf.rangeHi else { return false }
            return cellNum >= lo && cellNum <= hi
        default:
            return evaluateText(pf, value: value)
        }
    }

    private func evaluateTemporal(_ pf: PreparedFilter, value cellStr: String) -> Bool {
        // Interval comparison — compare by total seconds
        if pf.isInterval {
            guard let cellSec = intervalToSeconds(cellStr) else { return false }

            switch pf.filter.op {
            case .equals:
                guard let fSec = pf.numericVal else { return false }
                return cellSec == fSec
            case .lessThan:
                guard let fSec = pf.numericVal else { return false }
                return cellSec < fSec
            case .lessOrEqual:
                guard let fSec = pf.numericVal else { return false }
                return cellSec <= fSec
            case .greaterThan:
                guard let fSec = pf.numericVal else { return false }
                return cellSec > fSec
            case .greaterOrEqual:
                guard let fSec = pf.numericVal else { return false }
                return cellSec >= fSec
            case .between:
                guard let lo = pf.rangeLo, let hi = pf.rangeHi else { return false }
                return cellSec >= lo && cellSec <= hi
            default:
                return evaluateText(pf, value: cellStr)
            }
        }

        // Non-interval temporal — ISO string comparison (sorts lexicographically)
        let filterStr = pf.filter.value

        switch pf.filter.op {
        case .equals: return cellStr == filterStr
        case .lessThan: return cellStr < filterStr
        case .lessOrEqual: return cellStr <= filterStr
        case .greaterThan: return cellStr > filterStr
        case .greaterOrEqual: return cellStr >= filterStr
        case .between:
            guard let lo = pf.strLo, let hi = pf.strHi else { return false }
            return cellStr >= lo && cellStr <= hi
        default:
            return evaluateText(pf, value: cellStr)
        }
    }

    private func evaluateText(_ pf: PreparedFilter, value: String) -> Bool {
        let cellStr = value.lowercased()
        let filterStr = pf.lowercasedVal

        switch pf.filter.op {
        case .contains: return cellStr.contains(filterStr)
        case .notContains: return !cellStr.contains(filterStr)
        case .startsWith: return cellStr.hasPrefix(filterStr)
        case .endsWith: return cellStr.hasSuffix(filterStr)
        case .equals: return cellStr == filterStr
        case .notEquals: return cellStr != filterStr
        case .containsAnyOf:
            guard let vals = pf.lowercasedAnyOf else { return false }
            return vals.contains { cellStr.contains($0) }
        case .notContainsAnyOf:
            guard let vals = pf.lowercasedAnyOf else { return true }
            return !vals.contains { cellStr.contains($0) }
        default: return true
        }
    }

    // MARK: - Interval Parsing

    private static let intervalUnitRegexes: [(regex: NSRegularExpression, multiplier: Double)] = [
        (try! NSRegularExpression(pattern: "(-?\\d+)\\s+years?"), 365.25 * 86400),
        (try! NSRegularExpression(pattern: "(-?\\d+)\\s+mons?"), 30 * 86400),
        (try! NSRegularExpression(pattern: "(-?\\d+)\\s+days?"), 86400),
    ]

    /// Parses PostgreSQL interval display formats into total seconds.
    /// Handles: "HH:MM:SS", "N days HH:MM:SS", "N years N mons N days HH:MM:SS", etc.
    private func intervalToSeconds(_ str: String) -> Double? {
        var totalSeconds: Double = 0
        var remaining = str.trimmingCharacters(in: .whitespaces)

        // Handle negative intervals
        let negative = remaining.hasPrefix("-")
        if negative { remaining = String(remaining.dropFirst()).trimmingCharacters(in: .whitespaces) }

        for (regex, multiplier) in Self.intervalUnitRegexes {
            let fullRange = NSRange(remaining.startIndex..<remaining.endIndex, in: remaining)
            if let match = regex.firstMatch(in: remaining, options: [], range: fullRange),
               let numRange = Range(match.range(at: 1), in: remaining),
               let matchRange = Range(match.range, in: remaining),
               let num = Double(remaining[numRange]) {
                totalSeconds += num * multiplier
                remaining.removeSubrange(matchRange)
                remaining = remaining.trimmingCharacters(in: .whitespaces)
            }
        }

        // Parse remaining HH:MM:SS or HH:MM
        if !remaining.isEmpty {
            let timeParts = remaining.split(separator: ":")
            if timeParts.count >= 2 {
                let h = Double(timeParts[0]) ?? 0
                let m = Double(timeParts[1]) ?? 0
                let s = timeParts.count >= 3 ? (Double(timeParts[2]) ?? 0) : 0
                totalSeconds += h * 3600 + m * 60 + s
            } else if let directSeconds = Double(remaining) {
                totalSeconds += directSeconds
            }
        }

        return negative ? -totalSeconds : totalSeconds
    }

    // MARK: - Helpers

    private func boolValue(_ value: String?) -> Bool? {
        guard let value else { return nil }
        let s = value.lowercased()
        if s == "true" || s == "t" { return true }
        if s == "false" || s == "f" { return false }
        return nil
    }
}
