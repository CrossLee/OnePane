import CoreMedia
import Foundation
import Testing
@testable import CrossToolApp
@testable import CrossToolCore

@Suite("Screen recording pause")
struct ScreenRecordingPauseTests {
    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 600)
    }

    @Test("Samples before any pause keep their time")
    func unpausedSamplesUnchanged() {
        let timeline = ScreenRecordingPauseTimeline()
        #expect(timeline.outputTime(for: t(12)) == t(12))
        #expect(timeline.pausedDuration(at: t(20)) == .zero)
    }

    @Test("Samples inside a pause are dropped and later samples close the gap")
    func pausedIntervalIsCut() {
        var timeline = ScreenRecordingPauseTimeline()
        timeline.pause(at: t(10))

        // A frame captured just before the pause but delivered late is kept.
        #expect(timeline.outputTime(for: t(9.9)) == t(9.9))
        #expect(timeline.outputTime(for: t(12)) == nil)
        #expect(timeline.isPaused)

        timeline.resume(at: t(15))
        #expect(!timeline.isPaused)
        // A frame captured during the pause but delivered after resume.
        #expect(timeline.outputTime(for: t(14)) == nil)
        #expect(timeline.outputTime(for: t(15)) == t(10))
        #expect(timeline.outputTime(for: t(20)) == t(15))
    }

    @Test("Multiple pauses accumulate, including one still open")
    func multiplePauses() {
        var timeline = ScreenRecordingPauseTimeline()
        timeline.pause(at: t(10))
        timeline.resume(at: t(13))
        timeline.pause(at: t(20))
        timeline.resume(at: t(22))

        #expect(timeline.outputTime(for: t(16)) == t(13))
        #expect(timeline.outputTime(for: t(25)) == t(20))
        #expect(timeline.pausedDuration(at: t(30)) == t(5))

        timeline.pause(at: t(30))
        #expect(timeline.pausedDuration(at: t(34)) == t(9))
    }

    @Test("Repeated pause or resume calls are ignored")
    func idempotentCalls() {
        var timeline = ScreenRecordingPauseTimeline()
        timeline.resume(at: t(5))
        #expect(timeline.closedIntervals.isEmpty)

        timeline.pause(at: t(10))
        timeline.pause(at: t(12))
        timeline.resume(at: t(14))
        timeline.resume(at: t(16))
        #expect(timeline.closedIntervals == [
            ScreenRecordingPauseTimeline.Interval(start: t(10), end: t(14))
        ])
    }

    @Test("Elapsed time freezes while paused and excludes paused time")
    func elapsedClock() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var clock = RecordingElapsedClock(startedAt: start)
        #expect(clock.elapsed(at: start.addingTimeInterval(10)) == 10)

        clock.pause(at: start.addingTimeInterval(10))
        #expect(clock.isPaused)
        #expect(clock.elapsed(at: start.addingTimeInterval(40)) == 10)

        clock.resume(at: start.addingTimeInterval(40))
        #expect(!clock.isPaused)
        #expect(clock.elapsed(at: start.addingTimeInterval(45)) == 15)
    }

    @Test("Pause shortcut is optional and has no default binding")
    func pauseShortcutMetadata() {
        let command = GlobalShortcutCommand.togglePauseRecording
        #expect(command.title == "暂停/继续录屏")
        #expect(command.systemImage == "pause.circle.fill")
        #expect(command.recordingSource == nil)
        #expect(command.screenshotMode == nil)
        #expect(GlobalShortcutCommand.defaultGlobalShortcuts[command] == nil)
        #expect(!GlobalShortcutCommand.requiredGlobalShortcutCommands.contains(command))
    }
}
