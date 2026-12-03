import Foundation
import Observation
import SwiftUI
import AppKit
import XZIPCore

extension AppModel {
    // MARK: - Operation plumbing

    /// Enqueue an operation, consume its progress stream, and keep the matching
    /// `ArchiveOperation` in `operations` updated for the Activity UI.
    ///
    /// - Parameters:
    ///   - outputURL: result location, enabling "Reveal" + notification actions.
    ///   - onComplete: main-actor hook fired on success (e.g. show Share card).
    ///   - onFirstProgress: main-actor hook fired once, when the backend reports
    ///     its first progress value. Work has started by then, which for an
    ///     encrypted archive means the credential was accepted — the earliest
    ///     point a caller can learn that without waiting for completion.
    ///   - retainsRetryAction: whether to keep a closure that can re-run this
    ///     operation. Pass `false` when `makeStream` captures a credential: the
    ///     stored closure outlives the operation, and the security brief forbids
    ///     a retry cache from holding one.
    ///   - makeStream: builds the progress stream to consume.
    func run(
        _ operation: ArchiveOperation,
        outputURL: URL? = nil,
        onComplete: (@MainActor (URL?) async -> Void)? = nil,
        onFirstProgress: (@MainActor () -> Void)? = nil,
        onPasswordFailure: (@MainActor (ArchiveEngineError) -> Void)? = nil,
        onTerminal: (@MainActor (_ succeeded: Bool) -> Void)? = nil,
        retainsRetryAction: Bool = true,
        _ makeStream: @escaping @Sendable () throws -> AsyncThrowingStream<Double, Error>
    ) {
        var op = operation
        op.outputURL = outputURL
        operations.insert(op, at: 0)
        let id = op.id
        let title = op.title
        // Store the work needed to re-run this exact operation (Retry, 1f/3e).
        if retainsRetryAction {
            retryActions[id] = { [weak self] in
                self?.updateOperation(id) { $0.state = .running; $0.progress = 0; $0.detail = "" }
                self?.startTask(id: id, title: title, kind: op.kind,
                                outputURL: outputURL, onComplete: onComplete,
                                onFirstProgress: onFirstProgress,
                                onPasswordFailure: onPasswordFailure,
                                onTerminal: onTerminal, makeStream: makeStream)
            }
        }
        startTask(id: id, title: title, kind: op.kind,
                  outputURL: outputURL, onComplete: onComplete,
                  onFirstProgress: onFirstProgress,
                  onPasswordFailure: onPasswordFailure,
                  onTerminal: onTerminal, makeStream: makeStream)
    }

    /// Runs (or re-runs) the async work for an operation already in `operations`.
    private func startTask(
        id: ArchiveOperation.ID,
        title: String,
        kind: OperationKind,
        outputURL: URL?,
        onComplete: (@MainActor (URL?) async -> Void)?,
        onFirstProgress: (@MainActor () -> Void)? = nil,
        onPasswordFailure: (@MainActor (ArchiveEngineError) -> Void)?,
        onTerminal: (@MainActor (_ succeeded: Bool) -> Void)?,
        makeStream: @escaping @Sendable () throws -> AsyncThrowingStream<Double, Error>
    ) {
        // Track start time so we can estimate remaining time (ETA, mockup 3e).
        let startedAt = Date()
        // Bump the generation for this id; the teardown only clears the handle if
        // it still owns the latest generation.
        let generation = (taskGenerations[id] ?? 0) + 1
        taskGenerations[id] = generation
        runningTasks[id] = Task { [weak self] in
            var terminalDelivered = false
            do {
                let stream = try makeStream()
                // Throttle UI updates to whole-percent changes. 7zz emits a
                // progress line per file, so a many-file archive would otherwise
                // hop to the main actor and invalidate the window thousands of
                // times a second, saturating it.
                var lastShownPercent = -1
                var announcedFirstProgress = false
                for try await fraction in stream {
                    if !announcedFirstProgress {
                        announcedFirstProgress = true
                        // Before the percent-throttle check: the first value may
                        // round to the same percent as the initial state and get
                        // skipped, but it still proves work has begun.
                        await MainActor.run { onFirstProgress?() }
                    }
                    let percent = Int(fraction * 100)
                    guard percent != lastShownPercent else { continue }
                    lastShownPercent = percent
                    let eta = Self.estimateRemaining(fraction: fraction, since: startedAt)
                    await MainActor.run {
                        self?.updateOperation(id) {
                            $0.progress = fraction
                            $0.currentItem = eta.map { "\(percent)% · \($0)" }
                                ?? "\(percent)%"
                        }
                    }
                }
                // If the operation was cancelled or paused, the stream can still
                // finish normally (the process was terminated mid-run). Bail
                // before marking it completed so completion side effects — the
                // notification, the Share card, and "move source to Trash after
                // extract" — never fire for work the user stopped.
                try Task.checkCancellation()
                await MainActor.run {
                    self?.updateOperation(id) {
                        $0.progress = 1
                        $0.state = .completed
                        $0.currentItem = String(localized: "Completed")
                    }
                    self?.handleCompletion(title: title, kind: kind, outputURL: outputURL)
                    onTerminal?(true)
                }
                terminalDelivered = true
                await onComplete?(outputURL)
                await MainActor.run {
                    // Success: drop the stored retry closure so it doesn't
                    // accumulate for the lifetime of the session.
                    self?.retryActions[id] = nil
                }
            } catch is CancellationError {
                // Already marked cancelled by `cancel(_:)`.
            } catch {
                await MainActor.run {
                    self?.updateOperation(id) {
                        $0.state = .failed
                        $0.detail = error.localizedDescription
                    }
                    // A password failure is recoverable: let the caller open the
                    // password prompt instead of dead-ending on the failed op.
                    if let archiveError = error as? ArchiveEngineError {
                        switch archiveError {
                        case .wrongPassword, .passwordRequired:
                            self?.retryActions[id] = nil
                            onPasswordFailure?(archiveError)
                        default:
                            break
                        }
                    }
                }
            }
            await MainActor.run {
                if !terminalDelivered { onTerminal?(false) }
                // Only clear the handle if a newer task (e.g. a retry) hasn't
                // already replaced it, otherwise the retry becomes uncancellable.
                if self?.taskGenerations[id] == generation {
                    self?.runningTasks[id] = nil
                }
            }
        }
    }

    /// Fire the system completion notification (mockup 4d).
    private func handleCompletion(title: String, kind: OperationKind, outputURL: URL?) {
        // A finished compress/extract may have written into the folder being
        // browsed — reload it so the new file appears without a manual refresh.
        if browsingFolder != nil {
            refreshFolder()
        }
        let body: String
        switch kind {
        case .compress: body = outputURL?.lastPathComponent ?? title
        case .extract: body = outputURL.map { "→ \($0.lastPathComponent)" } ?? title
        case .test: body = title
        }
        let heading = switch kind {
        case .compress: String(localized: "Compression complete")
        case .extract: String(localized: "Extraction complete")
        case .test: String(localized: "Test complete")
        }
        NotificationService.shared.notifyCompletion(title: heading, body: body, revealURL: outputURL)
    }

    /// Estimate remaining time from elapsed time and fraction done.
    private static func estimateRemaining(fraction: Double, since start: Date) -> String? {
        ArchiveBrowsing.estimateRemaining(
            fraction: fraction, elapsed: Date().timeIntervalSince(start))
    }

    /// Remove completed/cancelled operations from the queue (mockup 3e "Clear Done").
    func clearFinishedOperations() {
        let removed = operations.filter { $0.state == .completed || $0.state == .cancelled }
        operations.removeAll { $0.state == .completed || $0.state == .cancelled }
        // Drop the per-operation bookkeeping for the cleared items so it doesn't
        // grow without bound across a long session.
        for op in removed {
            runningTasks[op.id] = nil
            retryActions[op.id] = nil
            taskGenerations[op.id] = nil
        }
    }

    func updateOperation(_ id: ArchiveOperation.ID, _ mutate: (inout ArchiveOperation) -> Void) {
        guard let index = operations.firstIndex(where: { $0.id == id }) else { return }
        mutate(&operations[index])
    }
}

// MARK: - Selection placement

/// Carries the moved URLs from the extraction stream to its completion handler.
final class SelectionPlacementOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    var movedURLs: [URL] { lock.withLock { storage } }

    func record(_ urls: [URL]) {
        lock.withLock { storage = urls }
    }
}

/// Moves the items of a selection extraction out of the operation's staging
/// directory and into the user's folder, directly by name.
///
/// The transactional extraction publishes a tree mirroring the in-archive
/// paths; keeping that tree would leave the item buried under
/// `archive-name/parent/dirs/`. Relocation renames each selected top-level
/// node into the target instead, so the result matches what dragging the item
/// out of the browser delivers. APFS compares names case-insensitively, so an
/// occupied name is uniquified ("Info 2.plist") rather than overwritten.
enum SelectionPlacementRelocation {

    /// Forwards `base`'s progress and relocates once it completes, so the
    /// operation is not marked complete until the items are in place.
    static func stream(
        wrapping base: AsyncThrowingStream<Double, Error>,
        staging: URL,
        placement: SelectionPlacement,
        outcome: SelectionPlacementOutcome
    ) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await fraction in base {
                        try Task.checkCancellation()
                        continuation.yield(fraction)
                    }
                    let moved = try relocate(staging: staging, placement: placement)
                    outcome.record(moved)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable reason in
                if case .cancelled = reason { task.cancel() }
            }
        }
    }

    static func relocate(
        staging: URL,
        placement: SelectionPlacement
    ) throws -> [URL] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: placement.targetFolder.path) else {
            throw SelectionPlacementError.missingDestination
        }
        var existing = Set(
            (try? manager.contentsOfDirectory(atPath: placement.targetFolder.path)) ?? []
        )
        var moved: [URL] = []
        for item in placement.items {
            let source = staging.appendingPathComponent(item.archivePath)
            guard manager.fileExists(atPath: source.path) else { continue }
            let name = FolderBrowsing.uniqueName(desired: item.name, existing: existing)
            existing.insert(name)
            let destination = placement.targetFolder.appendingPathComponent(name)
            try manager.moveItem(at: source, to: destination)
            moved.append(destination)
        }
        guard !moved.isEmpty else {
            throw SelectionPlacementError.nothingExtracted
        }
        removeEmptyDirectories(under: staging)
        return moved
    }

    /// Removes the private staging directory after a failed or cancelled
    /// operation. Only ever called for a directory this app minted.
    static func discardStaging(_ staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    /// Depth-first, empty-directory-only pruning. Files are never touched, so a
    /// staging directory that somehow holds something unexpected is left in
    /// place instead of being deleted wholesale.
    private static func removeEmptyDirectories(under root: URL) {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        var directories: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            // Check the link flag first: `.isDirectoryKey` follows links.
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true { directories.append(url) }
        }
        for directory in directories.sorted(
            by: { $0.pathComponents.count > $1.pathComponents.count }
        ) {
            guard let contents = try? manager.contentsOfDirectory(atPath: directory.path),
                  contents.isEmpty
            else { continue }
            try? manager.removeItem(at: directory)
        }
        if let contents = try? manager.contentsOfDirectory(atPath: root.path),
           contents.isEmpty {
            try? manager.removeItem(at: root)
        }
    }
}

enum SelectionPlacementError: LocalizedError {
    case nothingExtracted
    case missingDestination

    var errorDescription: String? {
        switch self {
        case .nothingExtracted:
            return String(localized: "Nothing was extracted from the archive.")
        case .missingDestination:
            return String(localized: "The destination folder no longer exists.")
        }
    }
}
