import Foundation
import WallpaperMacCore

/// Runs SteamCMD login against the persistent Steam home and records the
/// username only after Steam confirms the login.
actor SteamLoginService {
    enum LoginError: Error, LocalizedError {
        case notInstalled
        case launch(String)
        case failed(SteamCMDFailure)
        case exitedWithoutConfirmation

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "尚未安装 SteamCMD。请先在浏览工坊时完成一次安装，或重试。"
            case .launch(let message):
                return "无法启动 SteamCMD：\(message)"
            case .failed(let failure):
                return failure.userMessage
            case .exitedWithoutConfirmation:
                return "SteamCMD 未确认登录成功。请检查账号密码与 Steam Guard 后重试。"
            }
        }
    }

    private struct AttemptResult {
        let exitedSuccessfully: Bool
        let signInAccepted: Bool
        let failure: SteamCMDFailure?
        let guardCodeWasSubmitted: Bool
        let guardCodeMissing: Bool
    }

    private let coordinator = WorkshopDownloadCoordinator()
    private let sessionStore = SteamSessionStore()

    var isLoggedIn: Bool {
        let context = WorkshopDownloadCoordinator.Context(
            rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
            credentials: nil
        )
        return sessionStore.isLoggedIn(configuration: context.sessionConfiguration)
    }

    var savedUsername: String? { sessionStore.savedUsername }

    /// Installs SteamCMD if needed, then retries transient transport failures
    /// with bounded backoff. Password and Guard code are sent over stdin only.
    func login(
        username: String,
        password: String,
        steamGuardCode: String?,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else {
            throw LoginError.exitedWithoutConfirmation
        }
        let context = WorkshopDownloadCoordinator.Context(
            rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
            credentials: .init(
                username: trimmedUser,
                password: password,
                steamGuardCode: steamGuardCode
            )
        )
        try sessionStore.prepareHome(context.sessionConfiguration)
        let executable = try await coordinator.ensureSteamCMD(context: context)

        for attempt in 1...SteamLoginRetryPolicy.maximumAttempts {
            try Task.checkCancellation()
            onStatus?("正在连接 Steam（第 \(attempt)/\(SteamLoginRetryPolicy.maximumAttempts) 次）…")
            let result = try await runLoginAttempt(
                executable: executable,
                username: trimmedUser,
                password: password,
                steamGuardCode: steamGuardCode,
                steamHome: context.steamHomeDirectory
            )

            if result.guardCodeMissing {
                throw LoginError.failed(.missingSteamGuardCode)
            }

            // A recognized failure must win over an earlier sign-in milestone
            // or an old Steam cache; otherwise a failed attempt can look logged in.
            try Task.checkCancellation()
            if result.failure == nil && result.signInAccepted && result.exitedSuccessfully {
                let previous = sessionStore.savedUsername
                try sessionStore.writeSessionMarker(
                    username: trimmedUser,
                    configuration: context.sessionConfiguration
                )
                sessionStore.saveUsername(trimmedUser)
                if let previous, previous.caseInsensitiveCompare(trimmedUser) != .orderedSame {
                    await SteamWorkshopSession.shared.signOut()
                } else {
                    await SteamWorkshopSession.shared.resetClient()
                }
                return
            }

            guard let failure = result.failure else {
                throw LoginError.exitedWithoutConfirmation
            }
            if let delay = SteamLoginRetryPolicy.delayBeforeRetry(
                failure: failure,
                completedAttempt: attempt,
                steamGuardCodeWasSubmitted: result.guardCodeWasSubmitted
            ) {
                onStatus?("Steam 网络暂时不可用，\(delay) 秒后自动重试（\(attempt)/\(SteamLoginRetryPolicy.maximumAttempts)）…")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            throw LoginError.failed(failure)
        }
        throw LoginError.exitedWithoutConfirmation
    }

    func logout() async throws {
        let context = WorkshopDownloadCoordinator.Context(
            rootDirectory: WorkshopDownloadCoordinator.defaultRootDirectory(),
            credentials: nil
        )
        try sessionStore.logout(configuration: context.sessionConfiguration)
        await SteamWorkshopSession.shared.signOut()
    }

    private func runLoginAttempt(
        executable: URL,
        username: String,
        password: String,
        steamGuardCode: String?,
        steamHome: URL
    ) async throws -> AttemptResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = SteamLoginCommand.login(account: username)
        process.currentDirectoryURL = steamHome
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": steamHome.path,
            "TMPDIR": steamHome.appendingPathComponent("tmp").path,
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8"
        ]
        try FileManager.default.createDirectory(
            at: steamHome.appendingPathComponent("tmp"),
            withIntermediateDirectories: true
        )

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw LoginError.launch(error.localizedDescription)
        }

        let credentials = SteamCMDSession.Credentials(
            username: username,
            password: password,
            steamGuardCode: steamGuardCode
        )
        let stdinHandle = stdinPipe.fileHandleForWriting
        let answered = LoginAnswered()
        let stdoutParser = SteamCMDOutputParser()
        let stderrParser = SteamCMDOutputParser()
        let activity = LoginActivityStamp()

        let stdoutReader = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let handle = stdoutPipe.fileHandleForReading
                handle.readabilityHandler = { h in
                    let chunk = h.availableData
                    if chunk.isEmpty {
                        h.readabilityHandler = nil
                        cont.resume()
                        return
                    }
                    activity.touch()
                    let text = String(data: chunk, encoding: .utf8)
                        ?? String(decoding: chunk, as: UTF8.self)
                    for event in stdoutParser.consume(text) {
                        Self.answerPrompt(
                            for: event,
                            credentials: credentials,
                            answered: answered,
                            stdinHandle: stdinHandle,
                            process: process
                        )
                    }
                }
            }
            _ = stdoutParser.finish()
        }

        let stderrReader = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let handle = stderrPipe.fileHandleForReading
                handle.readabilityHandler = { h in
                    let chunk = h.availableData
                    if chunk.isEmpty {
                        h.readabilityHandler = nil
                        cont.resume()
                        return
                    }
                    activity.touch()
                    let text = String(data: chunk, encoding: .utf8)
                        ?? String(decoding: chunk, as: UTF8.self)
                    for event in stderrParser.consume(text) {
                        Self.answerPrompt(
                            for: event,
                            credentials: credentials,
                            answered: answered,
                            stdinHandle: stdinHandle,
                            process: process
                        )
                    }
                }
            }
            _ = stderrParser.finish()
        }

        let idleTimeout: Duration = .seconds(180)
        var didTimeOut = false
        while process.isRunning {
            if Task.isCancelled { break }
            if ContinuousClock.now - activity.lastActivity >= idleTimeout {
                didTimeOut = true
                break
            }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                break
            }
        }

        if process.isRunning {
            Self.terminate(process)
            process.waitUntilExit()
        }
        _ = await stdoutReader.value
        _ = await stderrReader.value
        stdinPipe.fileHandleForWriting.closeFile()

        if Task.isCancelled {
            throw CancellationError()
        }

        let stdoutSnapshot = stdoutParser.current
        let stderrSnapshot = stderrParser.current
        let failure = stdoutSnapshot.failure
            ?? stderrSnapshot.failure
            ?? (didTimeOut ? .timeout : nil)
        return AttemptResult(
            exitedSuccessfully: process.terminationReason == .exit && process.terminationStatus == 0,
            signInAccepted: stdoutSnapshot.signInAccepted || stderrSnapshot.signInAccepted,
            failure: failure,
            guardCodeWasSubmitted: answered.guardCodeWasSubmitted,
            guardCodeMissing: answered.guardCodeMissing
        )
    }

    private static func answerPrompt(
        for event: SteamCMDOutputParser.Event,
        credentials: SteamCMDSession.Credentials,
        answered: LoginAnswered,
        stdinHandle: FileHandle,
        process: Process
    ) {
        switch event {
        case .prompt(.password):
            guard answered.markPasswordSent() else { return }
            writeLine(credentials.password, to: stdinHandle)
        case .prompt(.steamGuard):
            if let code = credentials.steamGuardCode {
                guard answered.markGuardSent() else { return }
                writeLine(code, to: stdinHandle)
            } else if answered.markGuardMissing() {
                process.terminate()
            }
        default:
            break
        }
    }

    private static func writeLine(_ value: String, to handle: FileHandle) {
        var data = Data(value.utf8)
        data.append(0x0A)
        try? handle.write(contentsOf: data)
    }

    private static func terminate(_ process: Process) {
        process.terminate()
        let killDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while process.isRunning && ContinuousClock.now < killDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

private final class LoginAnswered: @unchecked Sendable {
    private let lock = NSLock()
    private var passwordSent = false
    private var guardCodeSent = false
    private var guardMissing = false

    func markPasswordSent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !passwordSent else { return false }
        passwordSent = true
        return true
    }

    func markGuardSent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !guardCodeSent else { return false }
        guardCodeSent = true
        return true
    }

    func markGuardMissing() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !guardMissing else { return false }
        guardMissing = true
        return true
    }

    var guardCodeWasSubmitted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return guardCodeSent
    }

    var guardCodeMissing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return guardMissing
    }
}

private final class LoginActivityStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now

    func touch() {
        lock.lock()
        value = ContinuousClock.now
        lock.unlock()
    }

    var lastActivity: ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
