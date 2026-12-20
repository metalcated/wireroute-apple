// SPDX-License-Identifier: MIT

import NetworkExtension
import XCTest
@testable import WireRouteCore

final class AutomaticProfilePolicyTests: XCTestCase {
    private let home = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
    private let mobile = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
    private let office = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
    private var homeProfile: AutomaticProfileReference { .init(id: home, name: "Home") }
    private var mobileProfile: AutomaticProfileReference { .init(id: mobile, name: "Mobile") }
    private var officeProfile: AutomaticProfileReference { .init(id: office, name: "Office") }

    func testEditorKeepsMissingTargetsAndPrefersTheInstalledNameOnce() {
        let policy = AutomaticProfilePolicy(
            defaultProfile: homeProfile, cellularTarget: .profile(mobileProfile),
            ethernetTarget: .profile(officeProfile),
            wiFiAssignments: [.init(ssid: "Work", target: .profile(officeProfile))]
        )
        let renamed = AutomaticProfileReference(id: home, name: "Renamed")
        XCTAssertEqual(policy.editorProfiles(available: [renamed, renamed]), [renamed, mobileProfile, officeProfile])
    }

    func testSharedInterfaceKeyPreservesTheSavedRegistrationAfterRenameAndReorder() throws {
        let original = InstalledProfileIdentity(
            profile: .init(id: home, name: "Renamed"), keychainReference: Data([1])
        )
        let copy = InstalledProfileIdentity(profile: homeProfile, keychainReference: Data([2]))
        let other = InstalledProfileIdentity(profile: officeProfile, keychainReference: Data([3]))
        let snapshot = AutomaticProfileRuntimeSnapshot(
            policy: .init(isEnabled: true, defaultProfile: homeProfile),
            profiles: [.init(profile: homeProfile, keychainReference: Data([1]))]
        )
        let repairs = InstalledProfileIdentity.repairs(for: [copy, original, other], snapshot: snapshot)
        let copyID = try XCTUnwrap(repairs[0])
        XCTAssertNotEqual(copyID, home)
        XCTAssertNotEqual(copyID, office)
        XCTAssertEqual(repairs.count, 1)
        XCTAssertEqual(InstalledProfileIdentity.repairs(for: [other, original, copy], snapshot: snapshot), [2: copyID])
        let repaired = InstalledProfileIdentity(profile: .init(id: copyID, name: "Home"), keychainReference: Data([2]))
        XCTAssertTrue(InstalledProfileIdentity.repairs(for: [repaired, original, other], snapshot: snapshot).isEmpty)
        let profiles = try [repaired, original, other].map {
            AutomaticProfileRuntimeProfile(profile: $0.profile, keychainReference: try XCTUnwrap($0.keychainReference))
        }
        let updated = try AutomaticProfileRuntimeSnapshot(policy: snapshot.policy, profiles: profiles).validated()
        XCTAssertEqual(updated.profile(withID: copyID)?.keychainReference, Data([2]))
        XCTAssertEqual(updated.profile(withID: home)?.keychainReference, Data([1]))
    }

    func testSharedKeyWithoutRuntimeSnapshotRespectsSavedNameOrLeavesMissingRuleUnavailable() {
        let first = InstalledProfileIdentity(profile: .init(id: home, name: "A"), keychainReference: nil)
        let second = InstalledProfileIdentity(profile: homeProfile, keychainReference: nil)
        let third = InstalledProfileIdentity(profile: .init(id: home, name: "B"), keychainReference: nil)
        let snapshot = AutomaticProfileRuntimeSnapshot(
            policy: .init(wiFiAssignments: [.init(ssid: "Work", target: .profile(homeProfile))]), profiles: []
        )
        let named = InstalledProfileIdentity.repairs(for: [first, second, third], snapshot: snapshot)
        XCTAssertNil(named[1])
        XCTAssertEqual(Set(named.values).count, 2)
        let missing = InstalledProfileIdentity.repairs(for: [first, third], snapshot: snapshot)
        XCTAssertEqual(Set(missing.values).count, 2)
        XCTAssertFalse(missing.values.contains(home))
        let fresh = InstalledProfileIdentity.repairs(for: [second, first], snapshot: nil)
        XCTAssertEqual(Array(fresh.keys), [0])
    }

    func testTrustedWiFiTakesPriorityOverAssignmentAndFallback() {
        let policy = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            otherWiFiTarget: .profile(mobileProfile),
            trustedWiFiNames: ["Trusted"],
            wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Trusted", target: .profile(officeProfile))]
        )

        XCTAssertEqual(
            policy.decide(transport: .wiFi, wiFiName: "Trusted", availableProfileIDs: [home, mobile, office]),
            .disconnect
        )
    }

    func testSpecificWiFiAssignmentTakesPriorityOverOtherWiFi() {
        let policy = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            otherWiFiTarget: .profile(mobileProfile),
            wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Office", target: .profile(officeProfile))]
        )

        XCTAssertEqual(
            policy.decide(transport: .wiFi, wiFiName: "Office", availableProfileIDs: [home, mobile, office]),
            .connect(office)
        )
        XCTAssertEqual(
            policy.decide(transport: .wiFi, wiFiName: "Cafe", availableProfileIDs: [home, mobile, office]),
            .connect(mobile)
        )
    }

    func testUseDefaultResolvesToDefaultProfileOrVPNOff() {
        let enabled = AutomaticProfilePolicy(isEnabled: true, defaultProfile: homeProfile)
        let off = AutomaticProfilePolicy(isEnabled: true, defaultProfile: nil)

        XCTAssertEqual(
            enabled.decide(transport: .cellular, wiFiName: nil, availableProfileIDs: [home]),
            .connect(home)
        )
        XCTAssertEqual(
            off.decide(transport: .ethernet, wiFiName: nil, availableProfileIDs: [home]),
            .disconnect
        )
    }

    func testMissingProfileHoldsInsteadOfDisconnectingCurrentTunnel() {
        let policy = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            cellularTarget: .profile(mobileProfile)
        )

        XCTAssertEqual(
            policy.decide(transport: .cellular, wiFiName: nil, availableProfileIDs: [home]),
            .hold(.profileUnavailable(mobile))
        )
    }

    func testWiFiNameIsRequiredOnlyWhenRulesUseIt() {
        let basic = AutomaticProfilePolicy(isEnabled: true, defaultProfile: homeProfile)
        let named = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            trustedWiFiNames: ["Home"]
        )

        XCTAssertEqual(
            basic.decide(transport: .wiFi, wiFiName: nil, availableProfileIDs: [home]),
            .connect(home)
        )
        XCTAssertEqual(
            named.decide(transport: .wiFi, wiFiName: nil, availableProfileIDs: [home]),
            .hold(.wiFiNameUnavailable)
        )
    }

    func testValidationPreservesExactNamesAndRejectsDuplicatesAcrossRuleTypes() throws {
        let exact = try AutomaticProfilePolicy(
            trustedWiFiNames: ["  Home  "],
            wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Office ", target: .profile(officeProfile))]
        ).validated()

        XCTAssertEqual(exact.trustedWiFiNames, ["  Home  "])
        XCTAssertEqual(exact.wiFiAssignments.map(\.ssid), ["Office "])

        XCTAssertThrowsError(
            try AutomaticProfilePolicy(
                trustedWiFiNames: ["Home"],
                wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Home", target: .profile(officeProfile))]
            ).validated()
        ) { error in
            XCTAssertEqual(error as? AutomaticProfilePolicyError, .duplicateWiFiName("Home"))
        }
    }

    func testPolicyRoundTripsWithStableProfileReferences() throws {
        let policy = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            otherWiFiTarget: .profile(mobileProfile),
            cellularTarget: .vpnOff,
            ethernetTarget: .useDefault,
            trustedWiFiNames: ["Home"],
            wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Office", target: .profile(officeProfile))]
        )

        let data = try JSONEncoder().encode(policy)
        XCTAssertEqual(try JSONDecoder().decode(AutomaticProfilePolicy.self, from: data), policy)
    }

    func testRuntimeSnapshotValidatesReferencesAndResolvesProfiles() throws {
        let snapshot = try AutomaticProfileRuntimeSnapshot(
            revision: UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!,
            policy: AutomaticProfilePolicy(isEnabled: true, defaultProfile: homeProfile),
            profiles: [
                AutomaticProfileRuntimeProfile(
                    profile: homeProfile,
                    keychainReference: Data([0x01, 0x02]),
                    providerConfiguration: Data([0x03])
                )
            ]
        ).validated()

        XCTAssertEqual(snapshot.availableProfileIDs, [home])
        XCTAssertEqual(snapshot.profile(withID: home)?.profile, homeProfile)
        XCTAssertEqual(snapshot.decision(transport: .cellular, wiFiName: nil), .connect(home))
        XCTAssertEqual(
            try JSONDecoder().decode(
                AutomaticProfileRuntimeSnapshot.self,
                from: JSONEncoder().encode(snapshot)
            ),
            snapshot
        )
    }

    func testDisabledRuntimeSnapshotDoesNotRequirePrivateProfileMaterial() throws {
        let snapshot = try AutomaticProfileRuntimeSnapshot(
            policy: AutomaticProfilePolicy(
                isEnabled: false,
                defaultProfile: homeProfile,
                otherWiFiTarget: .profile(mobileProfile)
            ),
            profiles: []
        ).validated()

        XCTAssertTrue(snapshot.availableProfileIDs.isEmpty)
        XCTAssertEqual(
            snapshot.decision(transport: .wiFi, wiFiName: "Office"),
            .hold(.disabled)
        )
    }

    func testRuntimeSnapshotRejectsDuplicateAndUnprotectedProfiles() {
        XCTAssertThrowsError(
            try AutomaticProfileRuntimeSnapshot(
                policy: AutomaticProfilePolicy(),
                profiles: [
                    AutomaticProfileRuntimeProfile(profile: homeProfile, keychainReference: Data([0x01])),
                    AutomaticProfileRuntimeProfile(profile: homeProfile, keychainReference: Data([0x02]))
                ]
            ).validated()
        ) { error in
            XCTAssertEqual(error as? AutomaticProfileRuntimeSnapshotError, .duplicateProfile(home))
        }

        XCTAssertThrowsError(
            try AutomaticProfileRuntimeSnapshot(
                policy: AutomaticProfilePolicy(),
                profiles: [AutomaticProfileRuntimeProfile(profile: homeProfile, keychainReference: Data())]
            ).validated()
        ) { error in
            XCTAssertEqual(
                error as? AutomaticProfileRuntimeSnapshotError,
                .emptyKeychainReference(homeProfile.name)
            )
        }
    }

    func testUpdatingProfileRefreshesEveryStoredNameWithoutChangingIdentity() {
        let renamedHome = AutomaticProfileReference(id: home, name: "Renamed Home")
        let policy = AutomaticProfilePolicy(
            isEnabled: true,
            defaultProfile: homeProfile,
            otherWiFiTarget: .profile(homeProfile),
            cellularTarget: .profile(homeProfile),
            ethernetTarget: .profile(homeProfile),
            wiFiAssignments: [AutomaticWiFiAssignment(ssid: "Office", target: .profile(homeProfile))]
        ).updatingProfile(renamedHome)

        XCTAssertEqual(policy.defaultProfile, renamedHome)
        XCTAssertEqual(policy.otherWiFiTarget, .profile(renamedHome))
        XCTAssertEqual(policy.cellularTarget, .profile(renamedHome))
        XCTAssertEqual(policy.ethernetTarget, .profile(renamedHome))
        XCTAssertEqual(policy.wiFiAssignments.first?.target, .profile(renamedHome))
    }

    func testNetworkIdentityDistinguishesExactWiFiAndTransport() {
        XCTAssertEqual(
            AutomaticProfileNetworkObservation(transport: .wiFi, wiFiName: "Office").identity,
            "wiFi:Office"
        )
        XCTAssertEqual(
            AutomaticProfileNetworkObservation(transport: .cellular).identity,
            "cellular"
        )
        XCTAssertEqual(
            AutomaticProfileNetworkObservation(transport: .wiFi).identity,
            "wiFi:unknown"
        )
    }

    func testProviderCommandsRoundTripWithoutLosingManualOrNetworkIntent() throws {
        let observation = AutomaticProfileNetworkObservation(
            transport: .wiFi,
            wiFiName: "Office"
        )
        let commands: [AutomaticProfileProviderCommand] = [
            .networkChanged(observation),
            .activateManually(profileID: office, network: observation),
            .deactivateManually(network: observation),
            .reloadSnapshot
        ]

        for command in commands {
            let data = try JSONEncoder().encode(command)
            XCTAssertEqual(
                try JSONDecoder().decode(AutomaticProfileProviderCommand.self, from: data),
                command
            )
        }
    }

    func testRuntimeStateRoundTripsNetworkUsedForManualOwnership() throws {
        let observation = AutomaticProfileNetworkObservation(
            transport: .wiFi,
            wiFiName: "Office"
        )
        let state = AutomaticProfileRuntimeState(
            snapshotRevision: UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!,
            policyRevision: UUID(uuidString: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE")!,
            activeProfile: officeProfile,
            ownership: .manual,
            networkIdentity: observation.identity,
            network: observation
        )

        XCTAssertEqual(
            try JSONDecoder().decode(
                AutomaticProfileRuntimeState.self,
                from: JSONEncoder().encode(state)
            ),
            state
        )
    }
}

@MainActor
final class AutomaticProfileControllerRecoveryTests: XCTestCase {
    private typealias Recovery = AutomaticProfileControllerRecovery

    func testDisabledRegistrationIsReenabledAndVerifiedWithoutChangingRules() async throws {
        let controller = NETunnelProviderManager()
        controller.onDemandRules = [NEOnDemandRuleConnect()]
        controller.isOnDemandEnabled = true
        controller.isEnabled = true
        var storedEnabled = false
        var calls = [String]()
        let ready = try await Recovery.prepare(
            controller, isCurrent: { true },
            load: {
                calls.append("load")
                $0.isEnabled = storedEnabled
            },
            save: {
                calls.append("save")
                storedEnabled = $0.isEnabled
            }
        )
        XCTAssertTrue(ready)
        XCTAssertTrue(storedEnabled)
        XCTAssertTrue(controller.isOnDemandEnabled)
        XCTAssertEqual(controller.onDemandRules?.count, 1)
        XCTAssertEqual(calls, ["load", "save", "load"])
    }

    func testStaleEnabledRegistrationOnlyReloadsAndOtherErrorsAreNotRetried() async throws {
        XCTAssertTrue(Recovery.canRetry(NEVPNError(.configurationDisabled)))
        XCTAssertTrue(Recovery.canRetry(NEVPNError(.configurationStale)))
        XCTAssertFalse(Recovery.canRetry(NEVPNError(.configurationInvalid)))
        XCTAssertFalse(Recovery.canRetry(CancellationError()))
        let ready = try await Recovery.prepare(
            NETunnelProviderManager(), isCurrent: { true },
            load: { $0.isEnabled = true },
            save: { _ in XCTFail("Unexpected preference write") }
        )
        XCTAssertTrue(ready)
    }

    func testFailedSaveRestoresDisabledStateAndLaterRetryCanSucceed() async throws {
        let controller = NETunnelProviderManager()
        controller.isEnabled = false
        do {
            _ = try await Recovery.prepare(
                controller, isCurrent: { true }, load: { _ in },
                save: { _ in throw NEVPNError(.configurationReadWriteFailed) }
            )
            XCTFail("An unsuccessful save must not start a tunnel")
        } catch let error as NEVPNError {
            XCTAssertEqual(error.code, .configurationReadWriteFailed)
        }
        XCTAssertFalse(controller.isEnabled)
        let ready = try await Recovery.prepare(controller, isCurrent: { true }, load: { _ in }, save: { _ in })
        XCTAssertTrue(ready)
    }

    func testCannotStartIfStillDisabledAndDoesNotLoop() async throws {
        var saves = 0
        do {
            _ = try await Recovery.prepare(
                NETunnelProviderManager(), isCurrent: { true },
                load: { $0.isEnabled = false }, save: { _ in saves += 1 }
            )
            XCTFail("Still disabled")
        } catch let error as NEVPNError {
            XCTAssertEqual(error.code, .configurationDisabled)
        }
        XCTAssertEqual(saves, 1)
    }

    func testSupersededActivationCannotEnableOrStartTheOldRequest() async throws {
        var current = true
        let ready = try await Recovery.prepare(
            NETunnelProviderManager(), isCurrent: { current },
            load: { _ in current = false }, save: { _ in XCTFail("Obsolete request") }
        )
        XCTAssertFalse(ready)
    }
}
