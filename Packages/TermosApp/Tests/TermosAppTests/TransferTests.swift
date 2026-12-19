import Foundation
import TermosSession
import TermosSFTP
import TermosStore
import TermosSSH
import Testing

@testable import TermosApp

@MainActor
@Suite("Transfers", .removesDefaultsSuites)
struct TransferTests {
    static func file(_ name: String) throws -> (url: URL, directory: URL) {
        let directory = try workspaceTempDirectory()
        let url = directory.appendingPathComponent(name)
        try Data("hello".utf8).write(to: url)
        return (url, directory)
    }

    @Test func aFailedUploadIsGroupedByHostAndNotifiedInTheBackground() async throws {
        let notifier = SilentTransferNotifier()
        notifier.appIsActive = false
        let environment = try await makeEnvironment(notifier: notifier)
        let host = try await addHost(environment, label: "db-primary")
        let (url, directory) = try Self.file("report.pdf")
        defer { try? FileManager.default.removeItem(at: directory) }
        let center = environment.transfers

        let item = try #require(center.upload([url], to: "/var/backups", on: .host(host.id)).first)
        #expect(notifier.prepareCount == 1)
        #expect(await eventually { item.state.isSettled })
        guard case .failed(.connection(.ssh(.missingTool))) = item.state else {
            Issue.record("unexpected state \(item.state)")
            return
        }
        #expect(center.settledCount == 1)
        #expect(center.lastSettled === item)
        #expect(notifier.posted.count == 1)
        #expect(notifier.posted.first?.title == "Transfer of report.pdf failed")
        #expect(notifier.posted.first?.body.hasPrefix("db-primary: ") == true)

        let groups = center.groups
        #expect(groups.count == 1)
        #expect(groups.first?.summary.name == "db-primary")
        #expect(groups.first?.summary.color == Presentation.color(tint: host.tint, id: host.id))
        #expect(groups.first?.items.map(\.id) == [item.id])
        #expect(!center.hasFinished)
        center.engine.clearFinished()
        #expect(center.items.count == 1, "failed items stay until removed")
    }

    @Test func nothingIsPostedWhileTheAppIsActive() async throws {
        let notifier = SilentTransferNotifier()
        let environment = try await makeEnvironment(notifier: notifier)
        let host = try await addHost(environment, label: "api")
        let (url, directory) = try Self.file("a.txt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try #require(environment.transfers.upload([url], to: "/tmp", on: .host(host.id)).first)
        #expect(await eventually { item.state.isSettled })
        #expect(notifier.posted.isEmpty)
    }

    @Test func activeTransfersCountAsLiveWorkAndQuitListsThem() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api")
        let (url, directory) = try Self.file("big.iso")
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try #require(environment.transfers.upload([url], to: "/tmp", on: .host(host.id)).first)
        #expect(await eventually { if case .connecting = item.state { true } else { false } })
        #expect(environment.transfers.activeCount == 1)
        #expect(environment.sessions.hasLiveWork)
        let text = TransferRowText(item, hostName: "api", localizer: Localizer(language: .russian), now: .now)
        #expect(text.detail.hasPrefix("Подключение"))
        await environment.sessions.shutdown(deadline: .seconds(2))
        #expect(item.state == .cancelled, "\(item.state)")
        #expect(environment.transfers.activeCount == 0)
    }

    /// An environment whose fake server holds `/srv/report.pdf`, and a host on it.
    static func promiseRig() async throws -> (AppEnvironment, FakeAITransport, SessionTarget, URL) {
        let transport = FakeAITransport()
        let environment = try await makeEnvironment(transport: transport)
        let identity = try await addPasswordIdentity(environment, name: "login", username: "deploy", password: "pw")
        let host = try await addHost(environment, label: "files", hostname: "10.0.0.7", identity: identity.id)
        transport.trust("10.0.0.7")
        transport.sftp.setDirectory("/srv")
        transport.sftp.setFile("/srv/report.pdf", Data("remote".utf8))
        return (environment, transport, .host(host.id), try workspaceTempDirectory())
    }

    static let report = RemoteSource(path: "/srv/report.pdf", isDirectory: false, size: 6)

    @Test func promiseReplacesExactlyThePromisedPath() async throws {
        let (environment, _, target, directory) = try await Self.promiseRig()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("report 3.pdf")
        try Data().write(to: url)

        let error = await environment.transfers.fulfillPromise(Self.report, from: target, to: url)

        #expect(error == nil)
        #expect(try Data(contentsOf: url) == Data("remote".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["report 3.pdf"])
    }

    @Test func promiseLeavesAFileThatHoldsData() async throws {
        let (environment, _, target, directory) = try await Self.promiseRig()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("report.pdf")
        try Data("local".utf8).write(to: url)

        let error = await environment.transfers.fulfillPromise(Self.report, from: target, to: url)

        #expect((error as? CocoaError)?.code == .fileWriteFileExists)
        #expect(try Data(contentsOf: url) == Data("local".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["report.pdf"])
    }

    @Test func promiseFailsWhenTheDownloadFailsOrIsCancelled() async throws {
        let (environment, transport, target, directory) = try await Self.promiseRig()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = RemoteSource(path: "/srv/none.pdf", isDirectory: false)
        #expect(await environment.transfers.fulfillPromise(missing, from: target, to: directory.appendingPathComponent("none.pdf")) != nil)

        transport.sftp.setFile("/srv/big.bin", Data(count: 2_000_000))
        transport.sftp.dataDelay = .milliseconds(20)
        let big = RemoteSource(path: "/srv/big.bin", isDirectory: false, size: 2_000_000)
        let url = directory.appendingPathComponent("big.bin")
        let fulfilling = Task { await environment.transfers.fulfillPromise(big, from: target, to: url) }
        #expect(await eventually { environment.transfers.items.last?.state == .running })
        environment.transfers.engine.cancel(try #require(environment.transfers.items.last).id)
        #expect(await fulfilling.value != nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func promiseFailsWhenTheDownloadStaysPaused() async throws {
        let (environment, transport, target, directory) = try await Self.promiseRig()
        defer { try? FileManager.default.removeItem(at: directory) }
        transport.sftp.setFile("/srv/big.bin", Data(count: 2_000_000))
        transport.sftp.dataDelay = .milliseconds(20)
        let big = RemoteSource(path: "/srv/big.bin", isDirectory: false, size: 2_000_000)
        let fulfilling = Task {
            await environment.transfers.fulfillPromise(
                big, from: target, to: directory.appendingPathComponent("big.bin"), pauseGrace: .milliseconds(300))
        }
        #expect(await eventually { environment.transfers.items.last?.state == .running })
        let item = try #require(environment.transfers.items.last)
        environment.transfers.engine.pause(item.id)

        #expect(await fulfilling.value != nil)
        #expect(item.state == .paused)
        environment.transfers.engine.cancel(item.id)
    }

    @Test func promiseNeverReportsSuccessForAnotherPath() async throws {
        let (environment, _, target, directory) = try await Self.promiseRig()
        defer { try? FileManager.default.removeItem(at: directory) }
        let written = directory.appendingPathComponent("report.pdf")
        let item = environment.transfers.download(Self.report, from: target, toFile: written)

        let error = await TransferCenter.promiseOutcome(
            item, promised: directory.appendingPathComponent("report 2.pdf"), pauseGrace: .seconds(10))

        #expect(TransferTests.isFinished(item.state))
        #expect(error != nil)
    }

    static func isFinished(_ state: TransferState) -> Bool {
        if case .finished = state { return true }
        return false
    }

    @Test func failureTextExistsInBothLanguages() {
        let errors: [SFTPError] = [
            .serverStatus(code: .noSuchFile, message: ""), .serverStatus(code: .permissionDenied, message: ""),
            .serverStatus(code: .failure, message: ""), .serverStatus(code: .unknown(99), message: ""),
            .serverStatus(code: .operationUnsupported, message: ""), .badMessage, .unexpectedResponse,
            .packetTooLarge(length: 1), .connectionLost, .closed, .unsupportedExtension("x"), .unsupportedServerVersion(6),
            .pathEscapesBase(path: ""), .directoryTooDeep(path: ""), .typeMismatch(path: ""), .unexpectedEndOfFile,
            .requestTooLarge(length: 1), .notStarted, .localFailure(path: "", code: EIO), .timedOut, .conflict(path: ""),
            .unsupportedFileType(path: ""), .nameCollision(path: ""), .symlinkLoop(path: ""), .malformedEntry(name: ""),
            .replacementRecoveryRequired(backup: "/b"), .cancelledAfterSend, .directoryTooLarge(path: ""),
            .sizeMismatch(path: "", expected: 1, actual: 2), .resumeIdentityRequired, .partialInUse(path: ""),
        ]
        for language in [AppLanguage.english, .russian] {
            let l = Localizer(language: language)
            for error in errors {
                #expect(L10n(rawValue: error.messageKey) != nil, "\(error.messageKey)")
                #expect(l.message(for: error) != l(.errorUnexpected), "\(error)")
            }
            let failures: [TransferFailure] = [
                .sftpUnavailable, .sftp(.timedOut), .reconnectGaveUp(.connectionLost),
                .entries(failed: 3, first: .serverStatus(code: .permissionDenied, message: ""), path: "a/b"),
                .connection(.hostNotFound),
            ]
            for failure in failures {
                #expect(l.message(for: failure) != l(.errorUnexpected), "\(failure)")
            }
        }
        let l = Localizer(language: .english)
        #expect(l.message(for: .localFailure(path: "", code: EACCES)) == l(.transferErrorLocalPermission))
        #expect(l.message(for: .localFailure(path: "", code: ENOSPC)) == l(.transferErrorLocalFull))
        #expect(l.message(for: TransferFailure.entries(failed: 3, first: .timedOut, path: "a/b")).contains("a/b"))
    }

    @Test func sortingKeepsFoldersFirst() {
        let entries = [
            RemoteEntry(path: "/a.txt", name: "a.txt", kind: .file, size: 300),
            RemoteEntry(path: "/b", name: "b", kind: .directory),
            RemoteEntry(path: "/C.log", name: "C.log", kind: .file, size: 10),
            RemoteEntry(path: "/link", name: "link", kind: .symlink, linksToDirectory: true),
            RemoteEntry(path: "/file10", name: "file10", kind: .file, size: 20),
            RemoteEntry(path: "/file9", name: "file9", kind: .file, size: 20),
        ]
        #expect(RemoteSort().sorted(entries).map(\.name) == ["b", "link", "a.txt", "C.log", "file9", "file10"])
        #expect(RemoteSort(column: .size, ascending: false).sorted(entries).map(\.name) == ["b", "link", "a.txt", "file9", "file10", "C.log"])
    }

    @Test func detailLinesBreakOnlyAfterASeparator() {
        let detail = TransferRowText.join(["1,2 МБ из 4,3 ГБ", "web-1", "12,3 МБ/с", "осталось 5 мин"])
        let lines = detail.split(separator: " ")
        #expect(lines.count == 4)
        #expect(lines.dropLast().allSatisfy { $0.hasSuffix("\u{00B7}") })
        #expect(lines.last == "осталось\u{00A0}5\u{00A0}мин")
    }

    @MainActor
    @Test(arguments: ["report.pdf", "archive.tar.gz", ".bashrc", "README"])
    func theSavePanelOffersTheWholeName(name: String) {
        let panel = RemoteFilesPanel.savePanel(name: name, prompt: "Download")
        #expect(panel.nameFieldStringValue == name)
        #expect(!panel.isExtensionHidden)
        #expect(!panel.canSelectHiddenExtension)
        #expect(panel.allowedContentTypes.isEmpty)
    }

    @Test(arguments: ["en", "ru"])
    func modificationDatesShowWholeAndFitTheColumn(language: String) throws {
        let locale = Locale(identifier: language)
        let calendar = Calendar.current
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 12)))
        let ten = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 10, minute: 0)))
        #expect(RemoteFileTable.Coordinator.shortDate(ten, locale: locale, now: now).hasSuffix("10:00"))
        let width = RemoteFileTable.Coordinator.modifiedWidth(locale: locale, now: now)
        for year in [2026, 2025] {
            for month in 1...12 {
                let date = try #require(calendar.date(from: DateComponents(year: year, month: month, day: 28, hour: 20, minute: 0)))
                let text = RemoteFileTable.Coordinator.shortDate(date, locale: locale, now: now)
                #expect(RemoteCellView.textWidth(text, monospaced: true) + RemoteCellView.horizontalInsets <= width, "\(text)")
            }
        }
    }

    @Test func newNamesAreSingleComponents() {
        #expect(RemoteBrowserModel.child(named: " logs ", in: "/var") == "/var/logs")
        #expect(RemoteBrowserModel.child(named: "a/b", in: "/var") == nil)
        #expect(RemoteBrowserModel.child(named: "..", in: "/var") == nil)
        #expect(RemoteBrowserModel.child(named: "", in: "/var") == nil)
        #expect(RemoteBrowserModel.child(named: "Новая папка", in: "/") == "/Новая папка")
    }

    @Test func aBrowserOpensOnceAndAgainAfterAFailedOpen() async throws {
        let transport = FakeAITransport()
        let environment = try await makeEnvironment(transport: transport)
        let host = try await addHost(environment, label: "web-1", hostname: "10.0.0.9")
        let browser = RemoteBrowserModel(target: .host(host.id), center: environment.transfers)
        defer { browser.close() }

        let refused = Task { await browser.open() }
        #expect(await eventually { if case .waitingForUser = browser.files.state { true } else { false } })
        await browser.open()
        browser.files.answer(.reject)
        await refused.value
        #expect(browser.path == nil)
        #expect(browser.failure != nil)

        transport.trust("10.0.0.9")
        async let first: Void = browser.open()
        async let second: Void = browser.open()
        _ = await (first, second)
        #expect(browser.failure == nil)
        #expect(browser.path == SFTPPath(transport.sftp.home))
        #expect(transport.prompts.get() == ["unknown"])
        await browser.open()
        #expect(transport.sftp.sessions.count == 1)
    }

    @Test func aConfirmedFileDeletionOutlivesTheDismissedAlert() async throws {
        let transport = FakeAITransport()
        let environment = try await makeEnvironment(transport: transport)
        let host = try await addHost(environment, label: "web-1", hostname: "10.0.0.9")
        transport.trust("10.0.0.9")
        let path = transport.sftp.home + "/old.txt"
        transport.sftp.setFile(path, Data("old".utf8))
        let browser = RemoteBrowserModel(target: .host(host.id), center: environment.transfers)
        defer { browser.close() }
        await browser.open()
        let entry = try #require(browser.entries.first { $0.path == SFTPPath(path) })

        browser.pendingDeletion = [entry]
        let deletion = browser.confirmDeletion()
        browser.pendingDeletion = nil
        await deletion?.value
        #expect(transport.sftp.data(path) == nil)
        #expect(!browser.entries.contains { $0.path == SFTPPath(path) })
    }

    @Test func aTabMakesOneBrowserAndClosesItWithTheTab() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api")
        let window = WindowModel(environment: environment)
        let handle = window.openSession(.host(host.id))
        let browser = environment.transfers.browser(for: handle)
        #expect(environment.transfers.browser(for: handle) === browser)
        #expect(browser.target == .host(host.id))
        window.requestClose(handle.id)
        window.confirmTabClose()
        #expect(browser.files.state == .idle)
    }
}
