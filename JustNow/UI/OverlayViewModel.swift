//
//  OverlayViewModel.swift
//  JustNow
//

import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import os.log

private let overlayViewLogger = Logger(subsystem: "sg.tk.JustNow", category: "OverlayView")

enum OverlayToastStyle: Equatable {
    case success
    case error
    case info
}

struct OverlayToast: Equatable, Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    let detail: String?
    let style: OverlayToastStyle
    let revealURL: URL?

    var isError: Bool { style == .error }
}

enum SearchTimeScope: String, CaseIterable {
    case fiveMinutes
    case oneHour
    case rewindHistory
    case all

    func label(using option: RewindHistoryOption) -> String {
        switch self {
        case .fiveMinutes:
            return "Last 5m"
        case .oneHour:
            return "Last 1h"
        case .rewindHistory:
            return option.searchLabel
        case .all:
            return "All"
        }
    }

    func compactLabel(using option: RewindHistoryOption) -> String {
        switch self {
        case .fiveMinutes:
            return "5m"
        case .oneHour:
            return "1h"
        case .rewindHistory:
            return option.compactSearchLabel
        case .all:
            return "All"
        }
    }

    func cutoff(using option: RewindHistoryOption, from now: Date = Date()) -> Date? {
        switch self {
        case .fiveMinutes:
            return now.addingTimeInterval(-5 * 60)
        case .oneHour:
            return now.addingTimeInterval(-60 * 60)
        case .rewindHistory:
            return now.addingTimeInterval(-option.duration)
        case .all:
            return nil
        }
    }
}

nonisolated struct TimelineSelection: Equatable {
    let spanID: UUID
    let timestamp: Date
    let entryIndex: Int
}

nonisolated struct OverlayFrameExportSelection: Equatable {
    let frame: StoredFrame
    let timestamp: Date
}

/// Resolve a real point in time to a logical span.
///
/// Inside coverage, the requested timestamp is preserved. In a gap the nearest
/// endpoint wins; an exact distance tie picks the older endpoint. Equal
/// boundaries and overlapping coverage pick the later durable entry.
nonisolated func resolveTimelineSelection(
    entries: [TimelineEntry],
    target: Date
) -> TimelineSelection? {
    guard !entries.isEmpty else { return nil }

    if let containingIndex = entries.indices.reversed().first(where: { index in
        let span = entries[index].span
        return span.startedAt <= target && target <= span.observedThroughAt
    }) {
        return TimelineSelection(
            spanID: entries[containingIndex].span.id,
            timestamp: target,
            entryIndex: containingIndex
        )
    }

    struct Endpoint {
        let date: Date
        let entryIndex: Int
    }

    var best: Endpoint?
    var bestDistance = TimeInterval.greatestFiniteMagnitude
    for index in entries.indices {
        let span = entries[index].span
        for date in [span.startedAt, span.observedThroughAt] {
            let distance = abs(date.timeIntervalSince(target))
            if distance < bestDistance {
                best = Endpoint(date: date, entryIndex: index)
                bestDistance = distance
            } else if distance == bestDistance, let current = best {
                if date < current.date || (date == current.date && index > current.entryIndex) {
                    best = Endpoint(date: date, entryIndex: index)
                }
            }
        }
    }

    guard let best else { return nil }
    return TimelineSelection(
        spanID: entries[best.entryIndex].span.id,
        timestamp: best.date,
        entryIndex: best.entryIndex
    )
}

nonisolated func clampedTimelineReferenceDate(
    requested: Date,
    entries: [TimelineEntry]
) -> Date {
    entries.reduce(requested) { partial, entry in
        max(partial, entry.span.observedThroughAt)
    }
}

nonisolated func latestTimelineSelection(in entries: [TimelineEntry]) -> TimelineSelection? {
    guard let latestObservation = entries.map(\.span.observedThroughAt).max() else {
        return nil
    }
    return resolveTimelineSelection(entries: entries, target: latestObservation)
}

nonisolated func adjacentTimelineSelection(
    in entries: [TimelineEntry],
    excludingSpanID: UUID?,
    from timestamp: Date,
    rewinding: Bool
) -> TimelineSelection? {
    var best: TimelineSelection?

    for index in entries.indices where entries[index].span.id != excludingSpanID {
        let span = entries[index].span
        let earlier = min(span.startedAt, span.observedThroughAt)
        let later = max(span.startedAt, span.observedThroughAt)
        let candidateTimestamp: Date
        if rewinding {
            guard earlier < timestamp else { continue }
            candidateTimestamp = later < timestamp ? later : earlier
        } else {
            guard later > timestamp else { continue }
            candidateTimestamp = earlier > timestamp ? earlier : later
        }

        let candidate = TimelineSelection(
            spanID: span.id,
            timestamp: candidateTimestamp,
            entryIndex: index
        )
        guard let currentBest = best else {
            best = candidate
            continue
        }

        let isCloser = rewinding
            ? candidate.timestamp > currentBest.timestamp
            : candidate.timestamp < currentBest.timestamp
        if isCloser
            || (candidate.timestamp == currentBest.timestamp
                && candidate.entryIndex > currentBest.entryIndex) {
            best = candidate
        }
    }

    return best
}

nonisolated func preservingTimelineSelection(
    in entries: [TimelineEntry],
    preferredSpanID: UUID?,
    target: Date,
    preferLatestWhenMissing: Bool
) -> TimelineSelection? {
    if let preferredSpanID,
       let index = entries.indices.first(where: { entries[$0].span.id == preferredSpanID }) {
        let span = entries[index].span
        return TimelineSelection(
            spanID: preferredSpanID,
            timestamp: min(max(target, span.startedAt), span.observedThroughAt),
            entryIndex: index
        )
    }
    if preferLatestWhenMissing {
        return latestTimelineSelection(in: entries)
    }
    return resolveTimelineSelection(entries: entries, target: target)
}

nonisolated func timelinePrefetchFrames(
    entries: [TimelineEntry],
    selectedIndex: Int,
    radius: Int
) -> [StoredFrame] {
    guard entries.indices.contains(selectedIndex), radius > 0 else { return [] }
    var seenFrameIDs: Set<UUID> = [entries[selectedIndex].frame.id]
    // Nearest first, older before newer at each distance: prefetch stops when
    // the cache budget is full, so the likeliest next frames load first.
    return (1...radius).flatMap { [selectedIndex - $0, selectedIndex + $0] }.compactMap { index in
        guard entries.indices.contains(index) else { return nil }
        let frame = entries[index].frame
        return seenFrameIDs.insert(frame.id).inserted ? frame : nil
    }
}

nonisolated func timelinePrefetchProjectionKey(
    entries: [TimelineEntry],
    selectedSpanID: UUID?,
    radius: Int
) -> String {
    let position = selectedSpanID.flatMap { id in
        entries.indices.first { entries[$0].span.id == id }
    }
    return timelinePrefetchProjectionKey(entries: entries, position: position, radius: radius)
}

private nonisolated func timelinePrefetchProjectionKey(
    entries: [TimelineEntry],
    position: Int?,
    radius: Int
) -> String {
    guard let selectedIndex = position else { return "none|\(entries.count)" }
    let selectedSpanID = entries[selectedIndex].span.id
    let lowerBound = max(0, selectedIndex - max(0, radius))
    let upperBound = selectedIndex + min(entries.count - 1 - selectedIndex, max(0, radius))
    let projection = entries[lowerBound...upperBound].map { entry in
        "\(entry.span.id.uuidString):\(entry.frame.id.uuidString)"
    }
    return "\(selectedSpanID.uuidString)|\(entries.count)|\(projection.joined(separator: ","))"
}

/// Replace the rows and their index together, including on array writeback.
/// Slots store only positions. A collision never substitutes a partial ID.
nonisolated struct IndexedTimeline {
    let entries: [TimelineEntry]
    private let slots: [Int32]
    private let ordered: Bool
    private static let probeLimit = 24

    init(_ entries: [TimelineEntry]) {
        self.entries = entries
        guard entries.count >= 16, entries.count <= Int32.max else {
            slots = []
            ordered = false
            return
        }

        var capacity = 32
        while capacity < entries.count * 2 { capacity *= 2 }
        var table = [Int32](repeating: -1, count: capacity)
        var regular = true
        for i in entries.indices {
            let span = entries[i].span
            if !span.startedAt.timeIntervalSinceReferenceDate.isFinite ||
                !span.observedThroughAt.timeIntervalSinceReferenceDate.isFinite ||
                span.startedAt > span.observedThroughAt ||
                (i > 0 && entries[i - 1].span.observedThroughAt > span.startedAt) {
                regular = false
            }
            var slot = span.id.hashValue & (capacity - 1)
            for _ in 0..<Self.probeLimit {
                let previous = Int(table[slot])
                if previous < 0 {
                    table[slot] = Int32(i)
                    break
                }
                if entries[previous].span.id == span.id { break }
                slot = (slot + 1) & (capacity - 1)
            }
        }
        slots = table
        ordered = regular
    }

    func position(of id: UUID?) -> Int? {
        guard let id else { return nil }
        if !slots.isEmpty {
            var slot = id.hashValue & (slots.count - 1)
            for _ in 0..<Self.probeLimit {
                let i = Int(slots[slot])
                guard i >= 0 else { return nil }
                if entries[i].span.id == id { return i }
                slot = (slot + 1) & (slots.count - 1)
            }
        }
        return entries.indices.first { entries[$0].span.id == id }
    }

    // In non-overlapping histories the interleaved starts and ends are sorted.
    // Upper bound selects the later row at a shared endpoint.
    private func endpoint(_ i: Int) -> Date {
        let span = entries[i / 2].span
        return i.isMultiple(of: 2) ? span.startedAt : span.observedThroughAt
    }

    private func boundary(_ target: Date, includingEqual: Bool) -> Int {
        var low = 0
        var high = entries.count * 2
        while low < high {
            let mid = (low + high) / 2
            let date = endpoint(mid)
            if date < target || (includingEqual && date == target) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    func nearest(_ target: Date) -> TimelineSelection? {
        guard ordered, target.timeIntervalSinceReferenceDate.isFinite else {
            return resolveTimelineSelection(entries: entries, target: target)
        }
        let next = boundary(target, includingEqual: true)
        if !next.isMultiple(of: 2) {
            return selection(next / 2, at: target)
        }
        if next > 0 && (next == entries.count * 2 ||
            target.timeIntervalSince(endpoint(next - 1)) <= endpoint(next).timeIntervalSince(target)) {
            return selection(next / 2 - 1, at: endpoint(next - 1))
        }
        let date = endpoint(next)
        return selection((boundary(date, includingEqual: true) - 1) / 2, at: date)
    }

    func adjacent(excluding id: UUID?, from time: Date, rewinding: Bool) -> TimelineSelection? {
        guard ordered, time.timeIntervalSinceReferenceDate.isFinite else {
            return adjacentTimelineSelection(in: entries, excludingSpanID: id, from: time, rewinding: rewinding)
        }
        var cursor = boundary(time, includingEqual: !rewinding)
        if rewinding { cursor -= 1 }
        while cursor >= 0 && cursor < entries.count * 2 {
            let date = endpoint(cursor)
            // For equal endpoints both directions prefer the later eligible row.
            let last = rewinding ? cursor : boundary(date, includingEqual: true) - 1
            var i = last
            while i >= 0 && endpoint(i) == date {
                if entries[i / 2].span.id != id { return selection(i / 2, at: date) }
                i -= 1
            }
            cursor = rewinding ? i : last + 1
        }
        return nil
    }

    private func selection(_ index: Int, at date: Date) -> TimelineSelection {
        TimelineSelection(spanID: entries[index].span.id, timestamp: date, entryIndex: index)
    }
}

@Observable
@MainActor
class OverlayViewModel {
    private struct SearchRequest: Equatable {
        let query: String
        let scope: SearchTimeScope
    }

    /// Only queries that scan every cached frame's text wait for typing to
    /// pause; index-backed queries run on each keystroke.
    private static let searchDebounceDelay: Duration = .milliseconds(220)
    /// Results usually arrive well within this, so a quick query never
    /// flashes a loading state between keystrokes.
    private static let searchLoadingIndicatorDelay: Duration = .milliseconds(150)
    private static let fullImagePrefetchRadius = 3

    private(set) var selectedTimestamp: Date
    private(set) var selectedSpanID: UUID?
    var presentedFrame: StoredFrame?
    private var timeline: IndexedTimeline
    var timelineEntries: [TimelineEntry] { timeline.entries }
    /// Static decoration for the active display snapshot. Scrubbing and search
    /// must not rebuild landmarks by scanning the entire timeline on each redraw.
    private(set) var timelineMarkers: [TimelineMarker] = []
    private(set) var timelineZoneFills: [TimelineZoneFill] = []
    /// Full repository snapshot protected by the overlay's payload lease.
    /// Display switching and search are projections of this immutable set.
    private let leasedTimelineEntries: [TimelineEntry]
    let frameBuffer: FrameBuffer
    let recentTimelineWindow: TimeInterval
    let rewindHistoryOption: RewindHistoryOption
    /// Immutable wall-clock snapshot used for retention and search semantics.
    let semanticReferenceDate: Date
    /// Drawable range end, clamped forward only so future/rollback spans remain visible.
    private(set) var timelineReferenceDate: Date
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    let availableDisplays: [DisplayInfo]
    private(set) var activeDisplay: DisplayInfo?
    private let primaryDisplayID: UUID?

    var isSearching = false
    var searchQuery = ""
    var searchTimeScope: SearchTimeScope = .all
    /// A request to the native focus owner, not a mirror of first-responder state.
    private(set) var searchFocusRequest = 0
    private var searchTimeline = IndexedTimeline([])
    var searchResults: [TimelineEntry] {
        get { searchTimeline.entries }
        set { searchTimeline = IndexedTimeline(newValue) }
    }

    private var displayedTimeline: IndexedTimeline {
        isShowingSearchResults ? searchTimeline : timeline
    }
    var isSearchPending = false
    var isSearchInProgress = false
    var searchIndexStatus: SearchIndexStatus = .empty
    private var searchDebounceTask: Task<Void, Never>?
    private var searchLoadingIndicatorTask: Task<Void, Never>?
    /// The current request has been loading longer than the indicator delay.
    private var isSearchLoadingIndicatorDue = false
    /// The last resolved request found nothing, so "No matches" stays up
    /// while the next keystroke's query is still quick.
    private var lastResolvedSearchWasEmpty = false
    /// Until the query typed since the field was empty first resolves, the
    /// timeline stays on screen instead of an empty result set.
    private var hasResolvedSearchSinceQueryStarted = false
    private var searchTask: Task<Void, Never>?
    private var imagePrefetchTask: Task<Void, Never>?
    /// Pixel bounds the preview draws frames into; prefetch decodes at this size.
    @ObservationIgnored private(set) var previewFittingPixelSize: CGSize = .zero
    private var resolvedSearchRequest: SearchRequest?
    /// The request whose cache query failed. Distinct from a resolved empty
    /// result so the UI can show a retryable error instead of "No matches".
    private var failedSearchRequest: SearchRequest?
    var isTextGrabActive = false
    private var cancelTextGrabHandler: (() -> Void)?

    var saveToast: OverlayToast?
    private var saveToastTask: Task<Void, Never>?
    private var screenshotSaveTasks: [UUID: Task<Void, Never>] = [:]
    private var acceptsScreenshotSaves = true

    /// Tracks whether ⌘ is currently held inside the overlay window. The
    /// modifier-flag monitor in OverlayWindowController writes here so the
    /// instructions pill and selection drag handler can switch between the
    /// user's default drag action and the alternate action.
    var isCommandHeld: Bool = false

    /// Set true by the "Save Region…" menu item so the very next drag
    /// performs a region screenshot regardless of the user's default drag
    /// action. The drag handler clears it after consuming, so this is one-shot.
    var isRegionScreenshotArmed: Bool = false

    var hasSearchQuery: Bool {
        !normalisedSearchQuery.isEmpty
    }

    var isSearchLoading: Bool {
        isSearchPending || isSearchInProgress
    }

    var isSearchLoadingIndicatorVisible: Bool {
        isSearchLoading && isSearchLoadingIndicatorDue
    }

    var shouldShowSearchingState: Bool {
        isSearching && hasSearchQuery && isSearchLoadingIndicatorVisible
    }

    var shouldShowNoSearchResults: Bool {
        guard isSearching, hasSearchQuery, searchResults.isEmpty else { return false }
        if isSearchLoading {
            return !isSearchLoadingIndicatorDue && lastResolvedSearchWasEmpty
        }
        return resolvedSearchRequest == currentSearchRequest
    }

    var shouldShowSearchFailure: Bool {
        isSearching
            && hasSearchQuery
            && !isSearchLoading
            && failedSearchRequest == currentSearchRequest
    }

    /// Deliberate retry of the currently failed search, bypassing debounce.
    func retrySearch() {
        guard failedSearchRequest != nil else { return }
        performSearch(immediately: true)
    }

    var selectedIndex: Int {
        get {
            displayedTimeline.position(of: selectedSpanID) ?? 0
        }
        set {
            guard let entry = displayedEntries[safe: newValue] else { return }
            let timestamp = min(max(selectedTimestamp, entry.span.startedAt), entry.span.observedThroughAt)
            select(spanID: entry.span.id, timestamp: timestamp)
        }
    }

    var selectedFramePrefetchKey: String {
        timelinePrefetchProjectionKey(
            entries: displayedEntries,
            position: displayedTimeline.position(of: selectedSpanID),
            radius: Self.fullImagePrefetchRadius
        )
    }

    var displayedEntries: [TimelineEntry] {
        displayedTimeline.entries
    }

    private var isShowingSearchResults: Bool {
        guard isSearching, hasSearchQuery else { return false }
        return hasResolvedSearchSinceQueryStarted || isSearchLoadingIndicatorVisible || !isSearchLoading
    }

    var displayedFrameCount: Int {
        displayedEntries.count
    }

    var canMoveLeft: Bool {
        displayedFrameCount > 0 && selectedIndex > 0
    }

    var canMoveRight: Bool {
        displayedFrameCount > 0 && selectedIndex < displayedFrameCount - 1
    }

    var currentEntry: TimelineEntry? {
        guard let index = displayedTimeline.position(of: selectedSpanID) else { return nil }
        return displayedEntries[index]
    }

    var currentFrame: StoredFrame? {
        currentEntry?.frame
    }

    var currentExportSelection: OverlayFrameExportSelection? {
        currentFrame.map { OverlayFrameExportSelection(frame: $0, timestamp: selectedTimestamp) }
    }

    var accessibilityTimelineValue: String {
        guard currentEntry != nil else { return "No timeline spans" }
        let ordinal = selectedIndex + 1
        let relative = formatRelativeTime(selectedTimestamp, now: timelineReferenceDate)
        let selectedTime = selectedTimestamp.formatted(date: .abbreviated, time: .standard)
        return "Span \(ordinal) of \(displayedFrameCount), \(relative), selected time \(selectedTime)"
    }

    var hasRetainedFrames: Bool {
        frameBuffer.frameCount > 0
    }

    var hasAnyFrames: Bool {
        !timelineEntries.isEmpty || hasRetainedFrames
    }

    init(
        timelineEntries: [TimelineEntry],
        leasedTimelineEntries: [TimelineEntry]? = nil,
        frameBuffer: FrameBuffer,
        recentTimelineWindow: TimeInterval,
        rewindHistoryOption: RewindHistoryOption,
        availableDisplays: [DisplayInfo],
        activeDisplay: DisplayInfo?,
        primaryDisplayID: UUID?,
        timelineReferenceDate: Date = Date(),
        onDismiss: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.timeline = IndexedTimeline(timelineEntries)
        self.leasedTimelineEntries = leasedTimelineEntries ?? frameBuffer.getTimelineEntries()
        self.frameBuffer = frameBuffer
        self.recentTimelineWindow = recentTimelineWindow
        self.rewindHistoryOption = rewindHistoryOption
        self.semanticReferenceDate = timelineReferenceDate
        let resolvedReferenceDate = clampedTimelineReferenceDate(
            requested: timelineReferenceDate,
            entries: timelineEntries
        )
        self.timelineReferenceDate = resolvedReferenceDate
        self.availableDisplays = availableDisplays
        self.activeDisplay = activeDisplay
        self.primaryDisplayID = primaryDisplayID
        self.onDismiss = onDismiss
        self.onOpenSettings = onOpenSettings
        if let latest = latestTimelineSelection(in: timelineEntries) {
            self.selectedTimestamp = latest.timestamp
            self.selectedSpanID = latest.spanID
        } else {
            self.selectedTimestamp = resolvedReferenceDate
            self.selectedSpanID = nil
        }
        refreshTimelineDecoration()
    }

    private func refreshTimelineDecoration() {
        timelineMarkers = timelineLandmarkMarkers(
            entries: timelineEntries,
            recentWindow: recentTimelineWindow,
            now: timelineReferenceDate
        )
        let borderPosition = timelineMarkers.first { $0.targetAge == recentTimelineWindow }?.position
            ?? resolveTimelineMarkerPosition(
                entries: timelineEntries,
                targetAge: recentTimelineWindow,
                now: timelineReferenceDate
            )
        timelineZoneFills = timelineColourSegments(
            entries: timelineEntries,
            borderPosition: borderPosition
        )
    }

    func toggleSearch() {
        if isSearching {
            clearSearch()
        } else {
            focusSearch()
        }
    }

    func focusSearch() {
        if !isSearching {
            isSearching = true
        }
        searchFocusRequest += 1
    }

    func clearSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        cancelSearchLoadingIndicator()
        lastResolvedSearchWasEmpty = false
        hasResolvedSearchSinceQueryStarted = false
        searchTask?.cancel()
        searchTask = nil
        imagePrefetchTask?.cancel()
        imagePrefetchTask = nil
        isSearching = false
        searchQuery = ""
        searchResults = []
        isSearchPending = false
        isSearchInProgress = false
        resolvedSearchRequest = nil
        failedSearchRequest = nil
        selectLatest(in: timelineEntries)
    }

    func setTextGrabCancellationHandler(_ handler: (() -> Void)?) {
        cancelTextGrabHandler = handler
    }

    @discardableResult
    func cancelTextGrabIfNeeded() -> Bool {
        guard isTextGrabActive else { return false }
        cancelTextGrabHandler?()
        return true
    }

    func refreshIndexStatus() async {
        let previousIndexedFrames = searchIndexStatus.indexedFrames
        let status = await frameBuffer.searchIndexStatus()
        searchIndexStatus = status

        guard isSearching, hasSearchQuery else { return }
        guard !isSearchLoading else { return }
        guard status.indexedFrames != previousIndexedFrames else { return }

        performSearch(immediately: true)
    }

    func performSearch(immediately: Bool = false) {
        guard isSearching else { return }

        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        searchTask?.cancel()
        searchTask = nil

        cancelSearchLoadingIndicator()

        guard let request = currentSearchRequest else {
            lastResolvedSearchWasEmpty = false
            hasResolvedSearchSinceQueryStarted = false
            searchResults = []
            isSearchPending = false
            isSearchInProgress = false
            resolvedSearchRequest = nil
            failedSearchRequest = nil
            reconcileSelection(in: displayedEntries, preferLatestWhenMissing: true)
            return
        }

        resolvedSearchRequest = nil
        failedSearchRequest = nil
        searchLoadingIndicatorTask = Task { [weak self] in
            try? await Task.sleep(for: Self.searchLoadingIndicatorDelay)
            guard !Task.isCancelled else { return }
            self?.isSearchLoadingIndicatorDue = true
        }

        if immediately || !TextCache.requiresTextScan(request.query) {
            beginSearch(for: request)
            return
        }

        isSearchPending = true
        isSearchInProgress = false

        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDebounceDelay)
            guard !Task.isCancelled else { return }

            self?.resumeDebouncedSearch(for: request)
        }
    }

    func moveLeft() {
        guard ensureDisplayedSelection() else { return }
        let previousIndex = selectedIndex - 1
        guard let entry = displayedEntries[safe: previousIndex] else { return }
        select(spanID: entry.span.id, timestamp: entry.span.observedThroughAt)
    }

    func moveRight() {
        guard ensureDisplayedSelection() else { return }
        let nextIndex = selectedIndex + 1
        guard let entry = displayedEntries[safe: nextIndex] else { return }
        select(spanID: entry.span.id, timestamp: entry.span.startedAt)
    }

    func jumpLeft() {
        guard ensureDisplayedSelection() else { return }
        setSelectedTimestamp(selectedTimestamp.addingTimeInterval(-10))
    }

    func jumpRight() {
        guard ensureDisplayedSelection() else { return }
        setSelectedTimestamp(selectedTimestamp.addingTimeInterval(10))
    }

    func goToStart() {
        guard let oldestIndex = displayedEntries.indices.min(by: {
            displayedEntries[$0].span.startedAt < displayedEntries[$1].span.startedAt
        }) else { return }
        let oldest = displayedEntries[oldestIndex]
        select(spanID: oldest.span.id, timestamp: oldest.span.startedAt)
    }

    func goToEnd() {
        selectLatest(in: displayedEntries)
    }

    func cycleDisplay(forward: Bool) {
        guard availableDisplays.count > 1 else { return }
        let activeID = activeDisplay?.id
        let currentIndex = availableDisplays.firstIndex { $0.id == activeID } ?? 0
        let step = forward ? 1 : -1
        let count = availableDisplays.count
        let nextIndex = ((currentIndex + step) % count + count) % count
        switchDisplay(to: availableDisplays[nextIndex])
    }

    func switchDisplay(to display: DisplayInfo) {
        guard display.id != activeDisplay?.id else { return }
        let newEntries = frameBuffer.filteredTimelineEntries(
            from: leasedTimelineEntries,
            recentWindow: recentTimelineWindow,
            maximumAge: rewindHistoryOption.duration,
            displayID: display.id,
            includeLegacyFrames: display.id == primaryDisplayID,
            now: semanticReferenceDate
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            clearSearch()
            activeDisplay = display
            timeline = IndexedTimeline(newEntries)
            timelineReferenceDate = clampedTimelineReferenceDate(
                requested: semanticReferenceDate,
                entries: newEntries
            )
            refreshTimelineDecoration()
            selectLatest(in: newEntries)
            presentedFrame = nil
        }
    }

    func prefetchImagesNearSelection() {
        imagePrefetchTask?.cancel()
        imagePrefetchTask = nil

        guard ensureDisplayedSelection() else { return }

        let framesToPrefetch = timelinePrefetchFrames(
            entries: displayedEntries,
            selectedIndex: selectedIndex,
            radius: Self.fullImagePrefetchRadius
        )
        let fittingPixelSize = previewFittingPixelSize
        guard !framesToPrefetch.isEmpty, fittingPixelSize.width >= 1, fittingPixelSize.height >= 1 else { return }

        let buffer = frameBuffer
        let selectedFrame = currentFrame
        imagePrefetchTask = Task(priority: .utility) {
            await buffer.prefetchPreviewImages(
                for: framesToPrefetch,
                keeping: selectedFrame,
                fittingPixelSize: fittingPixelSize
            )
        }
    }

    /// Called by the preview once it knows its size, and again when it changes.
    func setPreviewFittingPixelSize(_ size: CGSize) {
        guard size != previewFittingPixelSize else { return }
        previewFittingPixelSize = size
        prefetchImagesNearSelection()
    }

    func scrollBy(_ delta: CGFloat) {
        guard delta.isFinite, delta != 0 else { return }
        guard ensureDisplayedSelection() else { return }

        // Scrolling navigates logical timeline entries rather than elapsed
        // seconds. Hybrid history is deliberately sparse on disk, so moving a
        // second at a time can repeatedly resolve to the same real endpoint
        // and appear to stop. Entry navigation always makes visible progress
        // when an older or newer item exists.
        guard let selection = displayedTimeline.adjacent(
                  excluding: selectedSpanID,
                  from: selectedTimestamp,
                  rewinding: delta > 0
              ) else { return }
        select(spanID: selection.spanID, timestamp: selection.timestamp)
    }

    var canSaveCurrentFrame: Bool {
        currentFrame != nil
    }

    func openSettings() {
        onDismiss()
        onOpenSettings()
    }

    func saveCurrentFrameToScreenshotsLocation() {
        guard let exportSelection = currentExportSelection else { return }
        let buffer = frameBuffer
        performScreenshotSave(operationName: "current frame") { destinations in
            var savedURL: URL? = nil
            if destinations.toFolder {
                savedURL = try await buffer.saveFrameToScreenshotsLocation(
                    exportSelection.frame,
                    timestamp: exportSelection.timestamp
                )
            }
            if destinations.toClipboard {
                let image = try await buffer.getFullImage(for: exportSelection.frame)
                Self.copyImageToClipboard(image)
            }
            return savedURL
        }
    }

    /// Save a region cropped from the displayed frame. Called by the
    /// drag-to-region path when ⌘ is held during the drag.
    func saveCroppedScreenshot(image: CGImage) {
        let logicalTimestamp = selectedTimestamp
        let buffer = frameBuffer
        performScreenshotSave(operationName: "cropped region") { destinations in
            var savedURL: URL? = nil
            if destinations.toFolder {
                savedURL = try await buffer.saveCroppedImageToScreenshotsLocation(
                    image,
                    timestamp: logicalTimestamp
                )
            }
            if destinations.toClipboard {
                Self.copyImageToClipboard(image)
            }
            return savedURL
        }
    }

    private func performScreenshotSave(
        operationName: String,
        operation: @escaping (_ destinations: SaveDestinations) async throws -> URL?
    ) {
        guard acceptsScreenshotSaves else { return }
        let destinations = currentSaveDestinations()
        let operationID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { screenshotSaveTasks[operationID] = nil }
            do {
                let savedURL = try await operation(destinations)
                playSavedSoundIfNeeded()
                showSaveToast(makeSuccessToast(savedURL: savedURL, destinations: destinations))
                markQualityInfoPendingIfNeeded()
            } catch {
                overlayViewLogger.error(
                    "Failed screenshot save (\(operationName, privacy: .public)): \(error.localizedDescription, privacy: .private)"
                )
                showSaveToast(makeErrorToast(error))
            }
        }
        screenshotSaveTasks[operationID] = task
    }

    /// Prevents new save work from starting once overlay teardown begins.
    /// The controller keeps the overlay payload lease alive until
    /// `waitForPendingScreenshotSaves()` returns, so a suspended export cannot
    /// lose its volatile JPEG to dismissal or memory-pressure trimming.
    func prepareForDismissal() {
        acceptsScreenshotSaves = false
        clearSearch()
    }

    func waitForPendingScreenshotSaves() async {
        let tasks = Array(screenshotSaveTasks.values)
        for task in tasks {
            await task.value
        }
    }

    private struct SaveDestinations {
        var toFolder: Bool
        var toClipboard: Bool
    }

    /// Resolve the user's chosen save destinations. If both toggles end up
    /// off (which the Settings UI prevents but UserDefaults could still
    /// reach via direct edits), force folder back on so a save attempt is
    /// never silently dropped.
    private func currentSaveDestinations() -> SaveDestinations {
        let defaults = UserDefaults.standard
        let toFolder = defaults.object(forKey: AppStorageKey.screenshotSaveToFolder) as? Bool
            ?? AppStorageDefault.screenshotSaveToFolder
        let toClipboard = defaults.object(forKey: AppStorageKey.screenshotSaveToClipboard) as? Bool
            ?? AppStorageDefault.screenshotSaveToClipboard
        if !toFolder && !toClipboard {
            return SaveDestinations(toFolder: true, toClipboard: false)
        }
        return SaveDestinations(toFolder: toFolder, toClipboard: toClipboard)
    }

    private static func copyImageToClipboard(_ image: CGImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        pasteboard.writeObjects([nsImage])
    }

    private func makeSuccessToast(savedURL: URL?, destinations: SaveDestinations) -> OverlayToast {
        let title: String
        let detail: String?
        let revealURL: URL?

        if destinations.toFolder && destinations.toClipboard, let savedURL {
            title = "Saved & copied"
            detail = savedURL.lastPathComponent
            revealURL = savedURL
        } else if destinations.toFolder, let savedURL {
            title = savedToastTitle(for: savedURL)
            detail = savedURL.lastPathComponent
            revealURL = savedURL
        } else if destinations.toClipboard {
            title = "Copied to clipboard"
            detail = nil
            revealURL = nil
        } else {
            title = "Saved"
            detail = nil
            revealURL = nil
        }

        return OverlayToast(
            icon: "checkmark.circle.fill",
            title: title,
            detail: detail,
            style: .success,
            revealURL: revealURL
        )
    }

    private func makeErrorToast(_ error: Error) -> OverlayToast {
        OverlayToast(
            icon: "exclamationmark.triangle.fill",
            title: "Couldn\u{2019}t save screenshot",
            detail: error.localizedDescription,
            style: .error,
            revealURL: nil
        )
    }

    /// Show a transient instructional banner in the toast slot. Used by
    /// region-arming so the user knows what to do next.
    func showInfoToast(icon: String, title: String, dismissAfter: TimeInterval = 4) {
        let toast = OverlayToast(
            icon: icon,
            title: title,
            detail: nil,
            style: .info,
            revealURL: nil
        )
        saveToastTask?.cancel()
        saveToast = toast
        saveToastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(dismissAfter))
            guard !Task.isCancelled else { return }
            saveToast = nil
        }
    }

    /// Triggered by the "Save Region…" menu item: the next drag captures a region
    /// screenshot regardless of the user's default drag action.
    func armRegionScreenshot() {
        isRegionScreenshotArmed = true
        let defaults = UserDefaults.standard
        let hintCount = defaults.integer(forKey: AppStorageKey.regionScreenshotShortcutHintCount)
        let title: String
        if hintCount < 2 {
            title = "Drag to capture a screenshot region."
            defaults.set(hintCount + 1, forKey: AppStorageKey.regionScreenshotShortcutHintCount)
        } else {
            title = "Drag to capture."
        }
        showInfoToast(
            icon: "rectangle.dashed",
            title: title
        )
    }

    func disarmRegionScreenshot() {
        isRegionScreenshotArmed = false
    }

    /// Toast title for a successful save. Prefers "Saved to <FolderName>"
    /// when the folder name is short and looks like a normal directory name;
    /// falls back to plain "Saved" so we never overflow the toast width.
    private func savedToastTitle(for url: URL) -> String {
        let folderName = url.deletingLastPathComponent().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(.whitespaces).union(CharacterSet(charactersIn: "-_."))
        let isFriendly =
            !folderName.isEmpty
            && folderName.count <= 14
            && folderName.unicodeScalars.allSatisfy { allowed.contains($0) }
        return isFriendly ? "Saved to \(folderName)" : "Saved"
    }

    private func showSaveToast(_ toast: OverlayToast) {
        saveToastTask?.cancel()
        saveToast = toast
        saveToastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(toast.isError ? 4 : 2.5))
            guard !Task.isCancelled else { return }
            saveToast = nil
        }
    }

    func revealSavedFile(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        deferQualityInfoUntilLaterIfPending()
        onDismiss()
    }

    /// Set true on the first successful save when the user hasn't yet seen
    /// the quality info. The window controller reads and clears this on
    /// hideOverlay so the NSAlert can present *after* the overlay window
    /// has gone — avoiding the z-order trap (overlay sits at .statusBar+1
    /// while NSAlert defaults to .modalPanel) and the keyDown monitor
    /// stealing the alert's Enter.
    var shouldShowQualityInfoOnDismiss: Bool = false

    /// Mark that the quality alert should fire after this overlay session
    /// closes. Idempotent: a second mark in the same session is harmless.
    /// Setting hasSeen here (not after the alert dismisses) keeps a forced
    /// quit between save and overlay-close from re-prompting next time.
    private func markQualityInfoPendingIfNeeded() {
        let defaults = UserDefaults.standard
        let hasSeen = defaults.bool(forKey: AppStorageKey.hasSeenSaveQualityInfo)
        guard !hasSeen else { return }
        defaults.set(true, forKey: AppStorageKey.hasSeenSaveQualityInfo)
        shouldShowQualityInfoOnDismiss = true
    }

    private func deferQualityInfoUntilLaterIfPending() {
        guard shouldShowQualityInfoOnDismiss else { return }
        shouldShowQualityInfoOnDismiss = false
        UserDefaults.standard.set(false, forKey: AppStorageKey.hasSeenSaveQualityInfo)
    }

    private func playSavedSoundIfNeeded() {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: AppStorageKey.saveScreenshotSoundEnabled) as? Bool
            ?? AppStorageDefault.saveScreenshotSoundEnabled
        guard enabled else { return }
        ScreenshotSound.play()
    }

    func setPresentedFrame(_ frame: StoredFrame?) {
        // A late load must not restore a backdrop once search shows nothing.
        guard frame == nil || !displayedEntries.isEmpty else { return }
        guard presentedFrame?.id != frame?.id else { return }
        presentedFrame = frame
    }

    private var normalisedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentSearchRequest: SearchRequest? {
        guard hasSearchQuery else { return nil }
        return SearchRequest(query: normalisedSearchQuery, scope: searchTimeScope)
    }

    /// Also called once a search resolves, so no indicator task outlives it.
    private func cancelSearchLoadingIndicator() {
        searchLoadingIndicatorTask?.cancel()
        searchLoadingIndicatorTask = nil
        isSearchLoadingIndicatorDue = false
    }

    private func resumeDebouncedSearch(for request: SearchRequest) {
        guard isSearching else { return }
        guard currentSearchRequest == request else { return }
        beginSearch(for: request)
    }

    private func beginSearch(for request: SearchRequest) {
        overlayViewLogger.info("Starting index-only search")

        isSearchPending = false
        isSearchInProgress = true

        let searchCutoff = request.scope.cutoff(
            using: rewindHistoryOption,
            from: semanticReferenceDate
        )
        let cache = frameBuffer.textCache
        let activeDisplayID = activeDisplay?.id
        let includeLegacy = activeDisplay?.id == primaryDisplayID
        let leasedEntries = leasedTimelineEntries

        // The diagnostic message is content-free: scope enum, whether an
        // active display filter applied, and counts at each boundary. Query
        // text, OCR content, and paths are never logged.
        let searchScopeLabel = request.scope.rawValue
        let hasActiveDisplay = activeDisplayID != nil

        searchTask = Task {
            let startedAt = ProcessInfo.processInfo.systemUptime
            let matchedIDs: Set<UUID>
            do {
                // The leased snapshot, not an arbitrary database cap, defines
                // the result set and its order. Filtering happens below
                // because one physical frame can represent several logical
                // timeline spans, and only span bounds define scope.
                matchedIDs = try await cache.searchFrameIDs(matching: request.query)
            } catch is CancellationError {
                return
            } catch {
                let cacheMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
                let sqliteCode = (error as? TextCacheError)?.sqliteResultCode.map { String($0) } ?? "none"
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    searchResults = []
                    isSearchInProgress = false
                    resolvedSearchRequest = nil
                    lastResolvedSearchWasEmpty = false
                    hasResolvedSearchSinceQueryStarted = true
                    failedSearchRequest = request
                    cancelSearchLoadingIndicator()
                    frameBuffer.logSearchDiagnostics(
                        "outcome=failed scope=\(searchScopeLabel) activeDisplay=\(hasActiveDisplay) cacheMs=\(cacheMilliseconds) sqliteCode=\(sqliteCode)"
                    )
                }
                return
            }

            guard !Task.isCancelled else { return }

            // Includes actor queueing and SQL, not just SQLite execution time.
            let cacheFinishedAt = ProcessInfo.processInfo.systemUptime
            let cacheMilliseconds = Int((cacheFinishedAt - startedAt) * 1_000)
            let leasedMatches = leasedEntries.filter { matchedIDs.contains($0.frame.id) }
            var timeDropped = 0
            var displayDropped = 0
            let results = leasedMatches.filter { entry in
                if let searchCutoff, entry.span.observedThroughAt < searchCutoff {
                    timeDropped += 1
                    return false
                }
                if let activeDisplayID {
                    if let entryDisplayID = entry.span.displayID {
                        if entryDisplayID != activeDisplayID {
                            displayDropped += 1
                            return false
                        }
                    } else if !includeLegacy {
                        displayDropped += 1
                        return false
                    }
                }
                return true
            }

            guard !Task.isCancelled else { return }

            let finalResults = results
            let indexHitCount = matchedIDs.count
            let leasedMatchCount = leasedMatches.count
            let unleasedHits = matchedIDs.count - Set(leasedMatches.map(\.frame.id)).count
            let filterMilliseconds = Int((ProcessInfo.processInfo.systemUptime - cacheFinishedAt) * 1_000)
            let timeDropCount = timeDropped
            let displayDropCount = displayDropped
            await MainActor.run {
                if !Task.isCancelled {
                    let previousSpanID = selectedSpanID
                    let previousTimestamp = selectedTimestamp
                    searchResults = finalResults
                    isSearchInProgress = false
                    resolvedSearchRequest = request
                    lastResolvedSearchWasEmpty = finalResults.isEmpty
                    hasResolvedSearchSinceQueryStarted = true
                    cancelSearchLoadingIndicator()
                    frameBuffer.logSearchDiagnostics(
                        "outcome=ok scope=\(searchScopeLabel) activeDisplay=\(hasActiveDisplay) indexHits=\(indexHitCount) leasedMatches=\(leasedMatchCount) filteredMatches=\(finalResults.count) unleasedHits=\(unleasedHits) timeDropped=\(timeDropCount) displayDropped=\(displayDropCount) cacheMs=\(cacheMilliseconds) filterMs=\(filterMilliseconds)"
                    )
                    reconcileSelection(
                        in: finalResults,
                        preferredSpanID: previousSpanID,
                        target: previousTimestamp,
                        preferLatestWhenMissing: false
                    )
                }
            }
        }
    }

    func setSelectedTimestamp(_ timestamp: Date) {
        guard let selection = displayedTimeline.nearest(timestamp) else {
            selectedSpanID = nil
            selectedTimestamp = timelineReferenceDate
            return
        }
        selectedSpanID = selection.spanID
        selectedTimestamp = selection.timestamp
    }

    private func select(spanID: UUID, timestamp: Date) {
        guard let index = displayedTimeline.position(of: spanID) else {
            setSelectedTimestamp(timestamp)
            return
        }
        let entry = displayedEntries[index]
        selectedSpanID = spanID
        selectedTimestamp = min(max(timestamp, entry.span.startedAt), entry.span.observedThroughAt)
    }

    private func selectLatest(in entries: [TimelineEntry]) {
        guard let selection = latestTimelineSelection(in: entries) else {
            selectedSpanID = nil
            selectedTimestamp = timelineReferenceDate
            return
        }
        selectedSpanID = selection.spanID
        selectedTimestamp = selection.timestamp
    }

    private func reconcileSelection(
        in entries: [TimelineEntry],
        preferredSpanID: UUID? = nil,
        target: Date? = nil,
        preferLatestWhenMissing: Bool
    ) {
        guard let selection = preservingTimelineSelection(
            in: entries,
            preferredSpanID: preferredSpanID ?? selectedSpanID,
            target: target ?? selectedTimestamp,
            preferLatestWhenMissing: preferLatestWhenMissing
        ) else {
            selectedSpanID = nil
            selectedTimestamp = timelineReferenceDate
            return
        }
        selectedSpanID = selection.spanID
        selectedTimestamp = selection.timestamp
    }

    private func ensureDisplayedSelection() -> Bool {
        // Search intentionally shows an empty result projection while its
        // first request is pending. Preserve the authoritative selection so a
        // matching logical span can be restored when results arrive.
        guard displayedFrameCount > 0 else { return false }
        if displayedTimeline.position(of: selectedSpanID) != nil {
            return true
        }
        setSelectedTimestamp(selectedTimestamp)
        return true
    }
}
