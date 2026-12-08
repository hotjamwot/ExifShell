import Foundation
import SwiftUI

// ============================================================================
// FileListViewModel+Save
// ============================================================================
// Extension containing all save-related logic for FileListViewModel.
//
// Save has been merged with the old sanitise behaviour:
// - For images: writes DateTimeOriginal, CreateDate, ModifyDate, clears offsets
// - For videos: writes QuickTime:CreationDate, CreateDate, ModifyDate
// - Description writes to Description + ImageDescription/Caption-Abstract (images)
//   or Description (videos)
// ============================================================================

extension FileListViewModel {

    struct SaveFeedback: Equatable {
        let filename: String
        let from: String
        let to: String
    }

    // MARK: - Save

    /// Saves all dirty files in batch — groups by distinct field values
    /// so that files with the same edits are written together.
    func saveAll() {
        Task { await saveAllAsync() }
    }

    /// Saves dirty files among the current selection.
    func saveSelected() {
        Task { await saveAllAsync(only: selectedFiles) }
    }

    /// Saves dirty files. When `only` is provided, only those files are
    /// considered (used by sanitise to avoid saving unrelated dirty files).
    func saveAllAsync(only: [ImageFile]? = nil) async -> Bool {
        let dirtyFiles = (only ?? files).filter(\.isDirty)
        guard !dirtyFiles.isEmpty else {
            statusMessage = "No changes to save."
            return true
        }

        guard !isSaving else {
            statusMessage = "Save already in progress."
            return false
        }

        // Separate unwritable video files (ExifTool can't write RIFF/AVI or MPEG containers)
        let unwritableFiles = dirtyFiles.filter { ExifToolService.isUnwritableVideo($0.url) }
        let writableFiles = dirtyFiles.filter { !ExifToolService.isUnwritableVideo($0.url) }

        isSaving = true

        // Determinate progress by FILE across both phases (not by group,
        // which stalls at 0% for a single huge same-value group, and not
        // reset between date and description phases).
        let dateChangedCount = writableFiles.filter { $0.dateTimeOriginal != $0.originalDateTimeOriginal }.count
        let descChangedCount = writableFiles.filter { $0.description != $0.originalDescription }.count
        let totalSaveFiles = dateChangedCount + descChangedCount
        let skipNote = unwritableFiles.isEmpty ? "" : " (skipping \(unwritableFiles.count) unwritable file(s))"
        beginOperation(
            message: "Saving changes (\(totalSaveFiles) file(s))\(skipNote)...",
            determinate: totalSaveFiles > 0
        )

        let dateGroupResults = await saveDateGroups(from: writableFiles, progressBase: 0, totalFiles: totalSaveFiles)
        let descGroupResults = await saveDescriptionGroups(
            from: writableFiles,
            progressBase: dateGroupResults.changedIDs.count,
            totalFiles: totalSaveFiles,
            priorSavedIDs: dateGroupResults.savedIDs
        )

        // Only mark writable files clean — unwritable files (AVI/MPEG) were
        // skipped by the save helpers, so their changes were not persisted.
        markFilesClean(writableFiles,
                       dateChanged: dateGroupResults.changedIDs,
                       dateSaved: dateGroupResults.savedIDs,
                       descChanged: descGroupResults.changedIDs,
                       descSaved: descGroupResults.savedIDs)

        // After a successful save, re-sort to reflect any saved value changes
        invalidateSort()

        lastSaveFeedback = dateGroupResults.feedback
        lastDescriptionSaveFeedback = descGroupResults.feedback

        let totalSuccess = dateGroupResults.successCount + descGroupResults.successCount
        let totalFail = dateGroupResults.failCount + descGroupResults.failCount
        // Full accumulated error log for the copyable detail; status line
        // shows only its first entry to stay one line.
        let errorDetail = [dateGroupResults.errorMessage, descGroupResults.errorMessage]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let lastError = errorDetail.components(separatedBy: "\n").first ?? ""

        let aviWarning = unwritableFiles.isEmpty ? "" : " ⚠️ \(unwritableFiles.count) file(s) skipped (ExifTool cannot write AVI/MPEG containers)."

        let finalMessage: String
        if totalFail == 0 {
            if unwritableFiles.isEmpty {
                finalMessage = "✅ Saved \(totalSuccess) file(s)."
            } else {
                finalMessage = "✅ Saved \(totalSuccess) file(s).\(aviWarning)"
            }
            lastErrorDetail = nil
        } else if totalSuccess > 0 {
            finalMessage = "✅ \(totalSuccess) saved, ❌ \(totalFail) failed. Error: \(lastError)\(aviWarning)"
            lastErrorDetail = errorDetail
        } else {
            finalMessage = "❌ Save failed: \(lastError)\(aviWarning)"
            lastErrorDetail = errorDetail
        }

        isSaving = false
        endOperation(successMessage: finalMessage)
        return totalFail == 0
    }

    // MARK: - Save helpers

    /// Groups files by their pending `dateTimeOriginal` value and writes each group.
    /// Returns counts and feedback for the caller to aggregate.
    private struct SaveGroupResult {
        let successCount: Int
        let failCount: Int
        let savedIDs: Set<ImageFile.ID>
        let changedIDs: Set<ImageFile.ID>
        let feedback: SaveFeedback?
        let errorMessage: String?
    }

    private func saveDateGroups(from dirtyFiles: [ImageFile], progressBase: Int, totalFiles: Int) async -> SaveGroupResult {
        let changedFiles = dirtyFiles.filter { $0.dateTimeOriginal != $0.originalDateTimeOriginal }
        guard !changedFiles.isEmpty else {
            return SaveGroupResult(successCount: 0, failCount: 0, savedIDs: [], changedIDs: [], feedback: nil, errorMessage: nil)
        }

        let groups = Dictionary(grouping: changedFiles) { $0.dateTimeOriginal }
        let changedIDs = Set(changedFiles.map(\.id))
        var successCount = 0
        var failCount = 0
        var savedIDs: Set<ImageFile.ID> = []
        var feedback: SaveFeedback?
        var errors: [String] = []
        var completedFiles = progressBase

        // Chunk each group at metadataBatchSize: bounds argv size, gives
        // per-chunk progress (a huge same-value group is one group), and
        // lets successful chunks mark clean immediately — disk and dirty
        // state stay in agreement even if a later chunk fails.
        for (value, group) in groups {
            for chunkFiles in chunked(group) {
                let urls = chunkFiles.map(\.url)
                let result = await runBackground { ExifToolService.writeDateTimeOriginal(value, to: urls) }
                completedFiles += chunkFiles.count
                updateOperation(
                    progress: Double(completedFiles) / Double(totalFiles),
                    message: "Saving date (\(completedFiles)/\(totalFiles) files)..."
                )

                if result.success {
                    for file in chunkFiles {
                        savedIDs.insert(file.id)
                        feedback = SaveFeedback(
                            filename: file.filename,
                            from: file.originalDateTimeOriginal.isEmpty ? "(empty)" : file.originalDateTimeOriginal,
                            to: file.dateTimeOriginal
                        )
                    }
                    successCount += chunkFiles.count
                    // Clean now only if no description write is also pending
                    // for this file (the description phase finishes those).
                    for file in chunkFiles where file.description == file.originalDescription {
                        file.markClean()
                    }
                } else {
                    failCount += chunkFiles.count
                    errors.append("Date \(value): \(ExifToolService.parseErrorSummary(result.output)) (\(chunkFiles.count) file(s))")
                }
            }
        }

        return SaveGroupResult(
            successCount: successCount,
            failCount: failCount,
            savedIDs: savedIDs,
            changedIDs: changedIDs,
            feedback: feedback,
            errorMessage: errors.isEmpty ? nil : errors.joined(separator: "\n")
        )
    }

    private func saveDescriptionGroups(
        from dirtyFiles: [ImageFile],
        progressBase: Int,
        totalFiles: Int,
        priorSavedIDs: Set<ImageFile.ID>
    ) async -> SaveGroupResult {
        let changedFiles = dirtyFiles.filter { $0.description != $0.originalDescription }
        guard !changedFiles.isEmpty else {
            return SaveGroupResult(successCount: 0, failCount: 0, savedIDs: [], changedIDs: [], feedback: nil, errorMessage: nil)
        }

        let groups = Dictionary(grouping: changedFiles) { $0.description }
        let changedIDs = Set(changedFiles.map(\.id))
        var successCount = 0
        var failCount = 0
        var savedIDs: Set<ImageFile.ID> = []
        var feedback: SaveFeedback?
        var errors: [String] = []
        var completedFiles = progressBase

        // Chunked at metadataBatchSize — see saveDateGroups for rationale.
        for (value, group) in groups {
            for chunkFiles in chunked(group) {
                let urls = chunkFiles.map(\.url)
                let result = await runBackground { ExifToolService.writeDescription(value, to: urls) }
                completedFiles += chunkFiles.count
                updateOperation(
                    progress: Double(completedFiles) / Double(totalFiles),
                    message: "Saving description (\(completedFiles)/\(totalFiles) files)..."
                )

                if result.success {
                    for file in chunkFiles {
                        savedIDs.insert(file.id)
                        feedback = SaveFeedback(
                            filename: file.filename,
                            from: file.originalDescription.isEmpty ? "(empty)" : file.originalDescription,
                            to: file.description
                        )
                    }
                    successCount += chunkFiles.count
                    // Clean now when the date side is also done: either it
                    // was saved in the date phase, or it never changed.
                    for file in chunkFiles
                    where priorSavedIDs.contains(file.id) || file.dateTimeOriginal == file.originalDateTimeOriginal {
                        file.markClean()
                    }
                } else {
                    failCount += chunkFiles.count
                    errors.append("Description \"\(value)\": \(ExifToolService.parseErrorSummary(result.output)) (\(chunkFiles.count) file(s))")
                }
            }
        }

        return SaveGroupResult(
            successCount: successCount,
            failCount: failCount,
            savedIDs: savedIDs,
            changedIDs: changedIDs,
            feedback: feedback,
            errorMessage: errors.isEmpty ? nil : errors.joined(separator: "\n")
        )
    }

    /// Marks files clean only after ALL writes succeed for each field.
    func markFilesClean(_ dirtyFiles: [ImageFile],
                         dateChanged: Set<ImageFile.ID>,
                         dateSaved: Set<ImageFile.ID>,
                         descChanged: Set<ImageFile.ID>,
                         descSaved: Set<ImageFile.ID>) {
        for file in dirtyFiles {
            let dateOK = !dateChanged.contains(file.id) || dateSaved.contains(file.id)
            let descOK = !descChanged.contains(file.id) || descSaved.contains(file.id)
            if dateOK && descOK {
                file.markClean()
            }
        }
    }
}