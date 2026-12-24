import Darwin
import Foundation
import ImageIO
import OSLog

/// The installed, signed executable can also perform one OCR request before
/// AppKit starts. The input travels via a read-only file descriptor or a pipe.
/// No clipboard access, image export, temporary files or paths on the command line.
struct ScreenshotOCRWorker: ScreenshotTextRecognizing {
    static let argument = "--onepane-ocr-worker"

    let executableURL: URL?
    let timeout: Duration

    init(executableURL: URL? = Bundle.main.executableURL, timeout: Duration = .seconds(60)) {
        self.executableURL = executableURL
        self.timeout = timeout
    }

    private enum WorkerError: Int, CustomNSError {
        static let errorDomain = "com.cross.crosstool.ocr-worker"
        case invalidExecutable = 1
        case invalidInput = 2
        case pipeSetupFailed = 3
        case missingResult = 4
    }

    func recognizeText(in input: ScreenshotOCRInput) async throws -> String {
        try Task.checkCancellation()
        guard let executableURL, executableURL.lastPathComponent == "CrossToolApp" else {
            throw WorkerError.invalidExecutable
        }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [Self.argument, String(input.image.width), String(input.image.height)]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let pendingWrite: (handle: FileHandle, data: Data)?
        switch input.source {
        case .file(let url):
            guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw WorkerError.invalidInput
            }
            process.standardInput = try FileHandle(forReadingFrom: url)
            pendingWrite = nil
        case .data(let data):
            let pipe = Pipe()
            // If the child exits while a large clipboard item is being sent,
            // report a write error instead of delivering SIGPIPE to the app.
            let handle = pipe.fileHandleForWriting
            guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw WorkerError.pipeSetupFailed
            }
            process.standardInput = pipe
            pendingWrite = (handle, data)
        }

        try Task.checkCancellation()
        try process.run()
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            if process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }

        // Read stdout while the child is running. A long screenshot can easily
        // produce more text than the pipe can hold before waitUntilExit().
        let result: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result<String, Error> {
                        if let pendingWrite {
                            defer { try? pendingWrite.handle.close() }
                            try pendingWrite.handle.write(contentsOf: pendingWrite.data)
                        }
                        let data = try output.fileHandleForReading.readToEnd()
                        process.waitUntilExit()
                        guard process.terminationStatus == 0, let data else {
                            throw WorkerError.missingResult
                        }
                        return try JSONDecoder().decode(String.self, from: data)
                    }
                    if process.isRunning { process.terminate() }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    static func runChild() -> Never {
        let args = CommandLine.arguments
        guard args.count == 4, let width = Int(args[2]), let height = Int(args[3]),
              width > 2, height > 2, isatty(STDIN_FILENO) == 0 else {
            exit(EXIT_FAILURE)
        }
        Task.detached(priority: .userInitiated) {
            do {
                guard let data = try FileHandle.standardInput.readToEnd(),
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      image.width == width, image.height == height else {
                    throw WorkerError.invalidInput
                }
                // Call the runner directly. A child must never spawn a child.
                let text = try await VisionScreenshotOCRAttemptRunner()
                    .recognizeText(in: image, mode: .automatic)
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(text))
                exit(EXIT_SUCCESS)
            } catch {
                let failure = ScreenshotOCRErrorSnapshot(error: error)
                Logger(subsystem: "com.cross.crosstool", category: "screenshot-ocr")
                    .error("OCR worker failed: \(failure.shortDescription, privacy: .public)")
                exit(EXIT_FAILURE)
            }
        }
        dispatchMain()
    }
}
