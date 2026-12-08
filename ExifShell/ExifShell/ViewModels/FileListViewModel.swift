import Foundation
import SwiftUI
import UniformTypeIdentifiers

// ============================================================================
// FileListViewModel
// ============================================================================
// @MainActor @Observable view model that owns all application state:
//   - files: [ImageFile] — the source-of-truth file list
//   - selectedFile / selectedFiles — single-selection for preview, multi-selection for bulk edit
//   - bulkEditValue / bulkEditMode — state backing the bulk edit UI in ContentView
//   - isLoading / isSaving / isRenaming — operation progress flags
//
// Key methods:
//   - importFiles(_:) / importFolder(_:) — validates, deduplicates, batch-reads metadata
//   - removeSelected() / clearAll() — list management
//   - applyBulkEdit() / applyBulkEditDescription() — bulk set values on selected files
//   - copyCreateDateToDateTimeOriginalSelection() / copyModifyDate...() — copy source dates
//   - sanitiseSelected() / sanitiseAll() — normalise dates/sync descriptions
//
// Save logic is in FileListViewModel+Save.swift:
//   - saveAll() / saveSelected() — groups dirty files by value for efficient ExifTool batch writes
//
// Rename logic is in FileListViewModel+Rename.swift:
//   - renameAll() / renameSelected() — renames files to {CreateDate}_{###}_{Description}.{ext}
//
// SORTING:
//   sortedFiles is cached and only re-computed when:
//   - sortKey or sortAscending changes
//   - files array is mutated (import, remove, clear)
//
// Types consumed:
//   - ImageFile (ExifShell/Models/ImageFile.swift)
//   - ExifToolService (ExifShell/Services/ExifToolService.swift)
//
// Used by:
//   - ContentView (ExifShell/ContentView.swift)
//   - FileTableView (ExifShell/Views/FileTableView.swift)
//   - PreviewPanel (ExifShell/Views/PreviewPanel.swift)
//   - BulkEditDateBar (ExifShell/Views/BulkEditDateBar.swift)
//   - BulkEditDescriptionBar (ExifShell/Views/BulkEditDescriptionBar.swift)
// ============================================================================

@MainActor
@Observable
class FileListViewModel {

    var files: [ImageFile] = [] {
        didSet { invalidateSort() }
    }

    // MARK: - Sorting

    enum SortKey {
        case filename
        case originalDateTime
        case description
        case camera
        /// Sorts mismatched files to the top when ascending (or bottom when descending).
        case mismatched
    }

    /// Current sort key (defaults to filename).
    var sortKey: SortKey = .filename {
        didSet { invalidateSort() }
    }
    /// Whether sort is ascending.
    var sortAscending: Bool = true {
        didSet { invalidateSort() }
    }

    /// Private cache used by `sortedFiles`.
    private var _sortedFilesCache: [ImageFile] = []
    /// Incremented each time the sort cache should be rebuilt.
    /// `sortedFiles` always reads this property so the observation system
    /// always tracks it as a dependency, ensuring the view re-evaluates
    /// when invalidation occurs.
    private var _sortVersion = 0 {
        didSet { _sortedFilesCache = [] }
    }

    /// Cached quick stats used by `imageCount`, `videoCount`, `dirtyCount`,
    /// and `mismatchedCount`. Rebuilt by `recomputeStats()` in
    /// `_statsVersion.didSet` so the O(n) scan happens once per invalidation
    /// rather than on every SwiftUI body evaluation.
    private struct FileStats {
        var imageCount = 0
        var videoCount = 0
        var dirtyCount = 0
        var mismatchedCount = 0
        var dtoFixCount = 0
    }

    private var _cachedStats = FileStats()
    /// Incremented whenever file-level state changes that could affect quick stats.
    /// `_statsVersion.didSet` eagerly recomputes the cached counts so getters are O(1).
    private var _statsVersion = 0 {
        didSet { recomputeStats() }
    }

    /// Single-pass recompute of all quick stats. Called only on invalidation,
    /// not on every view evaluation.
    private func recomputeStats() {
        var stats = FileStats()
        for file in files {
            switch file.mediaType {
            case .image: stats.imageCount += 1
            case .video: stats.videoCount += 1
            }
            if file.isDirty { stats.dirtyCount += 1 }
            if file.hasMismatchedExtension { stats.mismatchedCount += 1 }
            if file.dateNeedsFix { stats.dtoFixCount += 1 }
        }
        _cachedStats = stats
    }

    /// Marks the sort cache as stale so it will be rebuilt on the next read.
    /// Also invalidates quick stats — all in-file mutation points that change
    /// sort-relevant state also change stat-relevant state.
    func invalidateSort() {
        _sortVersion &+= 1
        _statsVersion &+= 1
    }

    /// Toggle sorting for a given key: if the same key is tapped, flip order; otherwise set to ascending.
    func toggleSort(_ key: SortKey) {
        if sortKey == key {
            sortAscending.toggle()
        } else {
            sortKey = key
            sortAscending = true
        }
    }

    /// Returns the files array sorted according to `sortKey` and `sortAscending`.
    /// Uses a cached result that is only rebuilt when necessary (not on every keystroke).
    /// Always reads `_sortVersion` so the observation system tracks the dependency.
    var sortedFiles: [ImageFile] {
        // Read _sortVersion so the observation system tracks it as a dependency.
        // The value is not used directly — _sortVersion.didSet clears the cache,
        // so a stale cache is detected by .isEmpty below.
        let _ = _sortVersion
        if _sortedFilesCache.isEmpty {
            _sortedFilesCache = files.sorted { a, b in
                let cmp: ComparisonResult
                switch sortKey {
                case .filename:
                    cmp = a.filename.localizedCaseInsensitiveCompare(b.filename)
                case .description:
                    cmp = a.description.localizedCaseInsensitiveCompare(b.description)
                case .originalDateTime:
                    let da = Self.exifDateFormatter.date(from: a.dateTimeOriginal)
                    let db = Self.exifDateFormatter.date(from: b.dateTimeOriginal)
                    if let da, let db {
                        if da == db { cmp = .orderedSame }
                        else { cmp = da < db ? .orderedAscending : .orderedDescending }
                    } else if let _ = da {
                        cmp = .orderedAscending
                    } else if let _ = db {
                        cmp = .orderedDescending
                    } else {
                        cmp = a.filename.localizedCaseInsensitiveCompare(b.filename)
                    }
                case .camera:
                    let ca = "\(a.readOnly.cameraModel ?? "")"  // Sort by model only (most identifiable)
                    let cb = "\(b.readOnly.cameraModel ?? "")"
                    cmp = ca.localizedCaseInsensitiveCompare(cb)
                case .mismatched:
                    // Sort mismatched files first (ascending) / last (descending).
                    switch (a.hasMismatchedExtension, b.hasMismatchedExtension) {
                    case (true, false): cmp = .orderedAscending
                    case (false, true): cmp = .orderedDescending
                    default: cmp = a.filename.localizedCaseInsensitiveCompare(b.filename)
                    }
                }

                return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
        }
        return _sortedFilesCache
    }

    var selectedFile: ImageFile? {
        didSet { clearFeedback() }
    }
    var selectedFiles: [ImageFile] = []
    var isLoading = false

    /// Incremented by `clearAll()` to invalidate in-flight metadata loads.
    /// Background import chunks compare against the generation they started
    /// with and stop applying results once it has moved on, so clearing the
    /// list mid-load can't resurrect stale rows or a stale "Loaded" message.
    private var loadGeneration = 0
    var statusMessage: String?
    var operationMessage: String?
    var operationProgress: Double?
    var isSaving = false
    /// Whether rename is currently running.
    var isRenaming = false
    /// Whether an extension-fix operation is currently running.
    var isFixingExtensions = false
    /// Whether sanitise is currently running.
    var isSanitising = false
    /// Whether a DTO date-format fix is currently running.
    var isFixingDTO = false
    /// Tracks the most recent extension fix rename pairs (oldURL → newURL)
    /// so the user can undo a fix operation. Cleared when a new fix runs.
    var lastExtensionFixUndo: [(oldURL: URL, newURL: URL)] = []

    /// Returns true when an extension fix operation can be undone.
    var canUndoExtensionFix: Bool {
        !lastExtensionFixUndo.isEmpty
    }

    /// Controls the confirmation dialog shown before running "Fix All".
    /// Set to `true` from the button action; the dialog calls
    /// `fixExtensionsAll()` on confirm or resets to `false` on cancel.
    var showFixAllConfirmation = false
    var lastSaveFeedback: SaveFeedback?
    var lastDescriptionSaveFeedback: SaveFeedback?
    /// Stores the full error output from the last failed operation (ExifTool stderr/stdout).
    /// Displayed alongside status messages containing ❌ so users can copy the details.
    var lastErrorDetail: String?

    // MARK: - Quick Stats

    /// Number of image files currently loaded.
    var imageCount: Int {
        _ = _statsVersion
        return _cachedStats.imageCount
    }

    /// Number of video files currently loaded.
    var videoCount: Int {
        _ = _statsVersion
        return _cachedStats.videoCount
    }

    /// Number of files with unsaved changes.
    var dirtyCount: Int {
        _ = _statsVersion
        return _cachedStats.dirtyCount
    }

    /// Number of selected files with unsaved changes.
    var selectedDirtyCount: Int { selectedFiles.filter(\.isDirty).count }

    /// Number of files whose actual content type (detected by ExifTool)
    /// doesn't match their filename suffix (e.g. a JPEG with a `.heic` suffix).
    var mismatchedCount: Int {
        _ = _statsVersion
        return _cachedStats.mismatchedCount
    }

    /// Number of selected files whose actual content type doesn't match
    /// their filename suffix.
    var selectedMismatchedCount: Int { selectedFiles.filter(\.hasMismatchedExtension).count }

    /// Number of files whose DateTimeOriginal format is invalid
    /// (e.g. XMP ISO 8601 dates like `2010-03-27T01:40:19+00:00`).
    var dtoFixCount: Int {
        _ = _statsVersion
        return _cachedStats.dtoFixCount
    }

    /// The bulk-edit date value being typed (shown in the DateTimeOriginal toolbar when multiple files are selected).
    var bulkEditValue: String = ""

    /// The bulk-edit description value being typed (shown in the Description toolbar when multiple files are selected).
    var bulkEditDescriptionValue: String = ""

    /// Label text used for bulk edit actions, based on the selected files.
    var bulkEditDateLabel: String {
        if selectedFiles.isEmpty {
            return "DateTimeOriginal"
        }
        let quickTimeSelected = selectedFiles.contains { $0.mediaType == .video && $0.usesQuickTimeCreationDate }
        let imageSelected = selectedFiles.contains { $0.mediaType == .image }
        if quickTimeSelected && imageSelected {
            return "DateTimeOriginal / QuickTime:CreationDate"
        }
        return quickTimeSelected ? "QuickTime:CreationDate" : "DateTimeOriginal"
    }

    enum DateBulkEditMode: String, CaseIterable, Identifiable {
        case set = "Set"
        case offset = "Offset"

        var id: String { rawValue }
    }

    enum BulkOffsetUnit: String, CaseIterable, Identifiable {
        case hours = "Hours"
        case days = "Days"
        case months = "Months"

        var id: String { rawValue }
        var calendarComponent: Calendar.Component {
            switch self {
            case .hours: return .hour
            case .days: return .day
            case .months: return .month
            }
        }
    }

    var bulkEditMode: DateBulkEditMode = .set
    var bulkOffsetPositive = true
    var bulkOffsetAmount: String = ""
    var bulkOffsetUnit: BulkOffsetUnit = .hours

    // MARK: - Import

    func importFiles(_ urls: [URL]) {
        let supportedURLs = urls.filter { ExifToolService.isSupportedFile($0) }
        guard !supportedURLs.isEmpty else {
            statusMessage = "No supported files found in drop."
            return
        }

        // Dedupe within the drop itself (order-preserving), not just against
        // already-loaded files — duplicate URLs downstream trap in
        // Dictionary construction and would double-append placeholders.
        var seenURLs = Set<URL>()
        let uniqueURLs = supportedURLs.filter { seenURLs.insert($0).inserted }
        let existingURLs = Set(files.map(\.url))
        let newURLs = uniqueURLs.filter { !existingURLs.contains($0) }
        let reloadURLs = uniqueURLs.filter { existingURLs.contains($0) }
        guard !newURLs.isEmpty || !reloadURLs.isEmpty else {
            statusMessage = "No supported files found in drop."
            return
        }

        isLoading = true
        let initialMessage = newURLs.isEmpty ? "Refreshing metadata for \(reloadURLs.count) file(s)..." : "Loading \(newURLs.count) file(s)..."
        beginOperation(message: initialMessage, determinate: true)

        let placeholders = newURLs.map { url in
            ImageFile(
                url: url,
                mediaType: ExifToolService.mediaType(for: url),
                dateTimeOriginal: "",
                description: ""
            )
        }
        files.append(contentsOf: placeholders)
        let generation = loadGeneration
        let placeholdersByURL: [URL: ImageFile] = Dictionary(
            placeholders.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let reloadByURL: [URL: ImageFile] = Dictionary(
            files.filter { reloadURLs.contains($0.url) }.map { ($0.url, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        Task {
            // If ExifTool is unavailable, surface a helpful status message so users
            // understand why metadata fields may be empty.
            if let err = ExifToolService.availabilityError() {
                isLoading = false
                endOperation(successMessage: nil)
                statusMessage = err
                for file in placeholders { file.markClean() }
                return
            }

            // Progressive apply: each chunk's metadata lands on its rows as
            // soon as it is read, instead of all values popping in at the end.
            let newResult = await loadMetadata(for: newURLs, generation: generation) { chunk in
                guard generation == self.loadGeneration else { return }
                self.applyMetadata(chunk, to: chunk.keys.compactMap { placeholdersByURL[$0] })
            }
            guard generation == loadGeneration else { return }
            let reloadResult = await loadMetadata(for: reloadURLs, generation: generation) { chunk in
                guard generation == self.loadGeneration else { return }
                self.applyMetadata(chunk, to: chunk.keys.compactMap { reloadByURL[$0] })
            }
            guard generation == loadGeneration else { return }
            let failedCount = newResult.failedCount + reloadResult.failedCount

            isLoading = false
            let successMessage: String
            switch (newURLs.count, reloadURLs.count) {
            case (0, let reloadCount):
                successMessage = "Refreshed metadata for \(reloadCount) file(s)."
            case (let newCount, 0):
                successMessage = "Loaded \(newCount) file(s)."
            default:
                successMessage = "Loaded \(newURLs.count) new file(s) and refreshed metadata for \(reloadURLs.count) existing file(s)."
            }
            if failedCount > 0 {
                endOperation(successMessage: successMessage + " ⚠️ \(failedCount) file(s) could not be read (metadata left blank/unchanged).")
            } else {
                endOperation(successMessage: successMessage)
            }
        }
    }

    func importFolder(_ url: URL) {
        // Scan off the main actor: enumerating a large/network folder
        // synchronously froze the UI before the loading overlay could appear.
        let generation = loadGeneration
        isLoading = true
        beginOperation(message: "Scanning folder…", determinate: false)
        Task {
            let urls = await runBackground { () -> [URL] in
                let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
                var found: [URL] = []
                while let fileURL = enumerator?.nextObject() as? URL {
                    if ExifToolService.isSupportedFile(fileURL) { found.append(fileURL) }
                }
                return found
            }
            guard generation == loadGeneration else { return }
            guard !urls.isEmpty else {
                isLoading = false
                endOperation(successMessage: "No supported files found in folder.")
                return
            }
            importFiles(urls)
        }
    }

    private let metadataBatchSize = 200

    /// Splits an array into chunks of `metadataBatchSize`.
    /// Eliminates the duplicated `stride` pattern across loadMetadata,
    /// sanitiseSelectedAsync, and renameAllAsync.
    ///
    /// Increasing the batch size helps keep ExifTool invocations efficient
    /// for dozens of files at once.
    func chunked<T>(_ array: [T]) -> [[T]] {
        stride(from: 0, to: array.count, by: metadataBatchSize).map { start in
            Array(array[start..<min(start + metadataBatchSize, array.count)])
        }
    }

    /// Reads metadata in chunks of `metadataBatchSize`, invoking `onChunk`
    /// with each chunk's results as soon as it is decoded (progressive apply).
    /// Returns the merged dictionary plus the number of files whose read
    /// failed (`readFailed` entries — failed chunks must not blank real data).
    /// When `generation` is provided and `loadGeneration` moves on (clearAll
    /// mid-load), stops reading further chunks and returns what it has.
    private func loadMetadata(
        for urls: [URL],
        generation: Int? = nil,
        onChunk: (([URL: ExifToolService.FileMetadata]) -> Void)? = nil
    ) async -> (metadata: [URL: ExifToolService.FileMetadata], failedCount: Int) {
        var merged: [URL: ExifToolService.FileMetadata] = [:]
        var failedCount = 0
        let chunks = chunked(urls)

        for (index, chunk) in chunks.enumerated() {
            if let generation, generation != loadGeneration { break }
            let batchMetadata = await runBackground { ExifToolService.readAllMetadata(from: chunk) }
            for (url, metadata) in batchMetadata {
                merged[url] = metadata
            }
            failedCount += batchMetadata.values.filter(\.readFailed).count
            onChunk?(batchMetadata)
            if let generation, generation != loadGeneration { break }
            let loadedCount = min((index + 1) * metadataBatchSize, urls.count)
            updateOperation(
                progress: Double(index + 1) / Double(chunks.count),
                message: "Reading metadata (\(loadedCount)/\(urls.count))..."
            )
        }

        return (merged, failedCount)
    }

    /// Applies a metadata dictionary to the given file instances, marking them clean.
    private func applyMetadata(_ metadata: [URL: ExifToolService.FileMetadata], to files: [ImageFile]) {
        for file in files {
            // Skip readFailed sentinels: a failed chunk must leave existing
            // values (and dirty state) untouched rather than blanking rows
            // with empty strings and marking them clean.
            if let m = metadata[file.url], !m.readFailed {
                file.dateTimeOriginal = m.dateTimeOriginal ?? ""
                // For HEIC/HEIF files, the description lives in XMP-dc:Description
                // rather than the EXIF Description tag. Fall back to it when
                // the standard Description tag is empty. NOTE: the Description
                // shortcut in ExifTool can resolve to an empty EXIF:ImageDescription
                // (returned as "", not nil) for HEIC files with an EXIF block,
                // so we must check `.isEmpty` rather than relying on nil coalescing.
                file.description = (m.description?.isEmpty == false)
                    ? m.description!
                    : (m.xmpDescription ?? "")

                var readOnly = ReadOnlyMetadata()
                readOnly.createDate = m.createDate
                readOnly.modifyDate = m.modifyDate
                readOnly.imageDescription = m.imageDescription
                readOnly.captionAbstract = m.captionAbstract
                readOnly.xmpDescription = m.xmpDescription
                readOnly.subject = m.subject
                readOnly.keywords = m.keywords
                readOnly.lastKeywordXMP = m.lastKeywordXMP
                readOnly.duration = m.duration
                if let w = m.imageWidth, let h = m.imageHeight {
                    readOnly.resolution = "\(w)×\(h)"
                }
                readOnly.fileModifyDate = m.fileModifyDate
                readOnly.dateSource = m.dateSource
                readOnly.cameraMake = m.cameraMake
                readOnly.cameraModel = m.cameraModel
                readOnly.actualFileType = m.fileType
                readOnly.actualFileExtension = m.fileTypeExtension
                file.readOnly = readOnly
                file.markClean()
            }
        }
        invalidateSort()
    }

    /// Lazily generates the preview thumbnail for a single selected file.
    /// Called by PreviewPanel when the selection changes; never at import
    /// time. Generation runs off-main; the result is assigned only if the
    /// file's URL is unchanged (it may have been renamed meanwhile).
    /// Convenience entry point for PreviewPanel's `.task`: loads the
    /// thumbnail for whatever is selected when the task runs (avoids
    /// capturing the non-Sendable `ImageFile` in the task closure).
    func loadThumbnailForSelected() async {
        guard let file = selectedFile else { return }
        await loadThumbnail(for: file)
    }

    func loadThumbnail(for file: ImageFile) async {
        guard !file.thumbnailAttempted else { return }
        file.thumbnailAttempted = true
        let url = file.url
        let mediaType = file.mediaType
        let image = await runBackground { ImageFile.makeThumbnail(for: url, mediaType: mediaType) }
        if file.url == url {
            file.thumbnail = image
        }
    }

    // MARK: - Remove / Clear

    /// Removes the selected files from the list.
    func removeSelected() {
        guard !selectedFiles.isEmpty else {
            statusMessage = "No files selected to remove."
            return
        }
        let idsToRemove = Set(selectedFiles.map(\.id))
        files.removeAll { idsToRemove.contains($0.id) }
        selectedFile = nil
        selectedFiles = []
        lastSaveFeedback = nil
        statusMessage = "Removed \(idsToRemove.count) file(s)."
        // files.didSet handles invalidation
    }

    /// Removes all loaded files and resets state.
    func clearAll() {
        // Invalidate any in-flight metadata load so its late results cannot
        // resurrect rows or an operation message after the clear.
        loadGeneration &+= 1
        isLoading = false
        files.removeAll()
        selectedFile = nil
        selectedFiles = []
        clearFeedback()
        bulkEditValue = ""
        bulkEditDescriptionValue = ""
        // files.didSet handles invalidation
    }

    // MARK: - Selection & Feedback

    func select(_ file: ImageFile?) {
        selectedFile = file
    }

    /// Selects all files whose actual content type doesn't match their filename suffix.
    func selectAllMismatched() {
        let mismatched = files.filter(\.hasMismatchedExtension)
        selectedFiles = mismatched
        selectedFile = mismatched.first
        if mismatched.isEmpty {
            statusMessage = "No mismatched files to select."
        } else {
            statusMessage = "Selected \(mismatched.count) mismatched file(s)."
        }
    }

    /// Clears transient save feedback when navigating away or re-selecting.
    func clearFeedback() {
        lastSaveFeedback = nil
        lastDescriptionSaveFeedback = nil
        lastErrorDetail = nil
        statusMessage = nil
        operationMessage = nil
        operationProgress = nil
    }

    /// Reverts the most recent extension-fix operation by renaming files
    /// back from their corrected extension to their original suffix.
    func undoExtensionFix() {
        guard !lastExtensionFixUndo.isEmpty else { return }
        guard !isFixingExtensions else { return }

        isFixingExtensions = true
        var undoneCount = 0

        for pair in lastExtensionFixUndo {
            // Only Undo moves back from an extension fix that hasn't been
            // overwritten by another operation.
            guard FileManager.default.fileExists(atPath: pair.newURL.path) else { continue }
            do {
                try FileManager.default.moveItem(at: pair.newURL, to: pair.oldURL)
                // Update any loaded ImageFile that points at the new URL
                if let idx = files.firstIndex(where: { $0.url == pair.newURL }) {
                    files[idx].updateURL(pair.oldURL)
                }
                undoneCount += 1
            } catch {
                // One failed rename shouldn't abort the rest of the undo
                continue
            }
        }

        invalidateSort()

        if undoneCount > 0 {
            statusMessage = "↩️ Undid extension fix on \(undoneCount) file(s)."
        } else {
            statusMessage = "Nothing to undo — files may have been moved or renamed since the fix."
        }

        lastExtensionFixUndo = []
        isFixingExtensions = false
    }

    func beginOperation(message: String, determinate: Bool = false) {
        operationMessage = message
        operationProgress = determinate ? 0 : nil
        statusMessage = nil
    }

    func updateOperation(progress: Double, message: String? = nil) {
        operationProgress = progress
        if let message {
            operationMessage = message
        }
    }

    func endOperation(successMessage: String?) {
        operationMessage = nil
        operationProgress = nil
        statusMessage = successMessage
    }

    func runBackground<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) {
            work()
        }.value
    }

    // MARK: - Bulk Edit

    /// Applies the current bulk edit settings to all currently selected files.
    func applyBulkEdit() {
        switch bulkEditMode {
        case .set:
            applyBulkSet()
        case .offset:
            applyBulkOffset()
        }
    }

    private func applyBulkSet() {
        let value = bulkEditValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else {
            statusMessage = "Enter a date value before applying."
            return
        }
        let targets = selectedFiles.filter { $0.dateTimeOriginal != value }
        guard !targets.isEmpty else {
            statusMessage = "All selected files already have this value."
            return
        }
        for file in targets {
            file.dateTimeOriginal = value
        }
        invalidateSort()
        statusMessage = "Applied to \(targets.count) file(s)."
    }

    private func applyBulkOffset() {
        let trimmedAmount = bulkOffsetAmount.trimmingCharacters(in: .whitespaces)
        guard let amount = Int(trimmedAmount), amount != 0 else {
            statusMessage = "Enter a non-zero offset amount."
            return
        }
        let signedAmount = bulkOffsetPositive ? amount : -amount
        let targets = selectedFiles
        guard !targets.isEmpty else {
            statusMessage = "No files selected."
            return
        }

        var appliedCount = 0
        var skippedCount = 0

        for file in targets {
            guard let originalDate = Self.exifDateFormatter.date(from: file.dateTimeOriginal) else {
                skippedCount += 1
                continue
            }
            guard let shiftedDate = Calendar.current.date(
                byAdding: bulkOffsetUnit.calendarComponent,
                value: signedAmount,
                to: originalDate
            ) else {
                skippedCount += 1
                continue
            }

            let newValue = Self.exifDateFormatter.string(from: shiftedDate)
            if newValue != file.dateTimeOriginal {
                file.dateTimeOriginal = newValue
                appliedCount += 1
            }
        }

        if appliedCount > 0 {
            invalidateSort()
            let sign = bulkOffsetPositive ? "+" : "−"
            statusMessage = "Applied \(sign)\(amount) \(bulkOffsetUnit.rawValue.lowercased()) to \(appliedCount) file(s)."
        } else if skippedCount > 0 {
            statusMessage = "No valid DateTimeOriginal values could be offset."
        } else {
            statusMessage = "Offset did not change any files."
        }
    }

    /// Applies the current `bulkEditDescriptionValue` to descriptions of all currently selected files.
    func applyBulkEditDescription() {
        let value = bulkEditDescriptionValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else {
            statusMessage = "Enter a description value before applying."
            return
        }
        let targets = selectedFiles.filter { $0.description != value }
        guard !targets.isEmpty else {
            statusMessage = "All selected files already have this description."
            return
        }
        for file in targets {
            file.description = value
        }
        invalidateSort()
        statusMessage = "Applied description to \(targets.count) file(s)."
    }

    // MARK: - Date helpers

    /// Copies CreateDate into DateTimeOriginal for each selected file.
    func copyCreateDateToDateTimeOriginalSelection() {
        copyDateFieldToDateTimeOriginal(
            sourceKeyPath: \ImageFile.readOnly.createDate,
            label: "Create Date"
        )
    }

    /// Copies ModifyDate into DateTimeOriginal for each selected file.
    func copyModifyDateToDateTimeOriginalSelection() {
        copyDateFieldToDateTimeOriginal(
            sourceKeyPath: \ImageFile.readOnly.modifyDate,
            label: "Modify Date"
        )
    }

    /// Copies FileModifyDate into DateTimeOriginal for each selected file.
    func copyFileModifyDateToDateTimeOriginalSelection() {
        copyDateFieldToDateTimeOriginal(
            sourceKeyPath: \ImageFile.readOnly.fileModifyDate,
            label: "File Modification Date/Time"
        )
    }

    private func copyDateFieldToDateTimeOriginal(
        sourceKeyPath: KeyPath<ImageFile, String?>,
        label: String
    ) {
        let targets = selectedFiles.filter { $0[keyPath: sourceKeyPath]?.isEmpty == false }
        guard !targets.isEmpty else {
            statusMessage = "\(label) is unavailable for the selected file(s)."
            return
        }

        var updatedCount = 0
        for file in selectedFiles {
            guard let value = file[keyPath: sourceKeyPath], !value.isEmpty else {
                continue
            }
            if file.dateTimeOriginal != value {
                file.dateTimeOriginal = value
                updatedCount += 1
            }
        }

        if updatedCount > 0 {
            invalidateSort()
            statusMessage = "Copied \(label) into DateTimeOriginal for \(updatedCount) file(s)."
        } else {
            statusMessage = "Selected files already have matching DateTimeOriginal values."
        }
    }

    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    // MARK: - Sanitise

    /// Sanitises the currently selected files by normalising date formats,
    /// propagating dates, clearing offset tags (images), and syncing descriptions.
    ///
    /// This fixes files with XMP-style ISO 8601 dates (e.g. `2010-03-27T01:40:19+00:00`)
    /// that the app's date formatter cannot parse, causing the Offset feature to skip them.
    ///
    /// Process:
    ///   1. Saves any dirty files first so in-memory changes are on disk
    ///   2. Runs ExifTool sanitise in batches of 80 with live determinate progress
    ///   3. Re-reads all metadata from disk to refresh the display
    func sanitiseSelected() {
        Task { await sanitiseSelectedAsync() }
    }

    /// Sanitises all loaded files by normalising date formats, propagating dates,
    /// clearing offset tags (images), and syncing descriptions.
    func sanitiseAll() {
        Task { await sanitiseAllAsync() }
    }

    private func sanitiseSelectedAsync() async {
        await sanitiseFiles(selectedFiles, emptyMessage: "No files selected to sanitise.")
    }

    private func sanitiseAllAsync() async {
        await sanitiseFiles(files, emptyMessage: "No files loaded to sanitise.")
    }

    private func sanitiseFiles(_ targets: [ImageFile], emptyMessage: String) async {
        guard !targets.isEmpty else {
            statusMessage = emptyMessage
            return
        }

        guard !isSanitising else { return }

        // Save only the dirty files among the targets — avoid saving
        // unrelated dirty files which would reset their dirty state.
        let dirtyTargets = targets.filter(\.isDirty)
        if !dirtyTargets.isEmpty {
            let saveSucceeded = await saveAllAsync(only: dirtyTargets)
            if !saveSucceeded { return }
        }

        // Filter out unwritable videos (AVI, MPEG — ExifTool can't write to these)
        let writableTargets = targets.filter { !ExifToolService.isUnwritableVideo($0.url) }
        let skippedCount = targets.count - writableTargets.count

        guard !writableTargets.isEmpty else {
            statusMessage = "ExifTool cannot write to AVI/MPEG containers. No files to sanitise."
            return
        }

        // Phase 1: Pre-write date tags for files whose date came from FileModifyDate,
        // OR files whose dateTimeOriginal contains a timezone offset (like
        // "2011:03:16 11:55:13+00:00"). These files have no embedded tag on disk
        // (fileModifyDate case), or have a date format that DateFmt cannot parse
        // (timezone-suffixed EXIF dates). In both cases we first write the
        // in-memory date value (stripped of timezone offset) to the appropriate
        // tag via a direct SET, then let the main sanitise pipeline normalise
        // via DateFmt (which only handles clean EXIF or ISO 8601 formats).
        //
        // Each file uses its OWN dateTimeOriginal — grouping by the stripped
        // value so files with matching dates are batched efficiently.
        //
        // IMPORTANT: For QuickTime videos, we write ONLY QuickTime:CreationDate
        // (not DateTimeOriginal) because -DateTimeOriginal= would create an XMP
        // tag in QuickTime containers, which ExifTool reads back in ISO 8601
        // format (e.g. "2011-03-16T11:55:13+00:00"), defeating the sanitise.
        let needsPreWrite = writableTargets.filter { file in
            guard !file.dateTimeOriginal.isEmpty else { return false }
            // Files with fileModifyDate source have no embedded tag — pre-write needed
            if file.readOnly.dateSource == .fileModifyDate { return true }
            // Files with non-EXIF date formats (ISO/T with dashes or timezone)
            // need a pre-write. Normalise to EXIF format and compare.
            let normalized = ExifToolService.normalizeToExifDate(file.dateTimeOriginal)
            return normalized != file.dateTimeOriginal
        }

        var preWriteError: String?

        if !needsPreWrite.isEmpty {
            updateOperation(
                progress: 0,
                message: "Preparing files with timezone-offset dates (\(needsPreWrite.count) file(s))..."
            )
            // Group files by their normalised EXIF date so files with
            // matching dates are written together in a single ExifTool call.
            let groupedByDate = Dictionary(grouping: needsPreWrite) {
                ExifToolService.normalizeToExifDate($0.dateTimeOriginal)
            }
            // Split groups by media type so QuickTime videos only get
            // QuickTime:CreationDate (not DateTimeOriginal which creates XMP tags)
            for (cleanedValue, group) in groupedByDate {
                let (_, qtURLs, otherVideoURLs) = ExifToolService.splitByMediaType(group.map(\.url))
                let imageAndOtherURLs = group.map(\.url).filter { !qtURLs.contains($0) }

                if !imageAndOtherURLs.isEmpty {
                    let result = await runBackground { ExifToolService.writeDateTimeOriginal(cleanedValue, to: imageAndOtherURLs) }
                    if !result.success {
                        preWriteError = ExifToolService.parseErrorSummary(result.output)
                        break
                    }
                }

                // For QuickTime videos, write only QuickTime:CreationDate (NOT DateTimeOriginal)
                // to avoid creating XMP tags that read back as ISO 8601
                if !qtURLs.isEmpty {
                    let result = await runBackground {
                        ExifToolService.writeQuickTimeCreationDate(cleanedValue, to: qtURLs)
                    }
                    if !result.success {
                        preWriteError = ExifToolService.parseErrorSummary(result.output)
                        break
                    }
                }
            }
        }

        isSanitising = true
        let messageBase = skippedCount > 0
            ? "Sanitising \(writableTargets.count) file(s) (skipping \(skippedCount) unwritable)..."
            : "Sanitising \(writableTargets.count) file(s)..."
        beginOperation(message: messageBase, determinate: true)

        // If the pre-write failed, we still continue with the main sanitise
        // on the remaining files (it'll just be a no-op on the fileModifyDate ones).
        let writableURLs = writableTargets.map(\.url)
        let chunks = chunked(writableURLs)
        let totalChunks = chunks.count

        var allSucceeded = true
        var lastError: String?

        for (index, chunk) in chunks.enumerated() {
            let result = await runBackground { ExifToolService.sanitise(chunk) }
            let progress = Double(index + 1) / Double(totalChunks)
            updateOperation(progress: progress, message: "Sanitising (\(index + 1)/\(totalChunks))...")

            if !result.success {
                allSucceeded = false
                lastError = ExifToolService.parseErrorSummary(result.output)
                break
            }
        }

        // Re-read metadata so display is refreshed with sanitised values
        let allURLs = writableTargets.map(\.url)
        let freshRead = await loadMetadata(for: allURLs)
        applyMetadata(freshRead.metadata, to: writableTargets)

        let readSuffix = freshRead.failedCount > 0
            ? " ⚠️ \(freshRead.failedCount) file(s) could not be re-read."
            : ""
        let suffix = (skippedCount > 0 ? " ⚠️ \(skippedCount) file(s) skipped (unwritable format)." : "") + readSuffix

        if allSucceeded {
            endOperation(successMessage: "✅ Sanitised \(writableTargets.count) file(s).\(suffix)")
            lastErrorDetail = nil
        } else {
            let errorMsg = lastError ?? "unknown error"
            endOperation(successMessage: "❌ Sanitise failed: \(errorMsg)\(suffix)")
            lastErrorDetail = errorMsg
        }

        isSanitising = false
    }

}
