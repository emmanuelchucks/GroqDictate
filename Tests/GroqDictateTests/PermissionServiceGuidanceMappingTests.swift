import XCTest
@testable import GroqDictate

final class PermissionServiceGuidanceMappingTests: XCTestCase {
    func testGuidanceActions_returnsEmptyWhenPermissionsAreSufficient() {
        let snapshot = PermissionService.Snapshot(
            microphone: .authorized,
            accessibility: .trusted,
            listenEvent: .granted,
            postEvent: .granted
        )

        XCTAssertEqual(PermissionService.guidanceActions(for: snapshot), [])
    }

    func testGuidanceActions_returnsAccessibilityDeniedWhenNotTrusted() {
        let snapshot = PermissionService.Snapshot(
            microphone: .authorized,
            accessibility: .notTrusted,
            listenEvent: .granted,
            postEvent: .granted
        )

        XCTAssertEqual(PermissionService.guidanceActions(for: snapshot), [.accessibilityDenied])
    }

    func testGuidanceActions_returnsInputMonitoringDeniedWhenListenEventDenied() {
        let snapshot = PermissionService.Snapshot(
            microphone: .authorized,
            accessibility: .trusted,
            listenEvent: .denied,
            postEvent: .granted
        )

        XCTAssertEqual(PermissionService.guidanceActions(for: snapshot), [.inputMonitoringDenied])
    }

    func testGuidanceActions_returnsBothActionsInStableOrder() {
        let snapshot = PermissionService.Snapshot(
            microphone: .denied,
            accessibility: .notTrusted,
            listenEvent: .denied,
            postEvent: .denied
        )

        XCTAssertEqual(
            PermissionService.guidanceActions(for: snapshot),
            [.accessibilityDenied, .inputMonitoringDenied]
        )
    }
}
