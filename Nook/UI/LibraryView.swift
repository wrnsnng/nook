import AppKit
import SwiftUI

enum LibrarySelection: Hashable {
    case live
    case note(LibraryNoteIdentity)
    /// Two or more notes. See `LibraryMultiSelection.swift`.
    case notes(Set<LibraryNoteIdentity>)
    case copies(MeetingNote.ID)
    case prep
}

extension LibraryLeaveGuard {
    /// A reload or phase change must not replace an unanswered destination.
    /// Once that decision settles, every path owes the same editor checks.
    static func decide(
        from current: LibrarySelection?,
        to requested: LibrarySelection?,
        isConfirmingMarkdown: Bool,
        hasMarkdownChanges: Bool,
        hasPersonalNotesChanges: Bool
    ) -> UnsavedEditDecision? {
        guard !isConfirmingMarkdown, requested != current else { return nil }
        return decide(
            hasMarkdownChanges: hasMarkdownChanges,
            hasPersonalNotesChanges: hasPersonalNotesChanges
        )
    }
}

/// Calendar-day ranges, not 24-hour windows. Yesterday can be 23 or 25 hours
/// across daylight-saving changes; all filtering uses the same reference day.
enum LibraryDateRange: CaseIterable, Equatable {
    case all
    case today
    case yesterday

    var title: String {
        switch self {
        case .all: "All"
        case .today: "Today"
        case .yesterday: "Yesterday"
        }
    }

    func contains(
        _ date: Date,
        relativeTo referenceDate: Date,
        calendar: Calendar
    ) -> Bool {
        switch self {
        case .all:
            return true
        case .today:
            return calendar.isDate(date, inSameDayAs: referenceDate)
        case .yesterday:
            guard let previous = calendar.date(byAdding: .day, value: -1, to: referenceDate)
            else { return false }
            return calendar.isDate(date, inSameDayAs: previous)
        }
    }

    func emptyMessage(hasSearch: Bool) -> String {
        switch (self, hasSearch) {
        case (.all, false): "No notes"
        case (.all, true): "No matching notes"
        case (.today, false): "No notes today"
        case (.today, true): "No matching notes today"
        case (.yesterday, false): "No notes yesterday"
        case (.yesterday, true): "No matching notes yesterday"
        }
    }
}

/// Which folder the note list shows. Folders are real directories inside
/// the notes folder; `all` includes the root and every folder.
enum LibraryFolderChoice: Hashable {
    case all
    case folder(String)

    var name: String? {
        if case .folder(let name) = self { return name }
        return nil
    }
}

/// A scope change must not hide the editor before its leave decision settles.
/// Keeping the old range until confirmation makes Cancel a true no-op.
struct LibraryScopeState: Equatable {
    private(set) var range: LibraryDateRange = .all
    private(set) var pendingRange: LibraryDateRange?
    private(set) var folder: LibraryFolderChoice = .all
    private(set) var pendingFolder: LibraryFolderChoice?

    var hasPendingChange: Bool { pendingRange != nil || pendingFolder != nil }

    mutating func request(_ value: LibraryDateRange, needsConfirmation: Bool) {
        if needsConfirmation {
            pendingRange = value
        } else {
            range = value
            pendingRange = nil
        }
    }

    mutating func requestFolder(_ value: LibraryFolderChoice, needsConfirmation: Bool) {
        if needsConfirmation {
            pendingFolder = value
        } else {
            folder = value
            pendingFolder = nil
        }
    }

    mutating func settle(confirmed: Bool) {
        if confirmed, let pendingRange { range = pendingRange }
        if confirmed, let pendingFolder { folder = pendingFolder }
        pendingRange = nil
        pendingFolder = nil
    }

    /// A folder renamed in Nook keeps being the one on screen. One removed
    /// anywhere widens the list back to every note, which never hides the
    /// note being edited.
    mutating func folderWasRenamed(from oldName: String, to newName: String) {
        if folder == .folder(oldName) { folder = .folder(newName) }
        if pendingFolder == .folder(oldName) { pendingFolder = .folder(newName) }
    }

    mutating func keepOnlyFolders(_ names: [String]) {
        if let name = folder.name, !names.contains(name) { folder = .all }
        if let name = pendingFolder?.name, !names.contains(name) { pendingFolder = .all }
    }

    static func visibleSelection(
        preserving selected: LibraryNoteIdentity?,
        in notes: [MeetingNote]
    ) -> LibraryNoteIdentity? {
        if let selected, notes.contains(where: { $0.libraryIdentity == selected }) {
            return selected
        }
        return notes.first?.libraryIdentity
    }
}

enum LibraryPlaceholderState: Equatable {
    case loading
    case loadFailure
    case emptyDay(LibraryDateRange)
    case emptyFolder(String)
    case noSearchMatches
    case emptyLibrary
    case noSelection

    static func choose(
        isLoading: Bool,
        hasNotes: Bool,
        range: LibraryDateRange,
        hasVisibleNotes: Bool,
        hasSearch: Bool,
        hasLoadError: Bool,
        folder: String? = nil
    ) -> Self {
        if isLoading { return .loading }
        if !hasNotes, hasLoadError { return .loadFailure }
        if range != .all, !hasVisibleNotes { return .emptyDay(range) }
        if let folder, !hasSearch, !hasVisibleNotes { return .emptyFolder(folder) }
        if hasSearch, !hasVisibleNotes { return .noSearchMatches }
        return hasNotes ? .noSelection : .emptyLibrary
    }
}

/// A failed or pending folder reload can leave the previous models visible.
/// The loader reads Markdown in the notes folder and its folders, so saved
/// addresses must belong to this library before a new Ask or palette session
/// can use them.
enum LibrarySheetOwnership {
    static func matchesCurrentFolder(_ notes: [MeetingNote], directoryURL: URL) -> Bool {
        notes.allSatisfy { note in
            guard let fileURL = note.fileURL else { return true }
            return LibraryFolders.contains(fileURL, in: directoryURL)
        }
    }
}

struct LibraryNoteGroup: Identifiable {
    let title: String
    let notes: [MeetingNote]
    var id: String { title }
}

/// Which phases put the "Now" row in the sidebar and the live pane in the
/// detail column.
///
/// Lives on the phase itself, not as a private computed property on the
/// view, so both the view that decides the initial selection and the small
/// child view that renders the "Now" row (each observing the coordinator
/// independently, for the reasons explained on `MeetingPhaseObserver`) agree
/// on exactly the same phases without duplicating the switch.
extension MeetingPhase {
    var presentsLiveActivity: Bool {
        switch self {
        case .recording, .processing, .failed: true
        case .idle, .detected, .completed: false
        }
    }
}

/// The sidebar's filtering (search, date range) and day-bucketing, pulled out
/// of the view so both halves can be pinned with tests and cached without
/// rendering anything.
enum LibraryNoteGrouping {
    static func filter(
        _ notes: [MeetingNote],
        range: LibraryDateRange,
        matchingIDs: Set<LibraryNoteIdentity>?,
        folder: LibraryFolderChoice = .all,
        libraryURL: URL? = nil,
        calendar: Calendar = .current,
        referenceDate: Date = Date()
    ) -> [MeetingNote] {
        let result = notes.filter {
            range.contains($0.startedAt, relativeTo: referenceDate, calendar: calendar)
                && isInFolder($0, folder, libraryURL: libraryURL)
        }
        guard let matchingIDs else { return result }
        return result.filter { matchingIDs.contains($0.libraryIdentity) }
    }

    static func isInFolder(
        _ note: MeetingNote,
        _ folder: LibraryFolderChoice,
        libraryURL: URL?
    ) -> Bool {
        guard let name = folder.name else { return true }
        guard let file = note.fileURL, let libraryURL else { return false }
        return LibraryFolders.folderName(of: file, in: libraryURL) == name
    }

    /// Notes per folder, for the sidebar's folder rows.
    static func folderCounts(_ notes: [MeetingNote], libraryURL: URL) -> [String: Int] {
        var counts: [String: Int] = [:]
        for note in notes {
            guard let file = note.fileURL,
                  let name = LibraryFolders.folderName(of: file, in: libraryURL) else { continue }
            counts[name, default: 0] += 1
        }
        return counts
    }

    static func group(
        _ notes: [MeetingNote],
        referenceDate: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [LibraryNoteGroup] {
        var orderedTitles: [String] = []
        var values: [String: [MeetingNote]] = [:]
        for note in notes {
            let title = title(
                for: note.startedAt,
                referenceDate: referenceDate,
                calendar: calendar
            )
            if values[title] == nil {
                orderedTitles.append(title)
            }
            values[title, default: []].append(note)
        }
        return orderedTitles.map {
            LibraryNoteGroup(title: $0, notes: values[$0] ?? [])
        }
    }

    static func title(
        for date: Date,
        referenceDate: Date,
        calendar: Calendar
    ) -> String {
        if calendar.isDate(date, inSameDayAs: referenceDate) {
            return "Today"
        }
        if LibraryDateRange.yesterday.contains(date, relativeTo: referenceDate, calendar: calendar) {
            return "Yesterday"
        }
        if let currentWeek = calendar.dateInterval(
            of: .weekOfYear,
            for: referenceDate
        ), currentWeek.contains(date) {
            return "This week"
        }
        return date.formatted(
            .dateTime
                .month(.wide)
                .year()
        )
    }
}

/// What the sidebar's grouped, filtered note list was last computed from.
///
/// While a meeting records, the coordinator publishes audio level up to
/// ~12 times a second and the live transcript up to ~10 times a second.
/// `LibraryView` used to recompute this filter-and-group pass, Calendar
/// arithmetic and all, on every one of those ticks even though none of them
/// touch a note, a search match, or the clock crossing midnight. Comparing
/// this key first, and only redoing the work when it actually changes, turns
/// a tick that changes none of these into a cheap equality check instead of
/// an `O(library)` pass.
///
/// `noteCount` plus a per-note fingerprint stands in for the notes array's
/// identity: two loads that produced the same count and the same fingerprint
/// are the same library for grouping purposes, without diffing every note on
/// every comparison.
///
/// The fingerprint includes file identity and content revision as well as
/// display metadata, not just the newest modification date in the library.
/// The latest-modified-date alone
/// went stale whenever an edit's new timestamp did not change the overall
/// maximum: two saves landing in the same tick, or a volume whose
/// modification dates only carry second granularity, both leave the max
/// looking identical to the last one cached even though a note's title (say)
/// really did change. Folding every note's own identity and revision in means a change to
/// *any* note is visible, including external edits that preserve timestamps
/// and copied notes whose UUIDs collide.
struct LibraryGroupingCacheKey: Equatable {
    let noteCount: Int
    let notesFingerprint: Int
    let matchingIDs: Set<LibraryNoteIdentity>?
    let range: LibraryDateRange
    let folder: LibraryFolderChoice
    let day: Date

    init(
        notes: [MeetingNote],
        matchingIDs: Set<LibraryNoteIdentity>?,
        range: LibraryDateRange,
        folder: LibraryFolderChoice = .all,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.noteCount = notes.count
        self.notesFingerprint = Self.fingerprint(of: notes)
        self.matchingIDs = matchingIDs
        self.range = range
        self.folder = folder
        self.day = calendar.startOfDay(for: now)
    }

    /// Combined with XOR rather than folded through one running `Hasher`, so
    /// the result does not depend on the notes' order: a reload that returns
    /// the same notes in a different order must compare equal, or every
    /// reload would look like a change and defeat the cache.
    private static func fingerprint(of notes: [MeetingNote]) -> Int {
        notes.reduce(into: 0) { fingerprint, note in
            var hasher = Hasher()
            hasher.combine(note.libraryIdentity)
            hasher.combine(note.fileRevision)
            hasher.combine(note.fileModified)
            hasher.combine(note.title)
            hasher.combine(note.startedAt)
            // Transient fixtures/unsaved notes have no on-disk revision.
            if note.fileRevision == nil { hasher.combine(note) }
            fingerprint ^= hasher.finalize()
        }
    }
}

/// How much of the standing sidebar furniture is allowed to sit above the
/// meetings.
///
/// At the window's minimum height, one prep card plus five open actions
/// filled the sidebar and the first meeting note was below the fold, which
/// made the library's own contents the least visible thing in it. Three
/// actions leave room for meetings at 580 points; the rest are one click
/// away rather than gone.
enum LibrarySidebarPolicy {
    static let collapsedOpenActionLimit = 3

    /// Open actions are off the sidebar while their value is reconsidered.
    /// They are still gathered for the command palette, and still in each
    /// note's Action items.
    static let showsOpenActions = false

    static func emptySearchMessage(
        query: String,
        range: LibraryDateRange,
        isLoading: Bool,
        isSearching: Bool,
        hasVisibleNotes: Bool
    ) -> String? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !isLoading, !isSearching, !hasVisibleNotes else { return nil }
        return range.emptyMessage(hasSearch: true)
    }

    static func visibleOpenActions(
        _ entries: [OpenAction],
        showingAll: Bool
    ) -> [OpenAction] {
        guard !showingAll else { return entries }
        return Array(entries.prefix(collapsedOpenActionLimit))
    }

    /// The disclosure under the visible actions, or nil when there is nothing
    /// left to reveal and nothing gained by folding what is already short.
    static func disclosureLabel(
        pool: Int,
        visible: Int,
        showingAll: Bool
    ) -> String? {
        if showingAll {
            guard pool > collapsedOpenActionLimit else { return nil }
            return "Show fewer"
        }
        // Everything past the pool is named separately, so the count here
        // promises only what this disclosure will actually reveal.
        let hidden = pool - visible
        guard hidden > 0 else { return nil }
        return "\(hidden) more"
    }
}

/// Checkpoint completion can publish status without changing any note. Observe
/// it at the recovery section so typing in Quick Note does not invalidate the
/// entire Library just to keep the recovery controls current.
private struct LibraryDraftRecoverySection: View {
    @EnvironmentObject private var journal: DraftJournal
    @EnvironmentObject private var controller: DraftRecoveryController

    var body: some View {
        DraftRecoverySection(controller: controller, journal: journal)
    }
}

struct LibraryView: View {
    @EnvironmentObject private var store: MarkdownStore
    @EnvironmentObject private var markdownDraft: MarkdownDraftController
    @EnvironmentObject private var personalNotesDraft: PersonalNotesDraftController
    @EnvironmentObject private var prep: PrepBriefController
    @EnvironmentObject private var recovery: RecordingRecovery
    @EnvironmentObject private var shortcuts: ShortcutStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var searchController = LibrarySearchController()
    @StateObject private var openActions = OpenActionsController()
    @StateObject private var mergeWorkflow = NoteMergeWorkflow()
    @StateObject private var commandPaletteSheet = CommandPaletteSheetPresenter()
    @State private var selection: LibrarySelection?
    @State private var searchText = ""
    @State private var pendingSelection: LibrarySelection?
    @State private var showsUnsavedChangesAlert = false
    @State private var copyNotice = CopyNoticeState()
    @State private var showsAskSheet = false
    /// Answers and queued palette commands belong to the folder they opened
    /// from. A copied library can contain the same note UUIDs at new paths.
    @State private var askLibraryURL: URL?
    @State private var commandPaletteLibraryURL: URL?
    @State private var commandPaletteAskSession: LibraryAskSession?
    /// The note a second note is being merged into, when the picker shows.
    @State private var mergeTarget: MeetingNote?
    @State private var pendingMergeTarget: LibraryNoteIdentity?
    @State private var pendingMergeGeneration: Int?
    @State private var mergeTask: Task<Void, Never>?
    @State private var mergeIsStopping = false
    /// The note awaiting Trash confirmation.
    @State private var notePendingDeletion: MeetingNote?
    /// Several notes awaiting one Trash confirmation.
    @State private var notesPendingDeletion: [LibraryNoteIdentity] = []
    /// Two selected notes awaiting the merge confirmation: absorbed, target.
    @State private var mergePairPendingConfirmation: (absorbed: MeetingNote, target: MeetingNote)?
    @State private var commandPalette = CommandPalettePresentation()
    /// Sidebar scope: the whole library, today's capture, or yesterday.
    @State private var scope = LibraryScopeState()
    private var range: LibraryDateRange { scope.range }
    /// Mirrors `meeting.phase`, kept current by `MeetingPhaseObserver`. See
    /// that type for why this view reads a plain, rarely-changing `@State`
    /// value here rather than holding the coordinator itself.
    @State private var currentPhase: MeetingPhase = .idle
    /// Mirrors `meeting.localeIdentifier` through the same observer, for the
    /// recovery section's Recover action. Starts on the same fallback the
    /// coordinator itself uses until the observer first appears. Holding the
    /// coordinator here just to read this value made the whole window
    /// re-render on every meter tick (1.19.0 regression).
    @State private var currentLocaleIdentifier = Locale.current.identifier
    /// The last grouping pass's inputs, and its result. Recomputed only when
    /// `groupingCacheKey` no longer matches; see
    /// `LibraryGroupingCacheKey` for why this exists.
    @State private var groupingCacheKey: LibraryGroupingCacheKey?
    @State private var cachedFilteredNotes: [MeetingNote] = []
    @State private var cachedGroupedNotes: [LibraryNoteGroup] = []
    /// Whether the two standing sections above the meetings are open, and
    /// whether the open-actions list is showing past its cap.
    ///
    /// Remembered rather than reset per launch: at the window's minimum
    /// height one prep card and five open actions pushed every meeting below
    /// the fold, and a person who collapses them means it.
    @AppStorage("library.prepExpanded") private var prepExpanded = true
    @AppStorage("library.openActionsExpanded")
    private var openActionsExpanded = true
    @AppStorage("library.openActionsShowAll")
    private var openActionsShowAll = false
    @AppStorage("library.foldersExpanded") private var foldersExpanded = true
    /// Notes per folder, refreshed with the grouping cache rather than on
    /// every render of the sidebar.
    @State private var folderCounts: [String: Int] = [:]
    @State private var folderNameDraft = ""
    @State private var showsNewFolderAlert = false
    /// Notes waiting to move into the folder being named, when New Folder
    /// was chosen from a Move To menu.
    @State private var notesAwaitingNewFolder: [LibraryNoteIdentity] = []
    @State private var folderPendingRename: String?
    @State private var folderPendingDeletion: String?
    @State private var dropTargetFolder: String?
    /// Where each root note probably belongs, rebuilt with the grouping
    /// cache and whenever the folder list changes. Titles only, so cheap.
    @State private var folderSuggestionIndex: FolderSuggestionIndex?
    /// Bumped when a suggestion is dismissed or a note is placed by hand.
    /// The memory lives in preferences, which SwiftUI does not observe.
    @State private var folderPlacementRevision = 0

    init(
        initialNoteID: MeetingNote.ID? = nil,
        initialSelection: LibrarySelection? = nil
    ) {
        _selection = State(
            initialValue: initialSelection ?? initialNoteID.map(LibrarySelection.copies)
        )
    }

    /// The filtered notes as of the last cache refresh. See
    /// `LibraryGroupingCacheKey`.
    private var filteredNotes: [MeetingNote] { cachedFilteredNotes }

    /// The grouped notes as of the last cache refresh. See
    /// `LibraryGroupingCacheKey`.
    private var groupedNotes: [LibraryNoteGroup] { cachedGroupedNotes }

    private var selectedNote: MeetingNote? {
        guard case .note(let identity) = selection else { return nil }
        return store.note(matching: identity)
    }

    private var currentGroupingCacheKey: LibraryGroupingCacheKey {
        LibraryGroupingCacheKey(
            notes: store.notes,
            matchingIDs: searchController.matchingIDs,
            range: range,
            folder: scope.folder
        )
    }

    /// Redoes the filter-and-group pass, but only when
    /// `currentGroupingCacheKey` no longer matches what it was last computed
    /// from. Called from `.onChange(of: currentGroupingCacheKey)`, so a tick
    /// that changes none of the key's inputs never reaches this.
    private func refreshLibraryCacheIfNeeded() {
        let key = currentGroupingCacheKey
        guard key != groupingCacheKey else { return }
        groupingCacheKey = key
        let filtered = LibraryNoteGrouping.filter(
            store.notes,
            range: range,
            matchingIDs: searchController.matchingIDs,
            folder: scope.folder,
            libraryURL: store.storageURL
        )
        folderCounts = LibraryNoteGrouping.folderCounts(store.notes, libraryURL: store.storageURL)
        rebuildFolderSuggestions()
        cachedFilteredNotes = filtered
        cachedGroupedNotes = LibraryNoteGrouping.group(filtered)
    }

    private var presentsLiveActivity: Bool {
        currentPhase.presentsLiveActivity
    }

    // The body is split into three chained properties on purpose. As one
    // expression this chain exceeded the stable compiler's type-check budget
    // and only built on a newer toolchain, which AGENTS.md rule 2 forbids.
    var body: some View {
        librarySheets
    }

    /// The window itself: panes, palette, toolbar, and the notice banner.
    private var libraryChrome: some View {
        NavigationSplitView {
            browsingSidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 304, max: 380)
                .toolbar {
                    // As in Notes: what acts on the whole library sits over
                    // the list, and the detail toolbar is the note's own.
                    ToolbarItemGroup(placement: .automatic) {
                        Spacer()
                        libraryActions
                        LibraryRecordingToolbar(createNote: createNote)
                    }
                }
        } detail: {
            // On the detail column, not the window: there it floats below
            // the toolbar instead of over the window's title bar.
            detail
                .nookNotice(copyNotice.current) { id in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        copyNotice.dismiss(id: id)
                    }
                }
        }
        // Like Notes and Mail: the selected note names itself in the
        // content, so a window title would only crowd the toolbar.
        .toolbar(removing: .title)
        .tint(NookPalette.accentFill)
        .background {
            CommandPaletteWindowAnchor(presenter: commandPaletteSheet)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            // See `MeetingPhaseObserver`: this is the only place in the view
            // that subscribes to the coordinator, so meter ticks land here
            // instead of on the sidebar's grouping and filtering.
            MeetingPhaseObserver(
                phase: $currentPhase,
                localeIdentifier: $currentLocaleIdentifier
            )
            // A hidden accelerator so the palette reaches from anywhere in
            // the window, toolbar focus included.
            Button("Command Palette", action: presentCommandPalette)
                .keyboardShortcut(
                    shortcuts.binding(for: .commandPalette).keyEquivalent,
                    modifiers: shortcuts.binding(for: .commandPalette)
                        .eventModifiers
                )
                .disabled(!commandPalette.canPresent)
                .focusable(false)
                .allowsHitTesting(false)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if mergeTask != nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(mergeIsStopping ? "Stopping merge…" : "Merging notes on this Mac…")
                        .font(.callout)
                    Spacer(minLength: 12)
                    Button("Cancel Merge", action: cancelMerge)
                        .disabled(mergeIsStopping)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(nsColor: .windowBackgroundColor))
                .accessibilityElement(children: .contain)
            }
        }
    }

    @ViewBuilder
    private var browsingSidebar: some View {
        if store.isLoading, store.notes.isEmpty, let catalog = store.discovery,
           !catalog.entries.isEmpty {
            LibraryDiscoverySidebar(catalog: catalog, selection: Binding(
                get: { selection }, set: { requestSelection($0) }
            ))
        } else {
            sidebar
        }
    }

    /// Everything the library reacts to while it is open.
    private var libraryEvents: some View {
        libraryChrome
        .onAppear {
            store.reload()
            searchController.update(query: searchText, notes: store.notes)
            refreshLibraryCacheIfNeeded()
            chooseInitialSelection()
            Task { await openActions.refresh(store: store) }
            // Filed while no library window was open: still offer Undo, once,
            // if it happened recently enough to be remembered.
            if let filing = store.lastAutoFiling,
               Date().timeIntervalSince(filing.filedAt) < 5 * 60 {
                announceAutoFiling(filing)
            }
        }
        .onDisappear {
            invalidateCommandPalette()
            cancelMerge()
        }
        .onChange(of: currentGroupingCacheKey) { _, _ in
            refreshLibraryCacheIfNeeded()
        }
        .onChange(of: store.storageURL.standardizedFileURL) { _, _ in
            // Routine reloads keep a question and its answer visible. Only
            // changing its library invalidates the session; onDisappear then
            // cancels Ask's work. Invalidate a palette command even if its
            // native dismissal is already in progress.
            askLibraryURL = nil
            showsAskSheet = false
            invalidateCommandPalette()
        }
        .onChange(of: store.storageGeneration) { _, _ in
            // A folder switch can return to the original path before SwiftUI
            // renders again. The store generation still invalidates the job.
            mergeTarget = nil
            cancelMerge()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .nookOpenMeetingNote)
        ) { notification in
            if let identity = notification.object as? LibraryNoteIdentity {
                guard store.note(matching: identity) != nil else { return }
                requestSelection(.note(identity))
            } else if let requestedID = notification.object as? MeetingNote.ID {
                requestNote(id: requestedID)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .nookNewFolder)
        ) { _ in
            presentNewFolder()
        }
        .onChange(of: store.folders) { _, folders in
            scope.keepOnlyFolders(folders)
            rebuildFolderSuggestions()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .nookNoteAutoFiled)
        ) { notification in
            guard let filing = notification.object as? AutoFiledNote else { return }
            announceAutoFiling(filing)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .nookOpenPrepBrief)
        ) { _ in
            guard prep.current != nil else { return }
            requestSelection(.prep)
        }
        // A brief dies when its event starts. Falling back to the ordinary
        // selection beats stranding the detail pane on a vanished surface.
        .onChange(of: prep.current) { _, brief in
            if brief == nil, selection == .prep {
                requestSelection(restoredOrFirstSelection(in: store.notes))
            }
        }
        .onChange(of: store.notes) { _, notes in
            // Share one array change observation for the derived sidebar
            // state and selection. Separate handlers repeated change tracking
            // over the same library snapshot on each publication.
            Task { await openActions.refresh(store: store) }
            searchController.update(query: searchText, notes: notes)
            guard !notes.isEmpty else {
                if !presentsLiveActivity { requestSelection(nil) }
                return
            }
            if case .note(let identity) = selection,
               !notes.contains(where: { $0.libraryIdentity == identity }) {
                if let renamed = store.uniqueNote(id: identity.noteID) {
                    requestSelection(.note(renamed.libraryIdentity))
                } else {
                    requestSelection(restoredOrFirstSelection(in: notes))
                }
            } else if case .notes = selection, let current = selection {
                // A multi-selection keeps whichever of its notes remain,
                // following any whose file moved.
                let followed = current.following(
                    present: Set(notes.map(\.libraryIdentity)),
                    uniqueNote: { store.uniqueNote(id: $0)?.libraryIdentity }
                )
                if followed != selection {
                    requestSelection(followed ?? restoredOrFirstSelection(in: notes))
                }
            } else if case .copies(let id) = selection,
                      let unique = store.uniqueNote(id: id) {
                requestSelection(.note(unique.libraryIdentity))
            } else if selection == nil, !presentsLiveActivity {
                requestSelection(restoredOrFirstSelection(in: notes))
            }
        }
        .onChange(of: searchText) { _, query in
            searchController.update(query: query, notes: store.notes)
        }
        .onChange(of: searchController.matchingIDs) { _, _ in
            refreshLibraryCacheIfNeeded()
            if !store.isLoading || !store.notes.isEmpty {
                synchronizeSelectionWithSearch()
            }
        }
        .onChange(of: currentPhase) { _, phase in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.34)) {
                switch phase {
                case .recording, .processing, .failed:
                    // Through the guard, not around it. A meeting starting by
                    // itself used to move the pane while a half-typed
                    // Markdown edit was still unsaved, which is exactly the
                    // case the guard exists for.
                    requestSelection(.live)
                case .completed:
                    store.reload()
                    requestSelection(restoredOrFirstSelection(in: store.notes))
                case .idle:
                    if selection == .live {
                        requestSelection(restoredOrFirstSelection(in: store.notes))
                    }
                case .detected:
                    break
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                store.reload()
            }
        }
    }

    /// The sheets and alerts the library can raise over itself.
    private var librarySheets: some View {
        libraryFolderAlerts
        .sheet(item: $mergeTarget) { target in
            NoteMergePickerView(
                target: target,
                candidates: store.notes.filter {
                    $0.id != target.id && $0.kind != .digest
                        && !store.duplicateNoteIDs.contains($0.id)
                }
            ) { absorbed in
                mergeNotes(absorbed, into: target)
            }
        }
        .alert(
            "Move this note to the Trash?",
            isPresented: Binding(
                get: { notePendingDeletion != nil },
                set: { if !$0 { notePendingDeletion = nil } }
            )
        ) {
            Button("Move to Trash", role: .destructive) {
                if let note = notePendingDeletion {
                    _ = store.delete(note)
                }
                notePendingDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                notePendingDeletion = nil
            }
        } message: {
            Text(
                "The Markdown file moves to the Trash and can be restored from there. Unsaved edits and recovery copies for this note are also discarded. Kept audio remains available in Recovery until you delete it there."
            )
        }
        .alert(
            LibraryBulkCopy.trashTitle(notesPendingDeletion.count),
            isPresented: Binding(
                get: { !notesPendingDeletion.isEmpty },
                set: { if !$0 { notesPendingDeletion = [] } }
            )
        ) {
            Button("Move to Trash", role: .destructive) {
                let identities = notesPendingDeletion
                notesPendingDeletion = []
                trashNotes(identities)
            }
            Button("Cancel", role: .cancel) {
                notesPendingDeletion = []
            }
        } message: {
            Text(LibraryBulkCopy.trashMessage)
        }
        .alert(
            "Merge these 2 notes?",
            isPresented: Binding(
                get: { mergePairPendingConfirmation != nil },
                set: { if !$0 { mergePairPendingConfirmation = nil } }
            )
        ) {
            Button("Merge Notes") {
                if let pair = mergePairPendingConfirmation {
                    mergeNotes(pair.absorbed, into: pair.target)
                }
                mergePairPendingConfirmation = nil
            }
            Button("Cancel", role: .cancel) {
                mergePairPendingConfirmation = nil
            }
        } message: {
            Text(mergePairPendingConfirmation.map {
                LibraryBulkCopy.mergeMessage(target: $0.target.title)
            } ?? "")
        }
        .sheet(isPresented: $showsAskSheet) {
            let sourceLibrary = askLibraryURL
            LibraryAskView(
                notes: store.notes,
                onSelectNote: { noteID in
                    showsAskSheet = false
                    guard sourceLibrary == store.storageURL.standardizedFileURL else { return }
                    requestNote(id: noteID)
                },
                onClose: { showsAskSheet = false }
            )
        }
        .alert(
            "Save your Markdown changes?",
            isPresented: $showsUnsavedChangesAlert
        ) {
            Button("Save") {
                saveDraftAndContinue()
            }
            Button("Discard Changes", role: .destructive) {
                markdownDraft.discardChanges()
                applyPendingSelection()
            }
            Button("Cancel", role: .cancel) {
                pendingSelection = nil
                pendingMergeTarget = nil
                pendingMergeGeneration = nil
                scope.settle(confirmed: false)
            }
        } message: {
            Text("This meeting has edits that haven’t been written to its Markdown file.")
        }
    }

    /// Naming, renaming and removing folders. Split from `librarySheets` for
    /// the same type-check budget reason as the body.
    private var libraryFolderAlerts: some View {
        libraryEvents
        .alert("New Folder", isPresented: $showsNewFolderAlert) {
            TextField("Name", text: $folderNameDraft)
            Button("Create") { createFolderFromDraft() }
            Button("Cancel", role: .cancel) { notesAwaitingNewFolder = [] }
        } message: {
            Text("The folder is created inside your notes folder on this Mac.")
        }
        .alert(
            "Rename Folder",
            isPresented: Binding(
                get: { folderPendingRename != nil },
                set: { if !$0 { folderPendingRename = nil } }
            )
        ) {
            TextField("Name", text: $folderNameDraft)
            Button("Rename") { renameFolderFromDraft() }
            Button("Cancel", role: .cancel) { folderPendingRename = nil }
        } message: {
            Text("The folder is renamed on disk too. The notes inside it are not changed.")
        }
        .alert(
            "Delete “\(folderPendingDeletion ?? "")”?",
            isPresented: Binding(
                get: { folderPendingDeletion != nil },
                set: { if !$0 { folderPendingDeletion = nil } }
            )
        ) {
            Button("Delete Folder", role: .destructive) {
                if let name = folderPendingDeletion { deleteFolder(name) }
                folderPendingDeletion = nil
            }
            Button("Cancel", role: .cancel) { folderPendingDeletion = nil }
        } message: {
            Text(LibraryFolderCopy.deletionMessage(
                noteCount: folderPendingDeletion.map { folderCounts[$0] ?? 0 } ?? 0
            ))
        }
    }

    private func presentAskSheet() {
        guard libraryIsReadyForSheet() else { return }
        askLibraryURL = store.storageURL.standardizedFileURL
        showsAskSheet = true
    }

    private func presentCommandPalette() {
        guard commandPalette.canPresent, commandPaletteSheet.canPresent,
              libraryIsReadyForSheet() else { return }
        let presentationID = UUID()
        let sourceLibrary = store.storageURL.standardizedFileURL
        commandPaletteLibraryURL = sourceLibrary
        commandPalette.present()
        let presented = Binding(
            get: {
                commandPaletteSheet.isCurrent(presentationID) && commandPalette.isPresented
            },
            set: { isPresented in
                // A closing hosted view cannot dismiss a later presentation.
                guard commandPaletteSheet.isCurrent(presentationID),
                      !commandPalette.isShowingDestination else { return }
                commandPalette.isPresented = isPresented
                if !isPresented { commandPaletteSheet.dismiss(id: presentationID) }
            }
        )
        let content = CommandPaletteOpenActionsHost(openActions: openActions) { entries in
            CommandPaletteView(
                isPresented: presented,
                openActionEntries: entries,
                createNote: { template in createNote(from: template) },
                createWeeklyDigest: { createWeeklyDigest() },
                showAskSheet: presentAskSheet,
                presentQuickNote: { AppModel.shared.quickNote.present() },
                onSelectCommand: { command in
                    guard commandPaletteSheet.isCurrent(presentationID),
                          commandPalette.isPresented else { return .keepPresented }
                    guard sourceLibrary == store.storageURL.standardizedFileURL else {
                        invalidateCommandPalette()
                        return .keepPresented
                    }
                    if command.destination == .askLibrary {
                        if presentAskInCommandPalette(id: presentationID, sourceLibrary: sourceLibrary) {
                            return .keepPresented
                        }
                        commandPalette.cancel()
                        return .dismiss
                    }
                    commandPalette.select(command)
                    return .dismiss
                }
            )
        }
        .environmentObject(store)
        // Reached through the app model rather than an `@EnvironmentObject`
        // on `LibraryView`; see `MeetingPhaseObserver` for why this view must
        // not subscribe to the coordinator.
        .environmentObject(AppModel.shared.meeting)
        .environmentObject(shortcuts)

        let didPresent = commandPaletteSheet.present(
            id: presentationID,
            content: AnyView(content),
            onDismiss: {
                commandPaletteAskSession?.cancel()
                commandPaletteAskSession = nil
                let command = commandPalette.takeDismissedCommand()
                let originalLibrary = commandPaletteLibraryURL
                commandPaletteLibraryURL = nil
                guard originalLibrary == store.storageURL.standardizedFileURL else { return }
                command?.perform()
            },
            onInvalidation: {
                commandPaletteAskSession?.cancel()
                commandPaletteAskSession = nil
                commandPaletteLibraryURL = nil
                commandPalette.cancel()
            }
        )
        if !didPresent {
            commandPaletteLibraryURL = nil
            commandPalette.cancel()
            _ = commandPalette.takeDismissedCommand()
        }
    }

    private func presentAskInCommandPalette(id: UUID, sourceLibrary: URL) -> Bool {
        guard libraryIsReadyForSheet(), commandPalette.showDestination() else { return false }
        let session = LibraryAskSession()
        commandPaletteAskSession = session
        let content = LibraryAskStoreHost(
            store: store,
            session: session,
            onSelectNote: { noteID in
                closeCommandPaletteAsk(id: id, sourceLibrary: sourceLibrary, selecting: noteID)
            },
            onClose: { closeCommandPaletteAsk(id: id, sourceLibrary: sourceLibrary) }
        )
        return commandPaletteSheet.replaceContent(
            id: id, content: AnyView(content), title: "Ask your library"
        )
    }

    private func closeCommandPaletteAsk(
        id: UUID, sourceLibrary: URL, selecting noteID: MeetingNote.ID? = nil
    ) {
        guard commandPaletteSheet.isCurrent(id), commandPalette.isShowingDestination else { return }
        commandPaletteAskSession?.cancel()
        let command = noteID.map { noteID in
            CommandPaletteItem(
                id: "ask-citation-\(noteID.uuidString)", symbol: "doc.text",
                title: "Open cited note", subtitle: nil, destination: .note(noteID),
                perform: {
                    guard sourceLibrary == store.storageURL.standardizedFileURL else { return }
                    requestNote(id: noteID)
                }
            )
        }
        commandPalette.finishDestination(with: command)
        commandPaletteSheet.dismiss(id: id)
    }

    private func invalidateCommandPalette() {
        commandPaletteAskSession?.cancel()
        commandPaletteAskSession = nil
        commandPaletteLibraryURL = nil
        commandPalette.cancel()
        commandPaletteSheet.invalidate()
    }

    private func libraryIsReadyForSheet() -> Bool {
        guard !store.isLoading else {
            showCopyNotice("Your notes are still loading. Try again when loading finishes.", severity: .info)
            return false
        }
        // Check on invocation, not every view update or editor keystroke.
        guard LibrarySheetOwnership.matchesCurrentFolder(
            store.notes, directoryURL: store.storageURL
        ) else {
            showCopyNotice("The displayed notes belong to another folder. Retry loading this library before continuing.", severity: .info)
            return false
        }
        return true
    }

    /// Selection as the `List` drives it, routed through the same guard a
    /// click does. Without this the arrow keys could leave a pane holding
    /// unsaved Markdown without ever asking.
    ///
    /// A set, so Shift-click, Command-click and Shift-arrow extend the
    /// selection natively. `fromList` keeps the live and prep rows out of a
    /// multi-selection.
    private var listSelection: Binding<Set<LibrarySelection>> {
        Binding(
            get: { LibrarySelection.listRows(for: selection) },
            set: { requestSelection(LibrarySelection.fromList($0, replacing: selection)) }
        )
    }

    /// Select All in the list selects every visible note and nothing else,
    /// the way it does in Mail's message list.
    private func selectAllVisibleNotes() {
        guard let all = LibrarySelection.forNotes(filteredNotes.map(\.libraryIdentity)) else { return }
        requestSelection(all)
    }

    private var scopeSelection: Binding<LibraryDateRange> {
        Binding(
            get: { range },
            set: { requestScopeChange($0) }
        )
    }

    /// Actions across every note, kept together in one menu over the list.
    private var libraryActions: some View {
        Menu {
            Button(action: presentAskSheet) {
                Label("Ask Your Library…", systemImage: "questionmark.bubble")
            }
            .disabled(store.isLoading)

            Button {
                createWeeklyDigest()
            } label: {
                Label("Create Weekly Digest", systemImage: "calendar.badge.clock")
            }
            .disabled(store.isLoading)
        } label: {
            Label("Library", systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help("Ask across your notes or compile this week's meetings")
    }

    private var sidebar: some View {
        List(selection: listSelection) {
            Section {
                Picker("Range", selection: scopeSelection) {
                    ForEach(LibraryDateRange.allCases, id: \.self) { range in
                        Text(range.title).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                // Filling the row gives the segments equal, fixed widths. Sized
                // to its labels, the control re-measured whenever the window
                // re-laid out (a notice appearing, say) and "All" briefly grew.
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Note date range")
            }

            prepSection
            if LibrarySidebarPolicy.showsOpenActions {
                openActionsSection
            }
            LibraryRecoverySection(
                recovery: recovery,
                localeIdentifier: currentLocaleIdentifier
            )
            LibraryDraftRecoverySection()

            LibraryLiveSection(selection: selection)

            foldersSection

            if let lastError = store.lastError {
                Section("Library status") {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(lastError, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(NookPalette.danger)
                        ForEach(store.loadIssues.prefix(3)) { issue in
                            Button {
                                store.reveal(issue)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(issue.fileURL.lastPathComponent)
                                        .lineLimit(1)
                                    Text(issue.message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack {
                            Button("Retry") {
                                store.reload()
                            }
                            Button("Open Notes Folder") {
                                store.openStorageDirectory()
                            }
                        }
                        .font(.caption)
                    }
                    .padding(.vertical, 4)
                }
            }

            if store.notes.isEmpty, !store.isLoading {
                Section {
                    Label {
                        Text("Recorded meetings will appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "text.page")
                            .foregroundStyle(NookPalette.accent)
                    }
                    .accessibilityLabel("No recorded meetings yet")
                }
            }

            // Keep search feedback in the list's flow. An empty-state overlay
            // covered standing sections and suggested the query was wrong
            // even when its matches were only outside the Today range.
            if searchController.isSearching, !store.isLoading {
                Section("Search results") {
                    ProgressView("Searching…")
                        .controlSize(.small)
                        .font(.caption)
                }
            } else if let message = LibrarySidebarPolicy.emptySearchMessage(
                query: searchText,
                range: range,
                isLoading: store.isLoading,
                isSearching: searchController.isSearching,
                hasVisibleNotes: !filteredNotes.isEmpty
            ) {
                Section("Search results") {
                    Label(message, systemImage: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(message)
                }
            }

            ForEach(groupedNotes) { group in
                Section {
                    ForEach(group.notes, id: \.libraryIdentity) { note in
                        // Plain rows, not buttons: the List owns selection now,
                        // so arrow keys and type-select reach these the way
                        // they reach any other sidebar. A button in the row
                        // would swallow the click before the List saw it.
                        MeetingRow(
                            note: note,
                            isSelected: selection?.noteIdentities.contains(note.libraryIdentity) == true,
                            showsFileIdentity: store.duplicateNoteIDs.contains(note.id)
                        )
                        .tag(LibrarySelection.note(note.libraryIdentity))
                        // Dragging any row of a multi-selection carries all
                        // of it, as in Finder.
                        .draggable(LibraryNoteDrag.payload(
                            for: orderedTargets(forRow: note.libraryIdentity)
                        ))
                        .contextMenu {
                            if selection?.contextTargets(for: note.libraryIdentity).count ?? 1 > 1 {
                                multipleNotesMenu(orderedTargets(forRow: note.libraryIdentity))
                            } else {
                                singleNoteMenu(note)
                            }
                        }
                    }
                } header: {
                    sidebarSectionHeader(group.title)
                }
            }
        }
        .listStyle(.sidebar)
        .onCommand(#selector(NSTableView.selectAll(_:)), perform: selectAllVisibleNotes)
        .navigationTitle("Nook")
        .searchable(
            text: $searchText,
            placement: .sidebar,
            prompt: "Search every word"
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarFooter
        }
    }

    /// A note row's menu when it acts on that note alone.
    @ViewBuilder
    private func singleNoteMenu(_ note: MeetingNote) -> some View {
        Button("Show in Finder") {
            store.reveal(note)
        }
        moveToMenu(for: note)
        Button("Copy Markdown") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
                (try? store.rawMarkdown(for: note))
                    ?? MarkdownCodec.encode(note),
                forType: .string
            )
            showCopyNotice("Markdown copied")
        }
        if note.kind != .digest {
            Divider()
            Button("Record into This Note") {
                AppModel.shared.meeting.continueRecording(into: note)
            }
            .disabled(
                currentPhase.isRecording || isProcessing
                    || store.duplicateNoteIDs.contains(note.id)
            )
            .help(
                "Appends the next recording to this note instead of creating a new one"
            )
            Button("Merge Another Note into This") {
                requestMergePicker(for: note)
            }
            .disabled(mergeTask != nil)
            .disabled(isProcessing || store.duplicateNoteIDs.contains(note.id))
        }
        Divider()
        Button("Move to Trash", role: .destructive) {
            notePendingDeletion = note
        }
    }

    /// A note row's menu when it is part of a multi-selection: every item
    /// acts on the whole selection, as in Finder.
    @ViewBuilder
    private func multipleNotesMenu(_ identities: [LibraryNoteIdentity]) -> some View {
        let notes = identities.compactMap(store.note(matching:))
        Button("Show in Finder") {
            let urls = notes.compactMap(\.fileURL)
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
        bulkMoveToMenu(for: notes)
        if identities.count == 2 {
            Divider()
            Button("Merge 2 Notes…") { requestMergeSelection(identities) }
                .disabled(!canMergeSelection(notes))
        }
        Divider()
        Button("Move \(identities.count) Notes to Trash", role: .destructive) {
            notesPendingDeletion = identities
        }
    }

    /// Move To for several notes at once.
    private func bulkMoveToMenu(for notes: [MeetingNote]) -> some View {
        Menu("Move To") {
            moveToItems(for: notes)
        }
        .disabled(!canMoveNotes(notes))
    }

    private func moveToItems(for notes: [MeetingNote]) -> some View {
        let locations = Set(notes.map { store.folderName(of: $0) })
        let common = locations.count == 1 ? locations.first! : nil
        return LibraryMoveToMenuItems(
            folders: store.folders,
            commonFolder: common,
            allInLibraryRoot: locations == [nil],
            suggestedFolder: notes.count == 1 ? notes.first.flatMap(folderSuggestion(for:))?.folder : nil,
            onMove: { folder in moveNotes(notes.map(\.libraryIdentity), toFolder: folder) },
            onNewFolder: {
                notesAwaitingNewFolder = notes.map(\.libraryIdentity)
                presentNewFolder()
            }
        )
    }

    private func canMoveNotes(_ notes: [MeetingNote]) -> Bool {
        !notes.isEmpty && mergeTask == nil
            && notes.contains { $0.fileURL != nil && !store.duplicateNoteIDs.contains($0.id) }
    }

    private func canMergeSelection(_ notes: [MeetingNote]) -> Bool {
        notes.count == 2 && mergeTask == nil && !isProcessing
            && notes.allSatisfy { $0.kind != .digest && !store.duplicateNoteIDs.contains($0.id) }
    }

    /// The notes a row's menu or drag acts on, in the list's order.
    private func orderedTargets(forRow identity: LibraryNoteIdentity) -> [LibraryNoteIdentity] {
        let targets = selection?.contextTargets(for: identity) ?? [identity]
        guard targets.count > 1 else { return [identity] }
        return orderedNotes(targets).map(\.libraryIdentity)
    }

    /// Selected notes in the order the sidebar lists them. Notes the list
    /// does not show right now (a move into another folder) follow, newest
    /// first, like the library itself.
    private func orderedNotes(_ identities: Set<LibraryNoteIdentity>) -> [MeetingNote] {
        let visible = filteredNotes.filter { identities.contains($0.libraryIdentity) }
        let shown = Set(visible.map(\.libraryIdentity))
        let hidden = store.notes.filter {
            identities.contains($0.libraryIdentity) && !shown.contains($0.libraryIdentity)
        }
        return visible + hidden
    }

    /// Folders, like the folder list in Notes. Each is a real directory in
    /// the notes folder; choosing one narrows the notes below to it.
    private var foldersSection: some View {
        Section(isExpanded: $foldersExpanded) {
            LibraryFolderRow(
                title: "All Notes",
                systemImage: "tray.full",
                count: nil,
                isSelected: scope.folder == .all,
                isDropTarget: false
            ) {
                requestFolderChange(.all)
            }
            ForEach(store.folders, id: \.self) { name in
                LibraryFolderRow(
                    title: name,
                    systemImage: "folder",
                    count: folderCounts[name] ?? 0,
                    isSelected: scope.folder == .folder(name),
                    isDropTarget: dropTargetFolder == name
                ) {
                    requestFolderChange(.folder(name))
                }
                .dropDestination(for: String.self) { items, _ in
                    moveDroppedNotes(items, toFolder: name)
                } isTargeted: { isTargeted in
                    if isTargeted {
                        dropTargetFolder = name
                    } else if dropTargetFolder == name {
                        dropTargetFolder = nil
                    }
                }
                .contextMenu {
                    Button("Rename Folder…") {
                        folderNameDraft = name
                        folderPendingRename = name
                    }
                    Button("Show in Finder") {
                        if let url = store.existingFolderURL(named: name) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    Divider()
                    Button("New Folder…", action: presentNewFolder)
                    Divider()
                    Button("Delete Folder…", role: .destructive) {
                        folderPendingDeletion = name
                    }
                }
            }
            // Visible where folders are, as the Add rows are on a note, so
            // making one never depends on finding a context menu.
            Button(action: presentNewFolder) {
                Label("New Folder", systemImage: "plus")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Make a folder in your notes folder")
        } header: {
            // The header keeps only its title: a collapsible section draws
            // its own chevron at the trailing edge. New Folder sits in the
            // bar at the bottom of the sidebar, as in Notes.
            Text("Folders")
            .contextMenu {
                Button("New Folder…", action: presentNewFolder)
            }
        }
    }

    /// Move To lists every folder and the library's root. The note's own
    /// location is shown checked rather than offered as a no-op move.
    private func moveToMenu(for note: MeetingNote) -> some View {
        Menu("Move To") {
            moveToItems(for: [note])
        }
        .disabled(note.fileURL == nil || store.duplicateNoteIDs.contains(note.id))
    }

    private func sidebarSectionHeader(_ title: String) -> some View {
        librarySidebarSectionHeader(title)
    }

    /// A quiet pointer at the next sitting of a series with history. Time-
    /// sensitive, so it leads the sidebar; tapping opens the brief.
    @ViewBuilder
    private var prepSection: some View {
        if let brief = prep.current {
            Section("Prep", isExpanded: $prepExpanded) {
                PrepCard(
                    brief: brief,
                    isOpen: selection == .prep,
                    onOpen: { requestSelection(.prep) }
                )
                .tag(LibrarySelection.prep)
            }
        }
    }

    /// Unfinished action items across the library, closest first.
    ///
    /// Capped rather than listed in full. Five of these plus a prep card
    /// filled the whole sidebar at the window's minimum height, so the notes
    /// the library exists to show never appeared without scrolling.
    @ViewBuilder
    private var openActionsSection: some View {
        let pool = Array(openActions.entries.prefix(8))
        let visible = LibrarySidebarPolicy.visibleOpenActions(
            pool,
            showingAll: openActionsShowAll
        )
        if !pool.isEmpty || openActions.lastError != nil {
            Section(isExpanded: $openActionsExpanded) {
                openActionRows(visible: visible, pool: pool)
                if let message = openActions.lastError {
                    Label {
                        Text(message)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                        .font(.caption)
                        .foregroundStyle(NookPalette.danger)
                        .help(message)
                }
            } header: {
                Text("Open actions")
            }
        }
    }

    @ViewBuilder
    private func openActionRows(
        visible: [OpenAction],
        pool: [OpenAction]
    ) -> some View {
        Group {
            ForEach(visible) { entry in
                OpenActionRow(
                    entry: entry,
                    exported: openActions.exportedIDs.contains(entry.id),
                    onToggle: {
                        Task {
                            await openActions.toggle(entry, store: store)
                        }
                    },
                    onSelect: {
                        requestNote(id: entry.noteID)
                    },
                    onSendToReminders: {
                        let generation = store.storageGeneration
                        Task {
                            await openActions.sendToReminders(
                                entry, store: store, expectedGeneration: generation
                            )
                        }
                    },
                    onSetDue: { date in
                        Task {
                            await openActions.setDue(
                                entry,
                                on: date,
                                store: store
                            )
                        }
                    },
                    onClearDue: {
                        Task {
                            await openActions.setDue(
                                entry,
                                on: nil,
                                store: store
                            )
                        }
                    }
                )
            }
            if let disclosure = LibrarySidebarPolicy.disclosureLabel(
                pool: pool.count,
                visible: visible.count,
                showingAll: openActionsShowAll
            ) {
                Button(disclosure) {
                    withAnimation(reduceMotion ? nil : NookMotion.quick) {
                        openActionsShowAll.toggle()
                    }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(NookPalette.accent)
                .frame(minHeight: 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            if openActionsShowAll,
               openActions.entries.count > pool.count {
                Text("\(openActions.entries.count - pool.count) more in the notes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if selection == .live {
            LiveMeetingView()
        } else if selection == .prep, let brief = prep.current {
            PrepBriefView(
                brief: brief,
                onSelectNote: { noteID in
                    requestNote(id: noteID)
                },
                // Named after the event so the note joins the rest of the
                // series rather than arriving as an unrelated "Meeting
                // Thu 7:34 PM". Withheld while a recording is already
                // running, which is the one case the coordinator refuses.
                onRecordSitting: canStartRecording
                    ? {
                        AppModel.shared.meeting.startCalendarMeeting(
                            title: brief.eventTitle
                        )
                    }
                    : nil
            )
        } else if case .notes(let identities) = selection {
            multiSelectionPane(identities)
        } else if let selectedNote {
            if store.duplicateNoteIDs.contains(selectedNote.id) {
                DuplicateNotePreview(
                    note: selectedNote,
                    retainedDraftText: markdownDraft.hasChanges
                        && markdownDraft.libraryIdentity == selectedNote.libraryIdentity
                        ? markdownDraft.rawMarkdown : nil,
                    onReloadLibrary: { store.reload() }
                )
                    .id(selectedNote.libraryIdentity)
            } else {
                let suggestion = folderSuggestion(for: selectedNote)
                MeetingDetailView(
                    note: selectedNote,
                    summarySession: store.summarySessions.session(for: selectedNote),
                    folderSuggestion: suggestion,
                    onAcceptFolderSuggestion: { folder in
                        moveNote(selectedNote, toFolder: folder)
                    },
                    onDismissFolderSuggestion: {
                        dismissFolderSuggestion(for: selectedNote)
                    }
                )
                    .id(selectedNote.libraryIdentity)
            }
        } else if store.isLoading, let catalog = store.discovery,
                  case .note(let identity) = selection,
                  let entry = catalog.entries.first(where: { $0.identity == identity }) {
            LibraryDiscoveryPreview(entry: entry, retry: { store.reload() })
                .id(entry.identity)
        } else if store.isLoading {
            libraryPlaceholder
        } else if case .copies(let id) = selection {
            DuplicateNoteChooser(
                notes: store.notes.filter { $0.id == id },
                onSelect: { requestSelection(.note($0)) }
            )
        } else {
            libraryPlaceholder
        }
    }

    private func multiSelectionPane(_ identities: Set<LibraryNoteIdentity>) -> some View {
        let notes = orderedNotes(identities)
        let locations = Set(notes.map { store.folderName(of: $0) })
        return LibraryMultiSelectionPane(
            notes: notes,
            folders: store.folders,
            commonFolder: locations.count == 1 ? locations.first! : nil,
            allInLibraryRoot: locations == [nil],
            canMove: canMoveNotes(notes),
            canMerge: canMergeSelection(notes),
            showsMerge: notes.count == 2,
            onMove: { folder in moveNotes(notes.map(\.libraryIdentity), toFolder: folder) },
            onNewFolder: {
                notesAwaitingNewFolder = notes.map(\.libraryIdentity)
                presentNewFolder()
            },
            onMerge: { requestMergeSelection(notes.map(\.libraryIdentity)) },
            onTrash: { notesPendingDeletion = notes.map(\.libraryIdentity) }
        )
    }

    @ViewBuilder
    private var libraryPlaceholder: some View {
        switch LibraryPlaceholderState.choose(
            isLoading: store.isLoading,
            hasNotes: !store.notes.isEmpty,
            range: range,
            hasVisibleNotes: !filteredNotes.isEmpty,
            hasSearch: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            hasLoadError: store.lastError != nil,
            folder: scope.folder.name
        ) {
        case .loading:
            VStack(spacing: 12) {
                ProgressView("Loading notes…")
                Text(store.discovery == nil ? "Reading your local notes folder." : "Choose a note to read while the rest of your library loads.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading notes from your local folder")
        case .loadFailure:
            ContentUnavailableView {
                Label("Your notes couldn’t be loaded", systemImage: "doc.badge.ellipsis")
            } description: {
                Text("Retry loading the library or inspect the notes folder in Finder.")
            } actions: {
                Button("Retry") { store.reload() }
                Button("Open Notes Folder") { store.openStorageDirectory() }
            }
        case .emptyDay(let range):
            ContentUnavailableView {
                Label(
                    range.emptyMessage(hasSearch: !searchText.isEmpty),
                    systemImage: "calendar"
                )
            } description: {
                Text("Change the range to All to see your whole library.")
            } actions: {
                Button("Show All Notes") { requestScopeChange(.all) }
            }
        case .emptyFolder(let name):
            ContentUnavailableView {
                Label("No notes in \(name)", systemImage: "folder")
            } description: {
                Text("Drag a note onto this folder in the sidebar, or choose Move To from a note’s menu.")
            } actions: {
                Button("Show All Notes") { requestFolderChange(.all) }
            }
        case .noSearchMatches:
            ContentUnavailableView.search(text: searchText)
        case .emptyLibrary:
            EmptyLibraryView {
                AppModel.shared.meeting.startManualMeeting()
            }
        case .noSelection:
            ContentUnavailableView(
                "Choose a note",
                systemImage: "doc.text",
                description: Text("Select a note from the sidebar to review it.")
            )
        }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 9) {
            Image(systemName: "lock.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(NookPalette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Local library")
                    .font(NookType.metadata)
                Text(store.storageURL.lastPathComponent)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(action: presentNewFolder) {
                Image(systemName: "folder.badge.plus")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("New Folder")
            .accessibilityLabel("New Folder")
            Button {
                store.openStorageDirectory()
            } label: {
                Image(systemName: "folder")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("Open notes folder")
            .accessibilityLabel("Open notes folder")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var isProcessing: Bool {
        if case .processing = currentPhase { return true }
        return false
    }

    private var canStartRecording: Bool {
        !currentPhase.isRecording && !isProcessing
    }

    /// Changes what the detail pane shows, after settling what the pane it is
    /// leaving still owes.
    ///
    /// Both editors are considered, not only the Markdown one. A meeting
    /// starting by itself moves the selection to the live pane, so leaving My
    /// notes unaccounted for meant a recording could delete a half-typed
    /// follow-up while the user was still typing it.
    private func requestNote(id: MeetingNote.ID) {
        switch LibraryNoteResolution.resolve(id, in: store.notes) {
        case .unique(let identity): requestSelection(.note(identity))
        case .ambiguous: requestSelection(.copies(id))
        case .missing:
            showCopyNotice("This note is no longer in the selected folder.", severity: .info)
        }
    }

    private func requestScopeChange(_ requestedScope: LibraryDateRange) {
        guard requestedScope != range, !showsUnsavedChangesAlert else { return }
        let target = selectionForScope(requestedScope, folder: scope.folder)
        // The editor can stay put when its file also belongs to the new range.
        // There is no leave decision to ask about in that case.
        if target == selection {
            scope.request(requestedScope, needsConfirmation: false)
            refreshLibraryCacheIfNeeded()
        } else {
            requestSelection(target, changingScopeTo: requestedScope)
        }
    }

    /// Narrows the list to one folder through the same leave decision as
    /// the date range, so an unsaved edit is never hidden without asking.
    private func requestFolderChange(_ requestedFolder: LibraryFolderChoice) {
        guard requestedFolder != scope.folder, !showsUnsavedChangesAlert else { return }
        let target = selectionForScope(range, folder: requestedFolder)
        if target == selection {
            scope.requestFolder(requestedFolder, needsConfirmation: false)
            refreshLibraryCacheIfNeeded()
        } else {
            requestSelection(target, changingFolderTo: requestedFolder)
        }
    }

    private func selectionForScope(
        _ requestedScope: LibraryDateRange,
        folder requestedFolder: LibraryFolderChoice
    ) -> LibrarySelection? {
        switch selection {
        case .live, .prep:
            // These standing sections are visible in every date range.
            return selection
        default:
            let visible = LibraryNoteGrouping.filter(
                store.notes, range: requestedScope,
                matchingIDs: searchController.matchingIDs,
                folder: requestedFolder,
                libraryURL: store.storageURL
            )
            // A multi-selection keeps the notes the new scope still shows.
            if case .notes = selection,
               let kept = selection?.restricted(to: visible.map(\.libraryIdentity)) {
                return kept
            }
            let current: LibraryNoteIdentity?
            if case .note(let identity) = selection { current = identity }
            else { current = nil }
            return LibraryScopeState.visibleSelection(preserving: current, in: visible)
                .map(LibrarySelection.note)
        }
    }

    private func requestSelection(
        _ requestedSelection: LibrarySelection?,
        changingScopeTo requestedScope: LibraryDateRange? = nil,
        changingFolderTo requestedFolder: LibraryFolderChoice? = nil
    ) {
        // A background reload must not replace the destination of a question
        // the user is already answering, including its pending date range.
        guard let decision = LibraryLeaveGuard.decide(
            from: selection,
            to: requestedSelection,
            isConfirmingMarkdown: showsUnsavedChangesAlert,
            hasMarkdownChanges: markdownDraft.hasChanges,
            // Not `hasChanges`: a parked draft belongs to whichever note
            // refused it, which may not be the selected file, so leaving
            // must account for it explicitly rather than only for what is
            // live in the field right now.
            hasPersonalNotesChanges: personalNotesDraft.hasUnwrittenNotes
        ) else { return }
        switch decision {
        case .leave:
            applyScopeRequest(requestedScope, requestedFolder, needsConfirmation: false)
            selection = requestedSelection
        case .saveFirst:
            // Written rather than queried: this field has one destination and
            // no discard of its own, so an alert would only ask the user to
            // confirm the obvious. A refusal from the store is different, and
            // it keeps the selection where it is so the words stay reachable.
            if let failure = personalNotesDraft.saveIfNeeded(store: store) {
                showCopyNotice(failure, severity: .failure)
                return
            }
            applyScopeRequest(requestedScope, requestedFolder, needsConfirmation: false)
            selection = requestedSelection
        case .askAboutMarkdown:
            pendingSelection = requestedSelection
            applyScopeRequest(requestedScope, requestedFolder, needsConfirmation: true)
            showsUnsavedChangesAlert = true
        }
    }

    private func applyScopeRequest(
        _ requestedScope: LibraryDateRange?,
        _ requestedFolder: LibraryFolderChoice?,
        needsConfirmation: Bool
    ) {
        guard requestedScope != nil || requestedFolder != nil else { return }
        if let requestedScope {
            scope.request(requestedScope, needsConfirmation: needsConfirmation)
        }
        if let requestedFolder {
            scope.requestFolder(requestedFolder, needsConfirmation: needsConfirmation)
        }
        if !needsConfirmation { refreshLibraryCacheIfNeeded() }
    }

    private func saveDraftAndContinue() {
        guard let identity = markdownDraft.libraryIdentity,
              let note = store.note(matching: identity)
        else {
            markdownDraft.statusMessage = "The original note is no longer in this folder."
            pendingSelection = nil
            pendingMergeTarget = nil
            pendingMergeGeneration = nil
            scope.settle(confirmed: false)
            return
        }
        do {
            try markdownDraft.save(note: note, store: store)
            applyPendingSelection()
        } catch {
            markdownDraft.statusMessage = error.localizedDescription
            pendingSelection = nil
            pendingMergeTarget = nil
            pendingMergeGeneration = nil
            scope.settle(confirmed: false)
        }
    }

    private func applyPendingSelection() {
        if pendingMergeTarget != nil,
           pendingMergeGeneration != store.storageGeneration {
            pendingMergeTarget = nil
            pendingMergeGeneration = nil
            pendingSelection = nil
            scope.settle(confirmed: false)
            showCopyNotice(NoteMergeError.libraryChanged.localizedDescription, severity: .failure)
            return
        }
        // The alert settled the Markdown question. The notes field is still
        // owed a write before the pane holding it is replaced; its words
        // outlive the view either way, so a refusal is reported rather than
        // blocking the selection the user already confirmed.
        if let failure = personalNotesDraft.saveIfNeeded(store: store) {
            showCopyNotice(failure, severity: .failure)
            if scope.hasPendingChange || pendingMergeTarget != nil {
                scope.settle(confirmed: false)
                pendingSelection = nil
                pendingMergeTarget = nil
                pendingMergeGeneration = nil
                return
            }
        }
        if let identity = pendingMergeTarget {
            pendingMergeTarget = nil
            pendingMergeGeneration = nil
            pendingSelection = nil
            scope.settle(confirmed: false)
            openPreparedMergePicker(for: identity)
            return
        }
        // Saving can publish a different library snapshot. Resolve the range
        // again instead of selecting a file removed while the alert was open.
        let next: LibrarySelection?
        if scope.hasPendingChange {
            next = selectionForScope(
                scope.pendingRange ?? range,
                folder: scope.pendingFolder ?? scope.folder
            )
        } else {
            next = pendingSelection
        }
        scope.settle(confirmed: true)
        refreshLibraryCacheIfNeeded()
        selection = next
        pendingSelection = nil
    }

    private func synchronizeSelectionWithSearch() {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !searchController.isSearching
        else {
            return
        }
        if case .note(let selectedID) = selection,
           filteredNotes.contains(where: { $0.libraryIdentity == selectedID }) {
            return
        }
        if case .notes = selection,
           let kept = selection?.restricted(to: filteredNotes.map(\.libraryIdentity)) {
            if kept != selection { requestSelection(kept) }
            return
        }
        requestSelection(filteredNotes.first.map { .note($0.libraryIdentity) })
    }

    private func showCopyNotice(
        _ message: String,
        severity: CopyConfirmationBanner.Severity = .success,
        action: NoticeAction? = nil
    ) {
        let id = withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            copyNotice.show(message, severity: severity, action: action)
        }
        guard let dwell = copyNotice.current?.expirationDelay else { return }
        Task {
            do { try await Task.sleep(for: .seconds(dwell)) }
            catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                copyNotice.expire(id: id)
            }
        }
    }

    // MARK: - Folder suggestions

    private func rebuildFolderSuggestions() {
        folderSuggestionIndex = store.folders.isEmpty
            ? nil
            : FolderSuggestionIndex(
                notes: store.notes, folders: store.folders, libraryURL: store.storageURL
            )
    }

    /// The one folder worth suggesting for a note at the library's root.
    /// Quiet while a write-up is still running (the move would be refused),
    /// and for notes the person dismissed the hint for or placed themselves.
    private func folderSuggestion(for note: MeetingNote) -> FolderSuggestion? {
        _ = folderPlacementRevision
        guard let index = folderSuggestionIndex,
              !store.duplicateNoteIDs.contains(note.id) else { return nil }
        return index.offeredSuggestion(
            for: note,
            isInFolder: store.folderName(of: note) != nil,
            isBusy: store.summarySessions.isRunning(for: note.libraryIdentity),
            placements: store.folderPlacements
        )
    }

    private func dismissFolderSuggestion(for note: MeetingNote) {
        store.folderPlacements.dismissSuggestion(for: note.id)
        folderPlacementRevision &+= 1
    }

    /// A move the person chose. Nook never files or re-files such a note
    /// on its own, and stops suggesting for it.
    private func markPlacedByHand(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        store.folderPlacements.markUserPlaced(ids)
        folderPlacementRevision &+= 1
    }

    private func announceAutoFiling(_ filing: AutoFiledNote) {
        guard store.lastAutoFiling == filing else { return }
        store.lastAutoFiling = nil
        showCopyNotice(
            filing.notice,
            action: NoticeAction(
                title: "Undo",
                accessibilityLabel: "Undo, move \(filing.title) back to Library"
            ) {
                undoAutoFiling(filing)
            }
        )
    }

    /// Moves an automatically filed note back through the ordinary move, so
    /// open editors are settled first, and remembers the choice: a note moved
    /// back out is never filed again.
    private func undoAutoFiling(_ filing: AutoFiledNote) {
        guard let note = store.uniqueNote(id: filing.noteID) else {
            showCopyNotice(MarkdownStoreError.fileChangedElsewhere.localizedDescription, severity: .failure)
            return
        }
        guard store.folderName(of: note) != nil else {
            markPlacedByHand([note.id])
            return
        }
        moveNote(note, toFolder: nil)
    }

    // MARK: - Folders

    private func presentNewFolder() {
        guard !showsNewFolderAlert else { return }
        folderNameDraft = ""
        foldersExpanded = true
        showsNewFolderAlert = true
    }

    private func createFolderFromDraft() {
        let pendingNotes = notesAwaitingNewFolder
        notesAwaitingNewFolder = []
        do {
            let name = try store.createFolder(named: folderNameDraft)
            if !pendingNotes.isEmpty {
                moveNotes(pendingNotes, toFolder: name)
            } else {
                showCopyNotice("Folder “\(name)” created")
            }
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    private func renameFolderFromDraft() {
        guard let oldName = folderPendingRename else { return }
        folderPendingRename = nil
        do {
            try settleDraftsBeforeMoving()
            let newName = try store.renameFolder(oldName, to: folderNameDraft)
            scope.folderWasRenamed(from: oldName, to: newName)
            followMovedSelection()
            refreshLibraryCacheIfNeeded()
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    private func deleteFolder(_ name: String) {
        do {
            try settleDraftsBeforeMoving()
            try store.deleteFolder(name)
            followMovedSelection()
            showCopyNotice("Folder “\(name)” deleted")
        } catch {
            followMovedSelection()
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    private func moveDroppedNotes(_ items: [String], toFolder name: String) -> Bool {
        dropTargetFolder = nil
        let identities = LibraryNoteDrag.identities(from: items)
        guard !identities.isEmpty else { return false }
        moveNotes(identities, toFolder: name)
        return true
    }

    /// Moves a note's file between folders. The editors are settled first,
    /// as for a merge: a Markdown source edit needs its own Save or Discard,
    /// and My notes and summary edits are written before the file moves.
    private func moveNote(_ note: MeetingNote, toFolder folder: String?) {
        guard mergeTask == nil else {
            showCopyNotice(LibraryFolderError.noteIsBusy.localizedDescription, severity: .info)
            return
        }
        do {
            try settleDraftsBeforeMoving(note)
            guard let current = store.note(matching: note.libraryIdentity) else {
                throw MarkdownStoreError.fileChangedElsewhere
            }
            if store.folderName(of: current) == folder { return }
            let moved = try store.move(current, toFolder: folder)
            markPlacedByHand([moved.id])
            selection = selection?.applyingMoves(
                [note.libraryIdentity: moved.libraryIdentity]
            )
            showCopyNotice("Moved to \(folder ?? "Library")")
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    /// Moves several notes with one summary notice. One note takes the
    /// single-note path, so its notice and checks are exactly as before.
    ///
    /// The editors are settled once, before any file moves, with the same
    /// rules as a single move. A note that cannot move (changed elsewhere,
    /// busy, ambiguous) is reported and the rest still move.
    private func moveNotes(_ identities: [LibraryNoteIdentity], toFolder folder: String?) {
        if identities.count == 1, let only = identities.first {
            guard let note = store.note(matching: only) else {
                showCopyNotice(MarkdownStoreError.fileChangedElsewhere.localizedDescription, severity: .failure)
                return
            }
            moveNote(note, toFolder: folder)
            return
        }
        guard !identities.isEmpty else { return }
        guard mergeTask == nil else {
            showCopyNotice(LibraryFolderError.noteIsBusy.localizedDescription, severity: .info)
            return
        }
        do {
            try settleDraftsBeforeMoving(Set(identities))
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
            return
        }
        let outcome = LibraryBulkNoteAction.move(identities, toFolder: folder, store: store)
        markPlacedByHand(outcome.moved.values.map(\.noteID))
        selection = selection?.applyingMoves(outcome.moved)
        let notice = LibraryBulkNoteAction.moveNotice(outcome, toFolder: folder)
        showCopyNotice(notice.message, severity: notice.isFailure ? .failure : .success)
    }

    /// Trashes several notes after the count-naming confirmation. Each goes
    /// through the single delete, which already discards its editors'
    /// unsaved words and recovery copies as the confirmation says.
    private func trashNotes(_ identities: [LibraryNoteIdentity]) {
        guard !identities.isEmpty else { return }
        guard mergeTask == nil else {
            showCopyNotice(LibraryFolderError.noteIsBusy.localizedDescription, severity: .info)
            return
        }
        let outcome = LibraryBulkNoteAction.delete(identities, store: store)
        let notice = LibraryBulkNoteAction.deleteNotice(outcome)
        showCopyNotice(notice.message, severity: notice.isFailure ? .failure : .success)
    }

    private func settleDraftsBeforeMoving(_ note: MeetingNote) throws {
        try settleDraftsBeforeMoving([note.libraryIdentity])
    }

    /// Only the Markdown source for a note being moved blocks a move; any
    /// other unsaved source edit keeps its own owner and its own question.
    /// Nil means every note may move, as a folder rename or removal does.
    private func settleDraftsBeforeMoving(_ notes: Set<LibraryNoteIdentity>? = nil) throws {
        if markdownDraft.hasChanges {
            let affected = notes.map { identities in
                markdownDraft.libraryIdentity.map(identities.contains) ?? false
            } ?? true
            if affected { throw LibraryFolderError.unfinishedMarkdown }
        }
        if let reason = personalNotesDraft.saveIfNeeded(store: store) {
            throw LibraryFolderError.draftSaveFailed(reason)
        }
        // Edited summary sections are written to the file before it moves,
        // so a pending save never aims at the old path.
        if let reason = store.summaryEdits.saveIfNeeded(store: store) {
            throw LibraryFolderError.draftSaveFailed(reason)
        }
    }

    /// A folder rename or removal moves every file inside it. The selected
    /// note follows its file rather than falling back to the first note.
    private func followMovedSelection() {
        if case .notes = selection, let current = selection {
            let followed = current.following(
                present: Set(store.notes.map(\.libraryIdentity)),
                uniqueNote: { store.uniqueNote(id: $0)?.libraryIdentity }
            )
            if let followed { selection = followed }
            return
        }
        guard case .note(let identity) = selection,
              store.note(matching: identity) == nil,
              let moved = store.uniqueNote(id: identity.noteID) else { return }
        selection = .note(moved.libraryIdentity)
    }

    private func createBlankNote() {
        createNote(from: .blank)
    }

    private func createNote(from template: NoteTemplate) {
        // A write would invalidate the cold scan before the other notes have
        // arrived, leaving only the new note in the published snapshot.
        guard libraryIsReadyForSheet() else { return }
        do {
            // A note made while a folder is on screen belongs in it, the
            // way a new note lands in the selected folder in Notes.
            let note = try store.createTemplatedNote(
                from: template, inFolder: scope.folder.name
            )
            requestSelection(.note(note.libraryIdentity))
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    /// Compiles the week's meetings into one digest note and opens it.
    ///
    /// A week with nothing in it produces a file whose every count is zero,
    /// so the action refuses and says so instead of saving an empty digest.
    /// Clicking again for the same week updates that digest in place rather
    /// than leaving a new, near-duplicate file behind each time.
    private func createWeeklyDigest() {
        guard libraryIsReadyForSheet() else { return }
        let now = Date()
        let notes = store.notes
        let libraryURL = store.storageURL.standardizedFileURL
        let omittedCount = DigestBuilder.omittedMeetingCount(from: notes, now: now)
        guard !DigestBuilder.coveredMeetings(from: notes, now: now).isEmpty else {
            showCopyNotice(
                omittedCount > 0
                    ? "No meetings can be included until the copies with a shared ID are reviewed."
                    : "No meetings from the last seven days to include yet.",
                severity: .info
            )
            return
        }
        let existing: MeetingNote?
        do {
            existing = try DigestBuilder.replacement(in: notes, now: now)
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
            return
        }
        Task {
            let digest = await DigestBuilder.build(
                from: notes,
                now: now,
                id: existing?.id ?? UUID(),
                fileURL: existing?.fileURL,
                replacing: existing
            )
            do {
                guard store.storageURL.standardizedFileURL == libraryURL else {
                    throw DigestBuildError.changedReplacement
                }
                try DigestBuilder.validateReplacement(existing, in: store.notes, now: now)
                let saved = try store.save(digest)
                requestSelection(.note(saved.libraryIdentity))
                if omittedCount > 0 {
                    showCopyNotice(LibraryNoteAggregation.omissionMessage, severity: .info)
                }
            } catch {
                showCopyNotice(
                    error.localizedDescription,
                    severity: .failure
                )
            }
        }
    }

    private func requestMergePicker(for note: MeetingNote) {
        guard mergeTask == nil, !showsUnsavedChangesAlert,
              libraryIsReadyForSheet() else { return }
        if markdownDraft.hasChanges {
            pendingMergeTarget = note.libraryIdentity
            pendingMergeGeneration = store.storageGeneration
            pendingSelection = nil
            showsUnsavedChangesAlert = true
            return
        }
        openPreparedMergePicker(for: note.libraryIdentity)
    }

    /// Merging exactly two selected notes: the same pairwise merge as the
    /// picker, with the picker's checks, confirmed in an alert because the
    /// selection has already said which two notes. The one that started
    /// first is the target, which is also where the merge files the result.
    private func requestMergeSelection(_ identities: [LibraryNoteIdentity]) {
        guard identities.count == 2, mergeTask == nil, !showsUnsavedChangesAlert,
              libraryIsReadyForSheet() else { return }
        do {
            try NoteMergeWorkflow.settleDrafts(
                store: store, markdown: markdownDraft, personal: personalNotesDraft
            )
            let notes = try identities.map { identity in
                guard let current = store.uniqueNote(id: identity.noteID),
                      current.libraryIdentity == identity else {
                    throw NoteMergeError.sourceChanged
                }
                try store.validateMergeSource(
                    current, directory: store.storageURL, generation: store.storageGeneration
                )
                return current
            }
            let ordered = notes.sorted { $0.startedAt < $1.startedAt }
            mergePairPendingConfirmation = (absorbed: ordered[1], target: ordered[0])
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    private func openPreparedMergePicker(for identity: LibraryNoteIdentity) {
        guard mergeTask == nil, libraryIsReadyForSheet() else { return }
        do {
            try NoteMergeWorkflow.settleDrafts(
                store: store, markdown: markdownDraft, personal: personalNotesDraft
            )
            guard let current = store.uniqueNote(id: identity.noteID),
                  current.libraryIdentity == identity else {
                throw NoteMergeError.sourceChanged
            }
            try store.validateMergeSource(
                current, directory: store.storageURL, generation: store.storageGeneration
            )
            // Saving an editor may have changed either merge input. Capture
            // the picker target only once those exact writes have completed.
            mergeTarget = current
        } catch {
            showCopyNotice(error.localizedDescription, severity: .failure)
        }
    }

    private func mergeNotes(_ absorbed: MeetingNote, into target: MeetingNote) {
        guard mergeTask == nil else { return }
        let generation = store.storageGeneration
        mergeIsStopping = false
        mergeTask = Task { @MainActor in
            defer {
                mergeTask = nil
                mergeIsStopping = false
            }
            do {
                let completion = try await mergeWorkflow.merge(
                    absorbed, into: target, store: store,
                    markdown: markdownDraft, personal: personalNotesDraft,
                    expectedGeneration: generation
                )
                if generation == store.storageGeneration,
                   store.note(matching: completion.saved.libraryIdentity) != nil {
                    requestSelection(.note(completion.saved.libraryIdentity))
                }
                showCopyNotice(
                    completion.notice,
                    severity: completion.hasPartialSuccess ? .failure : .success
                )
            } catch is CancellationError {
                showCopyNotice("Merge cancelled before the combined note was saved.", severity: .info)
            } catch {
                showCopyNotice(error.localizedDescription, severity: .failure)
            }
        }
    }

    private func cancelMerge() {
        guard let mergeTask else { return }
        mergeIsStopping = true
        mergeTask.cancel()
    }

    /// Picks a note when there is nothing else to show yet.
    ///
    /// Deliberately does not check `presentsLiveActivity` here: at the
    /// moment this runs, `MeetingPhaseObserver` may not have synced
    /// `currentPhase` from the coordinator yet, and reading it early would
    /// race. If a meeting really is already live, the observer's own
    /// `onAppear` sets `currentPhase` moments later, which is itself a
    /// change from its `.idle` default and fires
    /// `.onChange(of: currentPhase)` below, moving the selection to `.live`
    /// exactly the way any later phase transition does.
    private func chooseInitialSelection() {
        // Reopening the library restores its own dirty editor without asking
        // to leave it, but must not redirect an already presented question.
        guard !showsUnsavedChangesAlert else { return }
        if case .copies(let id) = selection,
           let unique = store.uniqueNote(id: id) {
            selection = .note(unique.libraryIdentity)
        }
        guard selection == nil else { return }
        selection = restoredOrFirstSelection(in: store.notes)
    }

    private func restoredOrFirstSelection(
        in notes: [MeetingNote]
    ) -> LibrarySelection? {
        let visible = LibraryNoteGrouping.filter(
            notes, range: range, matchingIDs: searchController.matchingIDs
        )
        if markdownDraft.hasChanges,
           let identity = markdownDraft.libraryIdentity,
           notes.contains(where: { $0.libraryIdentity == identity }) {
            return .note(identity)
        }
        return visible.first.map { .note($0.libraryIdentity) }
    }
}

/// Mirrors `meeting.phase` and `meeting.localeIdentifier` into plain `@State`
/// values on `LibraryView`.
///
/// `MeetingCoordinator` is one `ObservableObject` that publishes phase
/// alongside `isPaused`, `panelMode`, `liveNotes` and the live summary
/// state while a meeting records (its audio level, elapsed clock and live
/// transcript have since moved to `MeetingLiveSignals`, which only the leaf
/// views drawing them observe). Holding `@EnvironmentObject` directly on
/// `LibraryView` subscribes to all of that at once, since Combine's
/// `objectWillChange` does not distinguish which published property
/// changed: every keystroke in the live notes would invalidate the whole
/// view, including the sidebar's note grouping and filtering, for a phase
/// that changes only a handful of times per meeting. This bridge is the one
/// place that pays that rate; its own body does nothing but compare and
/// store a value, so the cost of absorbing those changes here is negligible.
///
/// Anything else `LibraryView` needs from the coordinator must come through
/// this bridge too, never through a subscription on the view itself. 1.19.0
/// added one back to read the transcription locale and the Library window
/// spent most of a recording re-laying itself out for meter ticks.
private struct MeetingPhaseObserver: View {
    @EnvironmentObject private var meeting: MeetingCoordinator
    @Binding var phase: MeetingPhase
    @Binding var localeIdentifier: String

    var body: some View {
        Color.clear
            .onAppear {
                phase = meeting.phase
                localeIdentifier = meeting.localeIdentifier
            }
            .onChange(of: meeting.phase) { _, newValue in phase = newValue }
            .onChange(of: meeting.localeIdentifier) { _, newValue in
                localeIdentifier = newValue
            }
    }
}

/// The toolbar's recording controls, isolated into their own view so only
/// this small piece re-renders on the coordinator's meter ticks; `LibraryView`
/// itself no longer holds `MeetingCoordinator` at all (see
/// `MeetingPhaseObserver`).
private struct LibraryRecordingToolbar: View {
    @EnvironmentObject private var meeting: MeetingCoordinator
    @EnvironmentObject private var shortcuts: ShortcutStore
    let createNote: (NoteTemplate) -> Void

    var body: some View {
        if meeting.phase.isRecording {
            Button {
                meeting.togglePause()
            } label: {
                Label(
                    meeting.isPaused ? "Resume" : "Pause",
                    systemImage: meeting.isPaused
                        ? "play.fill"
                        : "pause.fill"
                )
            }
            .disabled(meeting.pauseTransitionInFlight)

            Button {
                meeting.stopRecording()
            } label: {
                Label("Finish", systemImage: "stop.fill")
            }
            .foregroundStyle(NookPalette.danger)
            .disabled(meeting.pauseTransitionInFlight)
            .help("Stop recording and create notes")
        } else {
            Menu {
                ForEach(NoteTemplate.allCases) { template in
                    Button(template.menuTitle) {
                        createNote(template)
                    }
                }
            } label: {
                Label("New Note", systemImage: "square.and.pencil")
            }
            .disabled(isProcessing)
            .keyboardShortcut(
                shortcuts.binding(for: .newNote).keyEquivalent,
                modifiers: shortcuts.binding(for: .newNote).eventModifiers
            )
            .help("Create a local note from a starting point")
        }
    }

    private var isProcessing: Bool {
        if case .processing = meeting.phase { return true }
        return false
    }
}

/// The sidebar's "Now" row, isolated into its own view so only this small
/// section re-renders on the coordinator's changes (phase, pause, live
/// notes) instead of the sidebar's note grouping and filtering above it.
/// The row's elapsed clock ticks once a second from `MeetingLiveSignals`,
/// which `LiveSidebarRow` observes on its own; this section must not read
/// the coordinator's `elapsed` forwarder, which does not subscribe a view.
private struct LibraryLiveSection: View {
    @EnvironmentObject private var meeting: MeetingCoordinator
    let selection: LibrarySelection?

    var body: some View {
        if meeting.phase.presentsLiveActivity {
            Section {
                LiveSidebarRow(
                    phase: meeting.phase,
                    live: meeting.live,
                    isPaused: meeting.isPaused,
                    isSelected: selection == .live
                )
                .tag(LibrarySelection.live)
            } header: {
                librarySidebarSectionHeader("Now")
            }
        }
    }
}

/// The outcome of the last recovery action, under the recordings list.
///
/// The sidebar is narrow and its rows do not always grow to fit, so a failure
/// reason was cut off mid-sentence, and that sentence is the only clue to why
/// a recording would not recover. A few lines show in place; clicking opens
/// the whole message, which can be selected or copied from there, from the
/// row's context menu, or read in its tooltip.
private struct RecoveryMessageRow: View {
    let message: String
    @State private var showsFullMessage = false

    var body: some View {
        Button {
            showsFullMessage = true
        } label: {
            Label {
                Text(message)
                    .font(.caption)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } icon: {
                Image(systemName: "info.circle")
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(message)
        .accessibilityLabel(message)
        .accessibilityHint("Shows the full message")
        .contextMenu {
            Button("Copy Message") { Self.copy(message) }
        }
        .popover(isPresented: $showsFullMessage, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: NookSpacing.small) {
                ScrollView {
                    Text(message)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 240)
                HStack {
                    Spacer()
                    Button("Copy") { Self.copy(message) }
                }
            }
            .padding()
            .frame(width: 320)
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A quiet, actionable place for recordings that never became notes.
///
/// Recovery belongs beside the library's notes because that is where a person
/// will look for something that was kept but never written up. It remains a
/// small section, present only while there is something to act on, and keeps
/// its destructive confirmation local to the controls that can trigger it.
private struct LibraryRecoverySection: View {
    @ObservedObject var recovery: RecordingRecovery
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let localeIdentifier: String
    @State private var pendingDeletion: OrphanedRecording?
    @State private var showsAll = false

    private static let visibleOrphanLimit = 3

    @ViewBuilder
    var body: some View {
        if !recovery.orphans.isEmpty || !recovery.cleanupFailures.isEmpty {
            Section {
                ForEach(visibleOrphans) { orphan in
                    recoveryRow(for: orphan)
                }

                ForEach(recovery.cleanupFailures) { failure in
                    cleanupFailureRow(for: failure)
                }

                if recovery.orphans.count > visibleOrphans.count {
                    Button("Show \(recovery.orphans.count - visibleOrphans.count) more recordings") {
                        withAnimation(NookMotion.quickAnimation(reduceMotion: reduceMotion)) {
                            showsAll = true
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(NookPalette.accent)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                    .accessibilityHint("Shows the remaining recordings that need attention")
                } else if showsAll,
                          recovery.orphans.count > Self.visibleOrphanLimit {
                    Button("Show Fewer Recordings") {
                        withAnimation(NookMotion.quickAnimation(reduceMotion: reduceMotion)) {
                            showsAll = false
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(NookPalette.accent)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }

                if let message = recovery.message {
                    RecoveryMessageRow(message: message)
                }

                if recovery.isWorking {
                    HStack(spacing: NookSpacing.small) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                        Text(
                            "Working through that recording locally. This can take a while."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                // The total size moved to the footer and the spoken value:
                // each row already names its own size.
                Label(
                    "Recordings need attention",
                    systemImage: "waveform.badge.exclamationmark"
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recordings need attention")
                .accessibilityValue(recoverySummary)
            } footer: {
                Text(recoveryFooter)
            }
            .alert(
                "Move this recording to the Trash?",
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                )
            ) {
                Button("Move to Trash", role: .destructive) {
                    if let orphan = pendingDeletion {
                        recovery.delete(orphan)
                    }
                    pendingDeletion = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingDeletion = nil
                }
            } message: {
                Text(
                    "This recording is the only copy of that conversation. It moves to the Trash and can be restored from there, or you can recover it as a note first."
                )
            }
        }
    }

    /// Laid out like a note row: when, then how much. Recover is the one
    /// action worth a button; Show in Finder and Delete live in the row's
    /// context menu and its ellipsis menu, where three bordered buttons
    /// used to crowd a 300 point sidebar. Delete still asks first.
    private func recoveryRow(for orphan: OrphanedRecording) -> some View {
        HStack(alignment: .center, spacing: NookSpacing.small) {
            VStack(alignment: .leading, spacing: 3) {
                Text(orphan.rowTitle())
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(orphan.rowDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .help(orphan.dateLabel)

            Button("Recover") {
                recover(orphan)
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(recovery.isWorking)
            .help("Recover this recording as a note.")
            .accessibilityLabel(
                "Recover recording from \(orphan.dateLabel) as a note"
            )

            Menu {
                secondaryActions(for: orphan)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .controlSize(.small)
            .fixedSize()
            .help("More actions for this recording")
            .accessibilityLabel("More actions for recording from \(orphan.dateLabel)")
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Recover as Note") { recover(orphan) }
                .disabled(recovery.isWorking)
            secondaryActions(for: orphan)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show in Finder") {
            recovery.reveal(orphan)
        }
        .accessibilityAction(named: "Move to Trash") {
            guard !recovery.isWorking else { return }
            pendingDeletion = orphan
        }
    }

    private func recover(_ orphan: OrphanedRecording) {
        recovery.recover(orphan, localeIdentifier: localeIdentifier)
    }

    @ViewBuilder
    private func secondaryActions(for orphan: OrphanedRecording) -> some View {
        Button("Show in Finder") {
            recovery.reveal(orphan)
        }
        .accessibilityLabel("Show recording from \(orphan.dateLabel) in Finder")
        Divider()
        Button("Move to Trash…", role: .destructive) {
            pendingDeletion = orphan
        }
        .disabled(recovery.isWorking)
        .accessibilityLabel("Move recording from \(orphan.dateLabel) to the Trash")
    }

    private func cleanupFailureRow(
        for failure: RecoveryCleanupFailure
    ) -> some View {
        VStack(alignment: .leading, spacing: NookSpacing.xSmall) {
            HStack(alignment: .firstTextBaseline, spacing: NookSpacing.small) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(NookPalette.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Saved note: \(failure.noteTitle)")
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    Text(
                        "\(failure.dateLabel) · \(failure.sizeLabel) still in Nook"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    Text("Some files could not be removed after recovery.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: NookSpacing.xSmall)
            }

            Button("Show in Finder") {
                recovery.reveal(failure)
            }
            .controlSize(.small)
            .help("Reveal the files that could not be removed in Finder.")
            .accessibilityLabel(
                "Show files left after recovering \(failure.noteTitle) in Finder"
            )
        }
        .padding(.vertical, NookSpacing.xSmall)
        .accessibilityElement(children: .contain)
    }

    private var visibleOrphans: [OrphanedRecording] {
        showsAll
            ? recovery.orphans
            : Array(recovery.orphans.prefix(Self.visibleOrphanLimit))
    }

    private var recordingCountLabel: String {
        let count = recovery.orphans.count
        return "\(count) recording\(count == 1 ? "" : "s")"
    }

    private var recoverySummary: String {
        var parts: [String] = []
        if !recovery.orphans.isEmpty {
            parts.append("\(recordingCountLabel) without notes")
        }
        if !recovery.cleanupFailures.isEmpty {
            let count = recovery.cleanupFailures.count
            parts.append(
                "\(count) cleanup issue\(count == 1 ? "" : "s")"
            )
        }
        parts.append("\(recovery.totalSizeLabel) total")
        return parts.joined(separator: ", ")
    }

    private var recoveryContext: String {
        if !recovery.cleanupFailures.isEmpty {
            if recovery.orphans.isEmpty {
                return recovery.cleanupFailures.count == 1
                    ? "A note was saved, but one or more files from its recovery could not be removed."
                    : "Notes were saved, but some recovery files could not be removed."
            }
            return "Some recovered notes still have files that could not be removed."
        }
        if recovery.orphans.count == 1 {
            return "Nook has no matching note for this recording. Processing may have been interrupted, or the original note may have been deleted."
        }
        return "Nook has no matching notes for these recordings. Processing may have been interrupted, or the original notes may have been deleted."
    }

    private var recoveryFooter: String {
        var text = recoveryContext
        if !recovery.orphans.isEmpty {
            text += " Recover a recording as a note, or use its menu to show it in Finder or move it to the Trash. \(recovery.totalSizeLabel) in total."
        }
        if !recovery.cleanupFailures.isEmpty {
            text += " Show the remaining files in Finder to inspect them."
        }
        return text
    }
}

/// Shared header styling for `LibraryView`'s own sections and for
/// `LibraryLiveSection`, which cannot call a private method on the view.
private func librarySidebarSectionHeader(_ title: String) -> some View {
    Text(title)
}

/// Laid out like a Voice Memos row: title, then date and duration. Colours
/// are hierarchical styles, so the system selection highlight inverts them
/// in active and inactive windows without any per-row bookkeeping.
private struct MeetingRow: View {
    let note: MeetingNote
    let isSelected: Bool
    var showsFileIdentity = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(note.title)
                .font(.body.weight(.medium))
                .lineLimit(1)

            if showsFileIdentity, let file = note.fileURL {
                Label(file.lastPathComponent, systemImage: "doc.on.doc")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(file.path)
            }

            HStack(spacing: 6) {
                Text(note.startedAt, format: .dateTime.hour().minute())
                if !note.sourceApp.isEmpty {
                    Text(note.sourceApp)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(note.durationLabel)
                    .monospacedDigit()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Observes `MeetingLiveSignals` for the elapsed clock in its detail line,
/// so that object's meter, caption and clock publishes re-render this row
/// alone rather than the sidebar around it.
private struct LiveSidebarRow: View {
    let phase: MeetingPhase
    @ObservedObject var live: MeetingLiveSignals
    let isPaused: Bool
    let isSelected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .symbolEffect(
                    .pulse,
                    isActive: phase.isRecording
                        && !isPaused
                        && !reduceMotion
                )
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(detail)")
    }

    private var title: String {
        switch phase {
        case .recording(let title, _): title
        case .processing: "Creating your notes"
        case .failed: "Recording needs attention"
        default: "Live meeting"
        }
    }

    private var detail: String {
        if phase.isRecording {
            return "\(isPaused ? "Paused" : "Live") · \(NookElapsedTime.clock(live.elapsed))"
        }
        if case .processing(let step) = phase { return step.rawValue }
        return "Open for details"
    }

    private var symbol: String {
        switch phase {
        case .recording: isPaused ? "pause.fill" : "waveform"
        case .failed: "exclamationmark"
        default: "sparkles"
        }
    }

    private var tint: Color {
        switch phase {
        case .recording:
            isPaused ? NookPalette.warning : NookPalette.danger
        case .failed: NookPalette.accent
        default: NookPalette.voiceSelf
        }
    }
}

private struct EmptyLibraryView: View {
    let startRecording: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasAppeared = false

    var body: some View {
        ZStack {
            NookAmbientBackground()

            VStack(spacing: 20) {
                NookPresence(state: .resting, size: 68)

                VStack(spacing: 9) {
                    Text("Meetings, tucked away.")
                        .font(.title2.weight(.semibold))
                    Text("When a meeting begins, Nook keeps up with the words and tucks the useful parts into a local Markdown note.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: 470)
                }

                Button(action: startRecording) {
                    Label("Record your first meeting", systemImage: "waveform.badge.mic")
                        .padding(.horizontal, 5)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(50)
            .opacity(hasAppeared ? 1 : 0)
            .offset(y: hasAppeared ? 0 : 8)
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.65)) {
                hasAppeared = true
            }
        }
    }
}

/// One unfinished action item in the sidebar: tickable, jumpable, exportable,
/// and datable so follow-through has a clock on it.
private struct OpenActionRow: View {
    let entry: OpenAction
    let exported: Bool
    let onToggle: () -> Void
    let onSelect: () -> Void
    let onSendToReminders: () -> Void
    let onSetDue: (Date) -> Void
    let onClearDue: () -> Void

    @State private var showsDuePicker = false
    @State private var pickerDate = Date().addingTimeInterval(86_400)

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Button(action: onToggle) {
                Image(systemName: "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(NookPalette.accent)
                    // The glyph stays small; the frame is the hit target.
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Mark as done")
            .accessibilityLabel("Mark \(entry.displayText) as done")

            // A real button, not a tap gesture on a stack. The gesture was
            // invisible to VoiceOver and to the keyboard, so the only way to
            // open the note from here was the pointer.
            Button(action: onSelect) {
                let parsed = ActionItemOwner.parse(entry.displayText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(parsed.displayTask)
                        .font(.callout)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        // Whose it is, then where it came from.
                        Text([parsed.owner, entry.noteTitle].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !dueChip.text.isEmpty {
                            Text(dueChip.text)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(
                                    dueChip.isOverdue
                                        ? NookPalette.danger : .secondary
                                )
                                .accessibilityLabel(
                                    dueChip.isOverdue
                                        ? "Overdue: \(dueChip.text)"
                                        : dueChip.text
                                )
                        }
                    }
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open note")
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button {
                onSendToReminders()
            } label: {
                Label(
                    exported ? "Sent to Reminders" : "Send to Reminders",
                    systemImage: exported
                        ? "checkmark.circle" : "square.and.arrow.up"
                )
            }
            .disabled(exported)

            Divider()
            Button("Due Today") { onSetDue(Calendar.current.startOfDay(for: Date())) }
            Button("Due Tomorrow") { onSetDue(tomorrow()) }
            Button("Due Next Week") { onSetDue(nextWeek()) }
            Button("Choose Date…") {
                pickerDate = entry.dueDate ?? tomorrow()
                showsDuePicker = true
            }
            if entry.dueDate != nil {
                Button("Remove Due Date", role: .destructive) {
                    onClearDue()
                }
            }
        }
        .popover(isPresented: $showsDuePicker) {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker(
                    "Due",
                    selection: $pickerDate,
                    displayedComponents: [.date]
                )
                HStack {
                    Spacer()
                    Button("Cancel") { showsDuePicker = false }
                    Button("Set Due Date") {
                        showsDuePicker = false
                        onSetDue(Calendar.current.startOfDay(for: pickerDate))
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
            .frame(width: 260)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the meeting note")
        // The row reads as one element, so VoiceOver reaches the tick, the
        // note, and the export through actions instead of a flattened,
        // unlabeled blob.
        .accessibilityAction(named: "Open note") { onSelect() }
        .accessibilityAction(named: "Mark as done") { onToggle() }
        .accessibilityAction(named: "Send to Reminders") {
            onSendToReminders()
        }
    }

    private var dueChip: (text: String, isOverdue: Bool) {
        entry.dueChip()
    }

    private func tomorrow() -> Date {
        Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
    }

    private func nextWeek() -> Date {
        Calendar.current.date(byAdding: .day, value: 7, to: Calendar.current.startOfDay(for: Date()))!
    }
}

/// Picks which saved note folds into the merge target.
///
/// Deliberately plain: a list, a selection, and two verbs. The destructive
/// half is stated in the button, and the confirmation copy after the merge
/// reports anything the user should know about kept audio.
private struct NoteMergePickerView: View {
    let target: MeetingNote
    let candidates: [MeetingNote]
    let onMerge: (MeetingNote) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: MeetingNote.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Merge into \"\(target.title)\"")
                    .font(NookType.title)
                    .lineLimit(2)
                Text(
                    "Both notes become one. Transcripts, moments, personal notes, and action items are combined, kept audio is joined into a single recording, and the summary is written again from everything. A title you typed is kept. The combined note is filed under whichever meeting started first, and the other note moves to the Trash."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            List(candidates, selection: $selectedID) { candidate in
                HStack(spacing: 9) {
                    Image(systemName: candidate.kind.symbol)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.title)
                            .lineLimit(1)
                        Text(
                            candidate.startedAt.formatted(
                                date: .abbreviated,
                                time: .shortened
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .tag(candidate.id)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 220)

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Merge Note") {
                    guard
                        let absorbed = candidates.first(
                            where: { $0.id == selectedID }
                        )
                    else { return }
                    dismiss()
                    onMerge(absorbed)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedID == nil)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}

enum LibraryFolderCopy {
    static func deletionMessage(noteCount: Int) -> String {
        switch noteCount {
        case 0:
            "The empty folder is removed from your notes folder."
        case 1:
            "Its note moves back to your library. No notes are deleted."
        default:
            "Its \(noteCount) notes move back to your library. No notes are deleted."
        }
    }
}

/// A folder in the sidebar. A button rather than a list selection: the
/// sidebar's selection is the open note, and a folder only narrows the list.
private struct LibraryFolderRow: View {
    let title: String
    let systemImage: String
    let count: Int?
    let isSelected: Bool
    let isDropTarget: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Label {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: isSelected ? "\(systemImage).fill" : systemImage)
                        .foregroundStyle(NookPalette.accent)
                }
                Spacer(minLength: 4)
                if let count {
                    Text(count, format: .number)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fontWeight(isSelected ? .semibold : .regular)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(NookPalette.accent.opacity(isDropTarget ? 0.28 : isSelected ? 0.14 : 0))
                .padding(.horizontal, 8)
        )
        .accessibilityLabel(count.map { "\(title), \($0) notes" } ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
