import CoreGraphics
import Foundation
import Testing
@testable import AirRefresh

/// AirRefresh used to sign people out of Xcode about once a week: an automatic
/// refresh ran `xcodebuild` while the Mac was locked, Xcode could not read its
/// credentials from the keychain, and it removed the Apple ID. These tests pin
/// down everything that now keeps that from happening, and what limits the
/// damage if Xcode is signed out anyway.
@MainActor
struct XcodeSignInTests {

    private func run(_ fake: FakePipeline, _ slot: ProjectSlot = FakePipeline.slot()) async -> (SlotRunner, RunOutcome?) {
        let runner = SlotRunner(id: UUID(), environment: fake.environment)
        var outcome: RunOutcome?
        runner.onFinished = { result, _ in outcome = result }
        await runner.resync(slot: slot)?.value
        return (runner, outcome)
    }

    // MARK: Locked Mac

    @Test func aLockedMacRunsNothingAndIsNotAFailure() async {
        let fake = FakePipeline()
        fake.screenLocked = true
        let (runner, outcome) = await run(fake)

        #expect(fake.commands.isEmpty)
        #expect(fake.archiveScopes.isEmpty)
        #expect(outcome == .stopped)
        #expect(runner.phase == .cancelled)
        #expect(runner.plainLog.contains("the Mac is locked"))
    }

    @Test func lockingMidRunStopsBeforeTheBuildAndPutsProfilesBack() async {
        let fake = FakePipeline()
        fake.locksDuring = .settings
        let (_, outcome) = await run(fake)

        #expect(outcome == .stopped)
        #expect(!fake.issued(.build))
        #expect(fake.archiveScopes == [.coveringBundleID("com.example.Notes")])
        #expect(fake.restoredBackups == [URL(fileURLWithPath: "/backups/x")])
    }

    @Test func ipaSlotsAlsoWaitForUnlock() async {
        let fake = FakePipeline()
        fake.screenLocked = true
        let (_, outcome) = await run(fake, FakePipeline.ipaSlot(in: fake))
        #expect(outcome == .stopped)
        #expect(fake.commands.isEmpty)
    }

    @Test func theSchedulerWaitsForUnlockEvenOnTheLastDay() {
        var situation = Scheduler.Situation()
        situation.daysUntilExpiry = 0
        situation.screenLocked = true
        #expect(Scheduler.verdict(for: situation, rules: .init()) == .waitingForUnlock)

        situation.screenLocked = false
        #expect(Scheduler.verdict(for: situation, rules: .init()) == .dueNow)
    }

    @Test func lockStateIsReadFromTheSession() {
        #expect(MacSession.isLocked(["CGSSessionScreenIsLocked": true]))
        #expect(MacSession.isLocked([kCGSessionOnConsoleKey as String: false]))
        #expect(!MacSession.isLocked([kCGSessionOnConsoleKey as String: true]))
        #expect(!MacSession.isLocked([:]))
    }

    // MARK: Xcode signed out

    @Test func noXcodeAccountMeansNothingIsMoved() async {
        let fake = FakePipeline()
        fake.xcodeAccounts = 0
        let (runner, outcome) = await run(fake)

        #expect(outcome == .failed)
        #expect(fake.archiveScopes.isEmpty)
        #expect(!fake.issued(.build))
        #expect(runner.hints.first?.contains("Xcode ▸ Settings ▸ Accounts") == true)
    }

    @Test func anUnknownAccountListDoesNotBlockTheRun() async {
        let fake = FakePipeline()
        fake.xcodeAccounts = nil
        let (_, outcome) = await run(fake)
        #expect(outcome == .succeeded)
    }

    @Test func accountsAreCountedAcrossEnvironments() {
        #expect(XcodeAccounts.count(in: ["IDE.Identifiers.Prod": []]) == 0)
        #expect(XcodeAccounts.count(in: ["IDE.Identifiers.Prod": [["identifier": "a"]], "Other": [["x": 1]]]) == 2)
        #expect(XcodeAccounts.count(in: nil) == nil)
        #expect(XcodeAccounts.count(in: "nonsense") == nil)
    }

    // MARK: Damage control

    @Test func aFailedBuildPutsTheMovedProfilesBack() async {
        // The 1.0 behaviour this replaces: the reset moved a profile with days
        // left on it, the build failed on "No Accounts", and the app was left
        // to die early.
        let fake = FakePipeline()
        fake.exitCodes[.build] = 65
        fake.output[.build] = ["error: No Accounts: Add a new account in Accounts settings."]
        let (runner, outcome) = await run(fake)

        #expect(outcome == .failed)
        #expect(fake.restoredBackups == [URL(fileURLWithPath: "/backups/x")])
        #expect(runner.hints.contains { $0.contains("signed out of your Apple ID") })
    }

    @Test func aSuccessfulBuildRestoresNothing() async {
        let fake = FakePipeline()
        let (_, outcome) = await run(fake)
        #expect(outcome == .succeeded)
        #expect(fake.restoredBackups.isEmpty)
    }

    @Test func aFailureAfterTheBuildDoesNotUndoTheNewProfile() async {
        let fake = FakePipeline()
        fake.exitCodes[.install] = 1
        _ = await run(fake)
        #expect(fake.restoredBackups.isEmpty)
    }

    @Test func restoringPutsProfilesBackWithoutOverwriting() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appending(path: "Provisioning Profiles")
        let bucket = root.appending(path: "backup/Provisioning Profiles")
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: bucket.appending(path: "one.mobileprovision"))
        try Data("old".utf8).write(to: bucket.appending(path: "two.mobileprovision"))
        try Data("newer".utf8).write(to: live.appending(path: "two.mobileprovision"))

        var log: [String] = []
        SigningReset.restore(from: root.appending(path: "backup"), into: [live]) { log.append($0) }
        #expect(FileManager.default.fileExists(atPath: live.appending(path: "one.mobileprovision").path))
        #expect(try String(contentsOf: live.appending(path: "two.mobileprovision"), encoding: .utf8) == "newer")
        #expect(log.last == "· put 1 profile(s) back where they were")
    }
}
