import Foundation
import Testing
@testable import AirRefresh

/// The pipeline with an Apple ID signed in to AirRefresh: profiles come from
/// Apple first, and Xcode is never asked for an account.
@MainActor
struct ManagedPipelineTests {

    private func run(_ fake: FakePipeline, _ slot: ProjectSlot) async -> (SlotRunner, RunOutcome?) {
        let runner = SlotRunner(id: UUID(), environment: fake.environment)
        var outcome: RunOutcome?
        runner.onFinished = { result, _ in outcome = result }
        await runner.resync(slot: slot)?.value
        return (runner, outcome)
    }

    @Test func profilesAreFetchedBeforeAnythingIsArchived() async {
        let fake = FakePipeline()
        fake.managed = true
        let (_, outcome) = await run(fake, FakePipeline.slot())

        #expect(outcome == .succeeded)
        #expect(Array(fake.events.prefix(3)) == ["fetch", "archive", "install"])
        #expect(fake.profileRequests == [ManagedSigning.Request(
            teamID: "ABCDE12345", bundleIDs: ["com.example.Notes"],
            deviceUDID: "00008120-000A1B2C3D4E5F60", deviceName: "iPhone")])
    }

    @Test func theBuildNeverAsksXcodeForAnAccount() async {
        let fake = FakePipeline()
        fake.managed = true
        _ = await run(fake, FakePipeline.slot())

        let build = fake.command(.build)
        #expect(build != nil)
        #expect(build?.contains("-allowProvisioningUpdates") == false)
    }

    @Test func withoutAnAppleIDTheXcodePathIsUnchanged() async {
        let fake = FakePipeline()
        _ = await run(fake, FakePipeline.slot())

        #expect(fake.profileRequests.isEmpty)
        #expect(fake.command(.build)?.contains("-allowProvisioningUpdates") == true)
    }

    @Test func extensionsGetTheirOwnProfiles() async {
        let fake = FakePipeline()
        fake.managed = true
        fake.buildSettingsJSON = FakePipeline.settingsJSON(
            bundleID: "com.example.Notes", appPath: "/build/Products/Debug-iphoneos/Notes.app",
            extensionBundleID: "com.example.Notes.Widget")
        _ = await run(fake, FakePipeline.slot())

        #expect(fake.profileRequests.first?.bundleIDs == ["com.example.Notes", "com.example.Notes.Widget"])
        #expect(fake.archiveScopes == [.coveringBundleID("com.example.Notes"), .coveringBundleID("com.example.Notes.Widget")])
    }

    @Test func aFailedFetchLeavesEveryProfileWhereItWas() async {
        let fake = FakePipeline()
        fake.managed = true
        fake.fetchError = AppleIDError.needsSecondFactor
        let (runner, outcome) = await run(fake, FakePipeline.slot())

        #expect(outcome == .failed)
        #expect(fake.archiveScopes.isEmpty)
        #expect(!fake.issued(.build))
        #expect(runner.hints.first?.contains("Settings ▸ Apple ID") == true)
    }

    @Test func unreadableSettingsStopTheRunBeforeAnythingMoves() async {
        let fake = FakePipeline()
        fake.managed = true
        fake.buildSettingsJSON = nil
        let (_, outcome) = await run(fake, FakePipeline.slot())

        #expect(outcome == .failed)
        #expect(fake.profileRequests.isEmpty)
        #expect(fake.archiveScopes.isEmpty)
    }

    @Test func xcodePathPutsProfilesBackWhenTheBuildFails() async {
        // Exactly what happened with "No Accounts": the reset moved a profile
        // that still had days left, then Xcode could not make a new one.
        let fake = FakePipeline()
        fake.exitCodes[.build] = 65
        fake.output[.build] = ["error: No Accounts: Add a new account in Accounts settings."]
        let (runner, outcome) = await run(fake, FakePipeline.slot())

        #expect(outcome == .failed)
        #expect(fake.restoredBackups == [URL(fileURLWithPath: "/backups/x")])
        #expect(runner.hints.contains { $0.contains("Settings ▸ Apple ID") })
    }

    @Test func ipaSlotsDownloadInsteadOfBuildingAHelper() async {
        let fake = FakePipeline()
        fake.managed = true
        let slot = FakePipeline.ipaSlot(in: fake)
        let (_, outcome) = await run(fake, slot)

        #expect(outcome == .succeeded)
        #expect(fake.stubProjects.isEmpty)
        #expect(!fake.issued(.build))
        #expect(fake.profileRequests.first?.bundleIDs == ["com.example.Notes"])
        #expect(fake.profileRequests.first?.teamID == "ABCDE12345")
        #expect(fake.preparedApps.first?.profile == fake.installedProfile.url)
    }
}
