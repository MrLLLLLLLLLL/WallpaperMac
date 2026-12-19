import Foundation
import WallpaperMacCore

func testScenePermissionSnapshotDerivesVerificationStates() throws {
    func state(_ trusted: Bool, _ waiting: Bool = false, active: Bool = true, tap: Bool = false) -> ScenePermissionState {
        ScenePermissionSnapshot(trusted: trusted, waiting: waiting, hasActiveScene: active, eventTapRunning: tap).state
    }
    try expect(state(false), equals: .unauthorized, "untrusted without prompt is unauthorized")
    try expect(state(false, active: false), equals: .unauthorized, "no active scene is not a pending request")
    try expect(state(false).title.contains("可选"), "basic interaction does not require Accessibility")
    try expect(state(false).detail.contains("无需授权"), "describe the permission-free pointer path")
    try expect(state(false, true), equals: .awaitingAuthorization, "untrusted while prompt is open awaits authorization")
    try expect(state(true, active: false), equals: .authorizedIdle, "trusted without active scene is idle")
    try expect(state(true, active: true, tap: false), equals: .eventTapUnavailable, "trusted active scene without tap surfaces tap failure")
    try expect(state(true, tap: false).detail.contains("基础鼠标监听"), "tap failure falls back to basic input")
    try expect(state(true, true, tap: true), equals: .authorizedActive, "manual grants supersede the waiting state")
    try expect(state(true, active: true, tap: true), equals: .authorizedActive, "trusted active scene with tap is fully active")
    try expect(ScenePermissionState.unauthorized.needsAuthorizationAction, equals: true, "unauthorized state offers manual authorization")
    try expect(ScenePermissionState.authorizedActive.needsAuthorizationAction, equals: false, "active state does not ask for re-authorization")
}
