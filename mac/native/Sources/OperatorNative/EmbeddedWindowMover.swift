// Adapted from Rectangle AccessibilityElement.setFrame and EnhancedUI.disableEnable.
// Copyright (c) 2019-2026 Ryan Hanson; based on Spectacle, Copyright (c) 2017 Eric Czarny.
// MIT license: ThirdPartyNotices/Rectangle-LICENSE.txt.
import AppKit
import ApplicationServices

/// Rectangle's non-animated size -> position -> size sequence, bound to one AX window.
/// Operator adds per-write cancellation/context guards and always restores Enhanced UI.
func embeddedFrameAdjustment(allowed: () -> Bool, move: () -> AXError, resize: () -> AXError,
                             readEnhancedUI: () -> Bool?, writeEnhancedUI: (Bool) -> AXError,
                             assistiveTechnology: Bool) -> (moved: AXError, resized: AXError) {
    guard allowed() else { return (.cannotComplete, .cannotComplete) }
    let restore = !assistiveTechnology && readEnhancedUI() == true && writeEnhancedUI(false) == .success
    defer { if restore { _ = writeEnhancedUI(true) } }
    guard allowed() else { return (.cannotComplete, .cannotComplete) }
    _ = resize()
    guard allowed() else { return (.cannotComplete, .cannotComplete) }
    let moved = move()
    guard allowed() else { return (moved, .cannotComplete) }
    let resized = resize()
    guard allowed() else { return (moved, resized) }
    // Reapply the anchor if the app shifted its origin while resizing.
    return (move(), resized)
}

func embeddedWindowPlacement(application: AXUIElement, window: AXUIElement, frame: CGRect,
                             allowed: () -> Bool) -> (moved: AXError, resized: AXError) {
    var position=frame.origin, size=frame.size
    guard let p=AXValueCreate(.cgPoint,&position),let s=AXValueCreate(.cgSize,&size) else {return (.failure,.failure)}
    return embeddedFrameAdjustment(allowed:allowed,
        move:{AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,p)},
        resize:{AXUIElementSetAttributeValue(window,kAXSizeAttribute as CFString,s)},
        readEnhancedUI:{var v:CFTypeRef?; guard AXUIElementCopyAttributeValue(application,"AXEnhancedUserInterface" as CFString,&v) == .success else {return nil};return v as? Bool},
        writeEnhancedUI:{AXUIElementSetAttributeValue(application,"AXEnhancedUserInterface" as CFString,$0 ? kCFBooleanTrue : kCFBooleanFalse)},
        assistiveTechnology:NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled)
}
