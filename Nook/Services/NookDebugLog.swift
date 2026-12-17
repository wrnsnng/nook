import AVFoundation
import Foundation

/// A small local journal of operational state changes.
///
/// Entries are chosen from a fixed enum, so meeting titles, dictated words,
/// paths, errors, and transcript content cannot enter a release diagnostic by
/// accident. The journal never leaves the Mac and is bounded so a long-running
/// menu-bar process cannot grow it indefinitely.
@MainActor
enum NookEventLog {
    enum Event: String {
        case captureStarted = "capture.started"
        case captureRecoveredAfterUnexpectedStop = "capture.recovered-after-unexpected-stop"
        case captureStopped = "capture.stopped"
        case captureStoppedUnexpectedly = "capture.stopped-unexpectedly"
        case capturePauseFinalizationUnconfirmed = "capture.pause-finalization-unconfirmed"
        case dictationFailed = "dictation.failed"
        // Adopting a session recording renamed the note's old audio aside and
        // then could neither move the new file in nor put the old one back.
        case keptAudioStranded = "audio.kept-stranded"
        case dictationFinished = "dictation.finished"
        case dictationStarted = "dictation.started"
        case meetingProcessingFailed = "meeting.processing-failed"
        case meetingSaved = "meeting.saved"
        case meetingSavedFromLiveCaptions = "meeting.saved-from-live-captions"
        case meetingStopDeferred = "meeting.stop-deferred"
        case meetingStopStarted = "meeting.stop-started"
        // Spotlight refused a sync. The next library change retries it.
        case spotlightIndexFailed = "spotlight.index-failed"
        // Naming speakers from Zoom, once per recording when it is switched
        // on: which of these happened is what tells a missing permission
        // from Zoom changing its window.
        case speakersZoomNotPermitted = "speakers.zoom-not-permitted"
        case speakersZoomNothingRead = "speakers.zoom-nothing-read"
        case speakersZoomRead = "speakers.zoom-read"
        case speakersZoomActiveSpeakerSeen = "speakers.zoom-active-speaker-seen"
        case speakersNamedFromZoom = "speakers.named-from-zoom"
        case speakersSeparated = "speakers.separated"
        case speakersSeparationOff = "speakers.separation-off"
        case speakersSeparationModelsMissing = "speakers.separation-models-missing"
        case speakersSeparationNoMeetingSide = "speakers.separation-no-meeting-side"
        case speakersSeparationNoMeetingTrack = "speakers.separation-no-meeting-track"
        case speakersSeparationNoVoices = "speakers.separation-no-voices"
        case speakersSeparationFailed = "speakers.separation-failed"
        case speakersSkippedForAddedRecording = "speakers.skipped-for-added-recording"
        case meetingFailedStopping = "meeting.failed-stopping-capture"
        case meetingFailedPreparing = "meeting.failed-preparing-audio"
        case meetingFailedRefining = "meeting.failed-refining"
        case meetingFailedTranscribing = "meeting.failed-transcribing"
        case meetingFailedSeparating = "meeting.failed-separating"
        case meetingFailedSaving = "meeting.failed-saving"
        case meetingAudioRetrying = "meeting.audio-retrying"
        case meetingAudioPreparedOnRetry = "meeting.audio-prepared-on-retry"
        case audioFailedFilesChanged = "audio.failed-files-changed"
        case audioFailedNoAudioTrack = "audio.failed-no-audio-track"
        case audioFailedUnreadableTimeline = "audio.failed-unreadable-timeline"
        case audioFailedUnverifiedExport = "audio.failed-unverified-export"
        case audioFailedNoExporter = "audio.failed-no-exporter"
        case audioFailedCleanup = "audio.failed-cleanup"
        case audioFailedCancelled = "audio.failed-cancelled"
        case audioFailedFileSystem = "audio.failed-file-system"
        case audioFailedMedia = "audio.failed-media"
        case audioFailedOther = "audio.failed-other"
        case summaryGenerated = "summary.generated"
        case summaryGenerationFailed = "summary.generation-failed"
        case summaryModelUnavailable = "summary.model-unavailable"
        // A summary that failed used to journal one line for every cause, so
        // a diagnostic could not tell "Apple Intelligence is off" from "the
        // transcript did not fit" or "the model refused".
        case summaryContextExceeded = "summary.context-exceeded"
        case summaryDeclined = "summary.declined"
        case summaryDeviceNotEligible = "summary.device-not-eligible"
        case summaryIntelligenceDisabled = "summary.intelligence-disabled"
        case summaryLanguageUnsupported = "summary.language-unsupported"
        case summaryModelBusy = "summary.model-busy"
        case summaryModelNotReady = "summary.model-not-ready"
        case summaryRejectedAsUngrounded = "summary.rejected-as-ungrounded"
        case summaryTimedOut = "summary.timed-out"
        // Input screening rejects the prompt before generation, so it is not
        // a GenerationError and used to read as a generic failure.
        case summarySensitiveContent = "summary.sensitive-content"
        case summaryMalformedAnswer = "summary.malformed-answer"
        case summarySchemaUnsupported = "summary.schema-unsupported"
    }

    private static let maximumBytes = 512 * 1_024
    static let url: URL = {
        let identity = Bundle.main.bundleIdentifier?
            .replacingOccurrences(of: ".", with: "-") ?? "unknown"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/nook-events-\(identity).log")
    }()

    static func write(_ event: Event) {
        let manager = FileManager.default
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size >= maximumBytes {
            try? manager.removeItem(at: url)
        }

        let stamp = ISO8601DateFormatter().string(from: Date())
        guard let data = "\(stamp) \(event.rawValue)\n".data(using: .utf8) else {
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

#if DEBUG

/// Appends diagnostics to a file.
///
/// Dictation can only be exercised by actually holding the shortcut in another
/// app, and how the app was launched changes what macOS attributes its
/// permissions to — so a build being diagnosed has to be started the same way a
/// user starts it, with no terminal attached to read `print` from. A file works
/// either way.
///
/// Debug builds only. Nothing here ships.
enum NookDebugLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/nook-debug.log")

    static func write(_ message: String) {
        print(message)
        let stamp = Date().formatted(date: .omitted, time: .standard)
        guard let data = "\(stamp) \(message)\n".data(using: .utf8) else {
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
#endif

extension NookEventLog.Event {
    init(_ outcome: MeetingSpeakerSeparation.Outcome) {
        switch outcome {
        case .separated: self = .speakersSeparated
        case .turnedOff: self = .speakersSeparationOff
        case .modelsMissing: self = .speakersSeparationModelsMissing
        case .noMeetingSide: self = .speakersSeparationNoMeetingSide
        case .noMeetingTrack: self = .speakersSeparationNoMeetingTrack
        case .noVoices: self = .speakersSeparationNoVoices
        case .failed: self = .speakersSeparationFailed
        }
    }
}

extension NookEventLog.Event {
    /// The step a meeting's processing had reached when it failed.
    init(failedAt phase: MeetingPhase) {
        switch phase {
        case .processing(.preparing), .processing(.discarding): self = .meetingFailedPreparing
        case .processing(.refining): self = .meetingFailedRefining
        case .processing(.transcribing): self = .meetingFailedTranscribing
        case .processing(.separatingSpeakers): self = .meetingFailedSeparating
        case .processing(.summarizing), .processing(.saving): self = .meetingFailedSaving
        default: self = .meetingFailedStopping
        }
    }
}

extension NookEventLog.Event {
    /// What kind of error stopped a recording's audio from being prepared:
    /// the case or error domain only, never its text, which can hold paths.
    init(audioPreparationFailure error: any Error) {
        switch error {
        case AudioExtractionError.filesChanged, NoteCombiner.CombineError.audioChanged:
            self = .audioFailedFilesChanged
        case AudioExtractionError.noAudioTrack: self = .audioFailedNoAudioTrack
        case AudioExtractionError.invalidTimeline: self = .audioFailedUnreadableTimeline
        case AudioExtractionError.invalidExport: self = .audioFailedUnverifiedExport
        case AudioExtractionError.cannotCreateExporter: self = .audioFailedNoExporter
        case AudioExtractionError.cleanupFailed: self = .audioFailedCleanup
        case is CancellationError: self = .audioFailedCancelled
        default:
            switch (error as NSError).domain {
            case NSCocoaErrorDomain, NSPOSIXErrorDomain: self = .audioFailedFileSystem
            case AVFoundationErrorDomain: self = .audioFailedMedia
            default: self = .audioFailedOther
            }
        }
    }
}
