import Foundation
import ImageIO
@testable import CrossToolApp
import Testing

@Suite("Screenshot OCR feature", .serialized)
struct ScreenshotOCRFeatureTests {
    @Test("Very tall screenshots use overlapping bounded tiles")
    func longScreenshotTilePlan() throws {
        let plans = ScreenshotOCRTilePlanner.plans(imageHeight: 20_000)

        #expect(plans.count == 6)
        #expect(plans.first == ScreenshotOCRTilePlan(top: 0, height: 4_096))
        #expect(plans.last?.bottom == 20_000)
        for pair in zip(plans, plans.dropFirst()) {
            #expect(pair.0.bottom - pair.1.top == 256)
            #expect(pair.0.height <= 4_096)
            #expect(pair.1.height <= 4_096)
        }

        let ordinary = ScreenshotOCRTilePlanner.plans(imageHeight: 2_234)
        #expect(ordinary == [ScreenshotOCRTilePlan(top: 0, height: 2_234)])
    }

    @Test("Overlapping tile observations are merged without dropping repeated later text")
    func seamDeduplication() throws {
        let firstTile = fragment(
            text: "跨接缝文字",
            tileIndex: 0,
            top: 3_930,
            bottom: 3_970,
            minX: 100,
            maxX: 420,
            confidence: 0.91,
            edgeDistance: 146
        )
        let driftedSecondTile = fragment(
            text: "跨接缝文字",
            tileIndex: 1,
            top: 3_940,
            bottom: 3_982,
            minX: 104,
            maxX: 416,
            confidence: 0.96,
            edgeDistance: 121
        )
        let realRepeatedLine = fragment(
            text: "跨接缝文字",
            tileIndex: 1,
            top: 4_180,
            bottom: 4_220,
            minX: 100,
            maxX: 420,
            confidence: 0.90,
            edgeDistance: 360
        )

        let output = ScreenshotOCRTextLayout.deduplicated([
            driftedSecondTile,
            realRepeatedLine,
            firstTile
        ])

        #expect(output.count == 2)
        #expect(output.contains(firstTile))
        #expect(!output.contains(driftedSecondTile))
        #expect(output.contains(realRepeatedLine))
    }

    @Test("Fragments are returned top to bottom and left to right")
    func readingOrder() {
        let output = ScreenshotOCRTextLayout.text(from: [
            fragment(text: "Next", tileIndex: 0, top: 160, bottom: 180, minX: 80, maxX: 150),
            fragment(text: "世界", tileIndex: 0, top: 101, bottom: 122, minX: 250, maxX: 320),
            fragment(text: "Hello", tileIndex: 0, top: 100, bottom: 120, minX: 80, maxX: 180)
        ])

        #expect(output == "Hello 世界\nNext")
    }

    @Test("Cancellation reaches an installed request and is idempotent")
    func requestCancellationBox() {
        let installedRequest = RecordingOCRCancellationRequest()
        let installedBox = ScreenshotOCRRequestCancellationBox()
        installedBox.install(installedRequest)
        installedBox.cancel()
        installedBox.cancel()
        #expect(installedRequest.cancelCount == 1)

        let lateRequest = RecordingOCRCancellationRequest()
        let cancelledFirstBox = ScreenshotOCRRequestCancellationBox()
        cancelledFirstBox.cancel()
        cancelledFirstBox.install(lateRequest)
        #expect(lateRequest.cancelCount == 1)
    }

    @Test("Automatic failure falls back to CPU and keeps CPU mode sticky")
    func automaticFailureFallsBackAndStaysOnCPU() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .failure(domain: "com.apple.e5rt", code: 13, message: "compute path unavailable"),
            .text("CPU 识别成功"),
            .text("继续使用 CPU")
        ])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: ScreenshotOCRExecutionCoordinator()
        )

        let first = try await recognizer.recognizeText(in: input)
        let second = try await recognizer.recognizeText(in: input)

        #expect(first == "CPU 识别成功")
        #expect(second == "继续使用 CPU")
        #expect(await runner.recordedModes() == [
            ScreenshotOCRAttemptMode.automatic,
            .cpuFallback,
            .cpuFallback
        ])
    }

    @Test("Cancellation never starts the CPU fallback")
    func cancellationDoesNotFallback() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .cancellation,
            .text("不应该执行")
        ])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: ScreenshotOCRExecutionCoordinator()
        )

        await #expect(throws: CancellationError.self) {
            try await recognizer.recognizeText(in: input)
        }
        #expect(await runner.recordedModes() == [.automatic])
    }

    @Test("A shared reader failure retries the original in a fresh process and avoids the broken runtime")
    func freshReaderRemainsPreferred() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [.readerFailure, .readerFailure])
        let recovery = RecordingOCRRecovery(outcomes: [.text("本机恢复"), .text("第二次")])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: recovery, coordinator: ScreenshotOCRExecutionCoordinator()
        )
        #expect(try await recognizer.recognizeText(in: input) == "本机恢复")
        #expect(try await recognizer.recognizeText(in: input) == "第二次")
        #expect(await runner.recordedModes() == [.automatic, .cpuFallback])
        #expect(await recovery.calls == 2)
    }

    @Test("A failing previously successful CPU mode can recover on its own")
    func stickyCPUFailureRecovers() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .readerFailure, .text("CPU"), .failure(domain: "com.apple.e5rt", code: 13, message: "runtime")
        ])
        let recovery = RecordingOCRRecovery(outcomes: [.text("恢复")])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: recovery, coordinator: ScreenshotOCRExecutionCoordinator()
        )
        #expect(try await recognizer.recognizeText(in: input) == "CPU")
        #expect(try await recognizer.recognizeText(in: input) == "恢复")
        #expect(await runner.recordedModes() == [.automatic, .cpuFallback, .cpuFallback])
        #expect(await recovery.calls == 1)
    }

    @Test("An isolated failure stops after one attempt and a manual retry starts normally")
    func failedRecoveryResetsRoute() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .readerFailure, .readerFailure, .text("重试成功")
        ])
        let recovery = RecordingOCRRecovery(outcomes: [.failure])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: recovery, coordinator: ScreenshotOCRExecutionCoordinator()
        )
        do {
            _ = try await recognizer.recognizeText(in: input)
            Issue.record("Expected the isolated request to fail")
        } catch ScreenshotTextRecognitionError.recoveryFailed {
            #expect(!ScreenshotTextRecognitionError.recoveryFailed.localizedDescription.contains("CRImageReader"))
        }
        #expect(try await recognizer.recognizeText(in: input) == "重试成功")
        #expect(await runner.recordedModes() == [.automatic, .cpuFallback, .automatic])
        #expect(await recovery.calls == 1)
    }

    @Test("Cancellation of a fallback never becomes a recognition failure or spawns another request")
    func fallbackCancellation() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .readerFailure, .cancellation, .readerFailure, .readerFailure, .text("重试")
        ])
        let recovery = RecordingOCRRecovery(outcomes: [.cancel])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: recovery, coordinator: ScreenshotOCRExecutionCoordinator()
        )
        await #expect(throws: CancellationError.self) { try await recognizer.recognizeText(in: input) }
        #expect(await recovery.calls == 0)
        await #expect(throws: CancellationError.self) { try await recognizer.recognizeText(in: input) }
        #expect(await recovery.calls == 1)
        #expect(try await recognizer.recognizeText(in: input) == "重试")
    }

    @Test("Only the known underlying reader failures trigger isolation")
    func readerFailureClassification() {
        let reader = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        let wrapped = NSError(domain: "Vision", code: 9, userInfo: [NSUnderlyingErrorKey: reader])
        #expect(ScreenshotOCRErrorSnapshot(error: wrapped).indicatesReaderFailure)
        #expect(!ScreenshotOCRErrorSnapshot(error: NSError(domain: "Other", code: 1)).indicatesReaderFailure)
        let other = NSError(domain: "TextRecognition.CRImageReaderError", code: 2)
        #expect(!ScreenshotOCRErrorSnapshot(error: other).indicatesReaderFailure)
    }

    @Test("Both attempt failures retain their error snapshots")
    func bothAttemptFailuresRetainDiagnostics() async throws {
        let input = try existingChineseFixture()
        let runner = ScriptedOCRAttemptRunner(outcomes: [
            .failure(domain: "Vision.Primary", code: 13, message: "automatic failed"),
            .failure(domain: "Vision.CPU", code: 27, message: "fallback failed")
        ])
        let recovery = RecordingOCRRecovery(outcomes: [])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: recovery, coordinator: ScreenshotOCRExecutionCoordinator()
        )

        do {
            _ = try await recognizer.recognizeText(in: input)
            Issue.record("Expected both OCR attempts to fail")
        } catch let error as ScreenshotTextRecognitionError {
            guard case .attemptsFailed(let primary, let fallback) = error else {
                Issue.record("Expected attemptsFailed, got \(error)")
                return
            }
            let primaryEntry = try #require(primary.entries.first)
            let fallbackEntry = try #require(fallback.entries.first)
            #expect(primaryEntry.domain == "Vision.Primary")
            #expect(primaryEntry.code == 13)
            #expect(primaryEntry.message == "automatic failed")
            #expect(fallbackEntry.domain == "Vision.CPU")
            #expect(fallbackEntry.code == 27)
            #expect(fallbackEntry.message == "fallback failed")
        } catch {
            Issue.record("Expected ScreenshotTextRecognitionError, got \(error)")
        }

        #expect(await runner.recordedModes() == [.automatic, .cpuFallback])
        #expect(await recovery.calls == 0)
    }

    @Test("Coordinator serializes work across separate recognizers")
    func coordinatorSerializesAcrossRecognizerInstances() async throws {
        let input = try existingChineseFixture()
        let runner = BlockingOCRAttemptRunner()
        let coordinator = ScreenshotOCRExecutionCoordinator()
        let firstRecognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: coordinator
        )
        let secondRecognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: coordinator
        )

        let firstTask = Task {
            try await firstRecognizer.recognizeText(in: input)
        }
        var secondTask: Task<String, Error>?

        do {
            try #require(await waitUntil {
                await runner.startedCount() == 1
            })

            let launchedSecondTask = Task {
                try await secondRecognizer.recognizeText(in: input)
            }
            secondTask = launchedSecondTask
            try #require(await waitUntil {
                coordinator.pendingRequestCount() == 1
            })

            #expect(await runner.startedCount() == 1)
            #expect(await runner.maximumConcurrentCount() == 1)

            await runner.complete(call: 0, with: "first")
            try #require(await waitUntil {
                await runner.startedCount() == 2
            })
            await runner.complete(call: 1, with: "second")

            #expect(try await taskValue(firstTask, named: "first OCR") == "first")
            #expect(try await taskValue(launchedSecondTask, named: "second OCR") == "second")
            #expect(await runner.maximumConcurrentCount() == 1)
        } catch {
            await cancelAndDrain(
                tasks: [firstTask] + (secondTask.map { [$0] } ?? []),
                runner: runner
            )
            throw error
        }
    }

    @Test("Cancelling queued OCR removes it immediately without entering the runner")
    func queuedCancellationIsImmediate() async throws {
        let input = try existingChineseFixture()
        let runner = BlockingOCRAttemptRunner()
        let coordinator = ScreenshotOCRExecutionCoordinator()
        let firstRecognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: coordinator
        )
        let queuedRecognizer = VisionScreenshotTextRecognizer(
            runner: runner,
            coordinator: coordinator
        )

        let firstTask = Task {
            try await firstRecognizer.recognizeText(in: input)
        }
        var queuedTask: Task<String, Error>?

        do {
            try #require(await waitUntil { await runner.startedCount() == 1 })

            let launchedQueuedTask = Task {
                try await queuedRecognizer.recognizeText(in: input)
            }
            queuedTask = launchedQueuedTask
            try #require(await waitUntil {
                coordinator.pendingRequestCount() == 1
            })

            launchedQueuedTask.cancel()

            // The first OCR call is still blocked. Cancellation therefore can
            // only finish here if the queued continuation is removed/resumed.
            await #expect(throws: CancellationError.self) {
                try await taskValue(launchedQueuedTask, named: "queued OCR cancellation")
            }
            #expect(coordinator.pendingRequestCount() == 0)
            #expect(await runner.startedCount() == 1)

            await runner.complete(call: 0, with: "first")
            #expect(try await taskValue(firstTask, named: "first OCR") == "first")
            #expect(await runner.startedCount() == 1)
            #expect(await runner.maximumConcurrentCount() == 1)
        } catch {
            await cancelAndDrain(
                tasks: [firstTask] + (queuedTask.map { [$0] } ?? []),
                runner: runner
            )
            throw error
        }
    }

    @Test("Existing Chinese screenshot is recognized with the CPU fallback")
    func existingChineseFixtureCPURecognitionSmoke() async throws {
        let input = try existingChineseFixture()
        let text = try await VisionScreenshotOCRAttemptRunner().recognizeText(
            in: input.image,
            mode: .cpuFallback
        )

        #expect(text.contains("截图"))
    }

    @Test("The app's headless worker recognizes both file and in-memory inputs")
    func workerRoundTrip() async throws {
        let input = try existingChineseFixture()
        guard case .file(let url) = input.source else {
            Issue.record("Expected a file fixture")
            return
        }
        let data = try Data(contentsOf: url)
        let memory = ScreenshotOCRInput(image: input.image, source: .data(data))
        let runner = ScriptedOCRAttemptRunner(outcomes: [.readerFailure, .readerFailure])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: testWorker, coordinator: ScreenshotOCRExecutionCoordinator()
        )
        let fileText = try await recognizer.recognizeText(in: input)
        let memoryText = try await recognizer.recognizeText(in: memory)
        #expect(fileText.contains("截图"))
        #expect(memoryText.contains("截图"))
        #expect(await runner.recordedModes() == [.automatic, .cpuFallback])
    }

    @Test("Bad worker input fails closed without returning an empty success")
    func workerRejectsInvalidData() async throws {
        let input = try existingChineseFixture()
        let invalid = ScreenshotOCRInput(image: input.image, source: .data(Data("invalid".utf8)))
        await #expect(throws: (any Error).self) {
            try await testWorker.recognizeText(in: invalid)
        }
    }

    @Test("A worker timeout never returns partial text")
    func workerTimeout() async throws {
        let input = try existingChineseFixture()
        let worker = ScreenshotOCRWorker(executableURL: testWorker.executableURL, timeout: .milliseconds(1))
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await worker.recognizeText(in: input)
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("A real worker cancellation releases the OCR coordinator")
    func cancelledWorkerDoesNotBlockTheQueue() async throws {
        let input = try existingChineseFixture()
        let coordinator = ScreenshotOCRExecutionCoordinator()
        let runner = ScriptedOCRAttemptRunner(outcomes: [.readerFailure, .readerFailure, .text("下一次")])
        let recognizer = VisionScreenshotTextRecognizer(
            runner: runner, recovery: testWorker, coordinator: coordinator
        )
        let task = Task { try await recognizer.recognizeText(in: input) }
        let started = await waitUntil { await runner.recordedModes().count == 2 }
        #expect(started)
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await taskValue(task, named: "cancelled worker")
        }
        #expect(try await recognizer.recognizeText(in: input) == "下一次")
        #expect(coordinator.pendingRequestCount() == 0)
    }

    private var testWorker: ScreenshotOCRWorker {
        let products = Bundle(for: OCRTestBundle.self).bundleURL.deletingLastPathComponent()
        return ScreenshotOCRWorker(executableURL: products.appendingPathComponent("CrossToolApp"))
    }

    private func fragment(
        text: String,
        tileIndex: Int,
        top: Double,
        bottom: Double,
        minX: Double,
        maxX: Double,
        confidence: Float = 0.9,
        edgeDistance: Double = 100
    ) -> ScreenshotOCRFragment {
        ScreenshotOCRFragment(
            text: text,
            tileIndex: tileIndex,
            top: top,
            bottom: bottom,
            minX: minX,
            maxX: maxX,
            confidence: confidence,
            edgeDistance: edgeDistance
        )
    }

    private func existingChineseFixture() throws -> ScreenshotOCRInput {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureURL = repositoryRoot
            .appendingPathComponent("docs/assets/macos-capture.jpg")
        let source = try #require(CGImageSourceCreateWithURL(fixtureURL as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return ScreenshotOCRInput(image: image, source: .file(fixtureURL))
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(5),
        _ condition: () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)

        repeat {
            if await condition() { return true }
            guard !Task.isCancelled, clock.now < deadline else { return false }
            try? await clock.sleep(for: pollInterval)
        } while clock.now < deadline

        return await condition()
    }

    private func taskValue<T: Sendable>(
        _ task: Task<T, Error>,
        named name: String,
        timeout: Duration = .seconds(2)
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await task.value
            }
            group.addTask {
                try await ContinuousClock().sleep(for: timeout)
                task.cancel()
                throw OCRAsyncTestError.timedOut(name)
            }

            defer { group.cancelAll() }
            let result = try await group.next()
            return try #require(result)
        }
    }

    private func cancelAndDrain(
        tasks: [Task<String, Error>],
        runner: BlockingOCRAttemptRunner
    ) async {
        tasks.forEach { $0.cancel() }
        await runner.cancelAll()
        for task in tasks {
            _ = try? await taskValue(
                task,
                named: "OCR test cleanup",
                timeout: .seconds(1)
            )
        }
    }
}

private enum OCRAsyncTestError: Error {
    case timedOut(String)
}

private final class OCRTestBundle: NSObject {}

private actor RecordingOCRRecovery: ScreenshotTextRecognizing {
    enum Outcome: Sendable { case text(String), failure, cancel }
    private var outcomes: [Outcome]
    private(set) var calls = 0

    init(outcomes: [Outcome]) { self.outcomes = outcomes }

    func recognizeText(in input: ScreenshotOCRInput) async throws -> String {
        calls += 1
        guard !outcomes.isEmpty else {
            Issue.record("Unexpected isolated OCR attempt")
            throw ScreenshotTextRecognitionError.recoveryFailed
        }
        switch outcomes.removeFirst() {
        case .text(let text): return text
        case .failure: throw ScreenshotTextRecognitionError.recoveryFailed
        case .cancel: throw CancellationError()
        }
    }
}

private actor ScriptedOCRAttemptRunner: ScreenshotOCRAttemptRunning {
    enum Outcome: Sendable {
        case text(String)
        case failure(domain: String, code: Int, message: String)
        case cancellation

        static let readerFailure = Self.failure(
            domain: "TextRecognition.CRImageReaderError", code: 1, message: "reader failed"
        )
    }

    private var outcomes: [Outcome]
    private var modes: [ScreenshotOCRAttemptMode] = []

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func recognizeText(
        in image: CGImage,
        mode: ScreenshotOCRAttemptMode
    ) async throws -> String {
        modes.append(mode)
        let outcome = outcomes.isEmpty ? .text("") : outcomes.removeFirst()
        switch outcome {
        case .text(let text):
            return text
        case .failure(let domain, let code, let message):
            throw NSError(
                domain: domain,
                code: code,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        case .cancellation:
            throw CancellationError()
        }
    }

    func recordedModes() -> [ScreenshotOCRAttemptMode] {
        modes
    }
}

private actor BlockingOCRAttemptRunner: ScreenshotOCRAttemptRunning {
    private var callCount = 0
    private var concurrentCount = 0
    private var maximumConcurrent = 0
    private var continuations: [Int: CheckedContinuation<String, Error>] = [:]
    private var cancelledCalls: Set<Int> = []
    private var activeCalls: Set<Int> = []

    func recognizeText(
        in image: CGImage,
        mode: ScreenshotOCRAttemptMode
    ) async throws -> String {
        let call = callCount
        callCount += 1
        concurrentCount += 1
        maximumConcurrent = max(maximumConcurrent, concurrentCount)
        activeCalls.insert(call)
        defer {
            concurrentCount -= 1
            activeCalls.remove(call)
            cancelledCalls.remove(call)
        }

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || cancelledCalls.remove(call) != nil {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuations[call] = continuation
                }
            }
        }, onCancel: {
            Task { await self.cancel(call: call) }
        })
    }

    func startedCount() -> Int {
        callCount
    }

    func maximumConcurrentCount() -> Int {
        maximumConcurrent
    }

    func complete(call: Int, with text: String) {
        cancelledCalls.remove(call)
        continuations.removeValue(forKey: call)?.resume(returning: text)
    }

    func cancelAll() {
        let pending = Array(continuations.values)
        continuations.removeAll()
        cancelledCalls.formUnion(activeCalls)
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func cancel(call: Int) {
        guard activeCalls.contains(call) else { return }
        guard let continuation = continuations.removeValue(forKey: call) else {
            cancelledCalls.insert(call)
            return
        }
        continuation.resume(throwing: CancellationError())
    }
}

private final class RecordingOCRCancellationRequest: ScreenshotOCRCancellationRequest,
    @unchecked Sendable {
    private let lock = NSLock()
    private var storedCancelCount = 0

    var cancelCount: Int {
        lock.withLock { storedCancelCount }
    }

    func cancel() {
        lock.withLock {
            storedCancelCount += 1
        }
    }
}
