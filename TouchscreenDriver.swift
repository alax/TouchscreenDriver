#!/usr/bin/env swift

import Foundation
import IOKit
import IOKit.hid
import CoreGraphics
import AppKit

// ============================================
// Configuration pour Corsair Xeneon Edge
// À AJUSTER après analyse des rapports HID
// ============================================
let TOUCHSCREEN_VENDOR_ID: Int = 0x27c0
let TOUCHSCREEN_PRODUCT_ID: Int = 0x0859

// Plages de coordonnées du touchscreen (calibrées via HIDAnalyzer)
var touchscreenMaxX: CGFloat = 16383
var touchscreenMaxY: CGFloat = 9599
var touchscreenMinX: CGFloat = 0
var touchscreenMinY: CGFloat = 0

// ============================================
// Configuration écran cible
// ============================================
var targetScreen: NSScreen?
var screenOffsetX: CGFloat = 0
var screenOffsetY: CGFloat = 0
var screenWidth: CGFloat = 2560
var screenHeight: CGFloat = 720

// ============================================
// État du toucher
// ============================================
var currentX: CGFloat = 0
var currentY: CGFloat = 0
var isTouching: Bool = false
var lastClickTime: Date = Date.distantPast
let debounceInterval: TimeInterval = 0.05 // 50ms debounce

// Fenêtre cible verrouillée au touch begin pour le mode backgroundClick.
struct TouchTarget {
    let pid: pid_t
    let windowID: CGWindowID
    let windowBounds: CGRect
}

// ============================================
// Machine à états du geste partagée par tous les modes
//
// Sur touch begin on diffère toute action et le hold timer décide :
//   • tap rapide       → left click au point de relâchement
//   • maintien long    → right click au point initial (fired par timer)
//   • tap + glissement → drag (left mouseDown au seuil, mouseUp à la levée)
// ============================================

struct Gesture {
    let beginPoint: CGPoint
    var dragActive: Bool = false
    var holdFired: Bool = false
    var lastDragPoint: CGPoint
    // Spécifique moveCursorAndClick : position à restaurer après le clic.
    var savedCursorPosition: CGPoint = .zero
    // Spécifique backgroundClick : fenêtre cible verrouillée au touch begin.
    var target: TouchTarget? = nil

    init(beginPoint: CGPoint) {
        self.beginPoint = beginPoint
        self.lastDragPoint = beginPoint
    }

    enum BgButton {
        case left, right
        var downType: NSEvent.EventType {
            switch self { case .left: return .leftMouseDown ; case .right: return .rightMouseDown }
        }
        var upType: NSEvent.EventType {
            switch self { case .left: return .leftMouseUp ; case .right: return .rightMouseUp }
        }
        var number: Int64 {
            switch self { case .left: return 0 ; case .right: return 1 }
        }
    }
}
var currentGesture: Gesture? = nil
var holdTimer: DispatchSourceTimer? = nil

let longPressDurationMs: Int = 500     // 500ms — seuil iOS/Android classique
let dragMoveThresholdPx: CGFloat = 4   // pixels écran — tout mouvement faible compte comme drag

// ============================================
// Mode de fonctionnement
// ============================================
enum ClickMode {
    case moveCursorAndClick  // Téléporte le curseur puis clique (visible).
    case clickInPlace        // Clique sans bouger le curseur via cghidEventTap (peu fiable).
    case backgroundClick     // Route per-pid via SLEventPostToPid/CGEventPostToPid — ne bouge JAMAIS le curseur.
}
var clickMode: ClickMode = .moveCursorAndClick

// ============================================
// Mode de capture HID
// ============================================
enum CaptureMode {
    case shared      // Écoute les événements sans les bloquer (peut causer des doubles clics)
    case exclusive   // Capture exclusive - bloque les événements système (recommandé)
}
var captureMode: CaptureMode = .exclusive

// ============================================
// Fonctions utilitaires
// ============================================

func convertToScreenCoordinates(rawX: Int, rawY: Int) -> CGPoint {
    // Normaliser les coordonnées brutes en 0.0 - 1.0
    let normalizedX = (CGFloat(rawX) - touchscreenMinX) / (touchscreenMaxX - touchscreenMinX)
    let normalizedY = (CGFloat(rawY) - touchscreenMinY) / (touchscreenMaxY - touchscreenMinY)
    
    // Convertir en coordonnées écran
    let screenX = screenOffsetX + (normalizedX * screenWidth)
    let screenY = screenOffsetY + (normalizedY * screenHeight)
    
    return CGPoint(x: screenX, y: screenY)
}

// ============================================
// Pont vers les SPIs privées de SkyLight.framework
// (chargées une seule fois via dlopen + dlsym — aucune
//  dépendance externe, le framework est déjà sur le Mac)
//
// Technique inspirée de l'écriture publique de trycua/cua :
// https://github.com/trycua/cua/blob/main/blog/inside-macos-window-internals.md
// ============================================

enum SkyLight {
    typealias PostToPidFn     = @convention(c) (pid_t, CGEvent) -> Void
    typealias SetIntFieldFn   = @convention(c) (CGEvent, UInt32, Int64) -> Void
    typealias SetWindowLocFn  = @convention(c) (CGEvent, CGPoint) -> Void
    typealias MainConnIDFn    = @convention(c) () -> UInt32
    typealias GetFrontProcessFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias PostEventRecordFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    typealias GetWindowOwnerFn  = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    typealias GetConnPSNFn      = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32

    static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        RTLD_LAZY
    )

    static func sym<T>(_ name: String, as _: T.Type) -> T? {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    static let postToPid:        PostToPidFn?       = { _ = handle; return sym("SLEventPostToPid", as: PostToPidFn.self) }()
    static let setIntField:      SetIntFieldFn?     = { _ = handle; return sym("SLEventSetIntegerValueField", as: SetIntFieldFn.self) }()
    static let setWindowLoc:     SetWindowLocFn?    = { _ = handle; return sym("CGEventSetWindowLocation", as: SetWindowLocFn.self) }()
    static let mainConnID:       MainConnIDFn?      = { _ = handle; return sym("CGSMainConnectionID", as: MainConnIDFn.self) }()
    static let getFrontProcess:  GetFrontProcessFn? = { _ = handle; return sym("_SLPSGetFrontProcess", as: GetFrontProcessFn.self) }()
    static let postEventRecord:  PostEventRecordFn? = { _ = handle; return sym("SLPSPostEventRecordTo", as: PostEventRecordFn.self) }()
    static let getWindowOwner:   GetWindowOwnerFn?  = { _ = handle; return sym("SLSGetWindowOwner", as: GetWindowOwnerFn.self) }()
    static let getConnPSN:       GetConnPSNFn?      = { _ = handle; return sym("SLSGetConnectionPSN", as: GetConnPSNFn.self) }()

    static func psn(forWindowID windowID: CGWindowID, into buffer: UnsafeMutableRawPointer) -> Bool {
        guard let mainConn = mainConnID, let owner = getWindowOwner, let toPSN = getConnPSN else {
            return false
        }
        var ownerCid: UInt32 = 0
        guard owner(mainConn(), UInt32(windowID), &ownerCid) == 0 else { return false }
        return toPSN(ownerCid, buffer) == 0
    }

    static var available: Bool {
        postToPid != nil && setIntField != nil && setWindowLoc != nil
    }
}

// ============================================
// Focus sans raise (recette yabai, portée minimaliste)
// Met l'app cible en état "AppKit-active" sans demander à
// WindowServer de remonter la fenêtre ni de suivre l'espace.
// Indispensable pour que Chrome/Electron accepte les clics
// synthétiques comme entrée utilisateur fiable.
// ============================================

func activateWithoutRaise(pid: pid_t, windowID: CGWindowID) -> Bool {
    guard let getFront = SkyLight.getFrontProcess,
          let postRecord = SkyLight.postEventRecord else { return false }

    var prevPSN = [UInt32](repeating: 0, count: 2)
    var tgtPSN  = [UInt32](repeating: 0, count: 2)

    let prevOK = prevPSN.withUnsafeMutableBytes { raw -> Bool in
        getFront(raw.baseAddress!) == 0
    }
    guard prevOK else { return false }

    let tgtOK = tgtPSN.withUnsafeMutableBytes { raw -> Bool in
        SkyLight.psn(forWindowID: windowID, into: raw.baseAddress!)
    }
    guard tgtOK else { return false }

    // Buffer 248 octets : opcode 0xF8/0x0D, windowID @ 0x3C, marqueur focus/defocus @ 0x8A.
    var buf = [UInt8](repeating: 0, count: 0xF8)
    buf[0x04] = 0xF8
    buf[0x08] = 0x0D
    let wid = UInt32(windowID)
    buf[0x3C] = UInt8(wid        & 0xFF)
    buf[0x3D] = UInt8((wid >> 8)  & 0xFF)
    buf[0x3E] = UInt8((wid >> 16) & 0xFF)
    buf[0x3F] = UInt8((wid >> 24) & 0xFF)

    buf[0x8A] = 0x02 // Defocus l'ancien front
    let defocusOK = prevPSN.withUnsafeBytes { psnRaw -> Bool in
        buf.withUnsafeBufferPointer { bp in
            postRecord(psnRaw.baseAddress!, bp.baseAddress!) == 0
        }
    }

    buf[0x8A] = 0x01 // Focus la cible
    let focusOK = tgtPSN.withUnsafeBytes { psnRaw -> Bool in
        buf.withUnsafeBufferPointer { bp in
            postRecord(psnRaw.baseAddress!, bp.baseAddress!) == 0
        }
    }

    return defocusOK && focusOK
}

// ============================================
// Recherche de la fenêtre sous un point écran
// ============================================

func windowAtPoint(_ point: CGPoint) -> TouchTarget? {
    guard let raw = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[String: Any]] else { return nil }

    let ownPid = getpid()
    for entry in raw {
        let layer = entry[kCGWindowLayer as String] as? Int ?? 0
        guard layer == 0 else { continue }
        guard let pidVal = entry[kCGWindowOwnerPID as String] as? Int else { continue }
        let pid = pid_t(pidVal)
        if pid == ownPid { continue }
        guard let id = entry[kCGWindowNumber as String] as? Int,
              let b  = entry[kCGWindowBounds as String] as? [String: CGFloat] else { continue }

        let bounds = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0,
                            width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard bounds.width > 1, bounds.height > 1 else { continue }

        if bounds.contains(point) {
            return TouchTarget(pid: pid, windowID: CGWindowID(id), windowBounds: bounds)
        }
    }
    return nil
}

// ============================================
// Helpers backgroundClick : construction + post d'événements per-pid
// ============================================

func bgWindowLocal(_ point: CGPoint, target: TouchTarget) -> CGPoint {
    CGPoint(x: point.x - target.windowBounds.origin.x,
            y: point.y - target.windowBounds.origin.y)
}

/// Construit un CGEvent souris via le pont NSEvent → CGEvent.
/// Chromium filtre les CGEvents bruts mais accepte les events bridgés depuis NSEvent.
func makeMouseEvent(type: NSEvent.EventType,
                    windowNumber: Int,
                    clickCount: Int) -> CGEvent? {
    guard let ns = NSEvent.mouseEvent(
        with: type,
        location: .zero,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        eventNumber: 0,
        clickCount: clickCount,
        pressure: 1.0
    ) else { return nil }
    return ns.cgEvent
}

/// Stampe les champs nécessaires pour qu'AppKit/Chromium acceptent l'événement.
func stampEvent(_ event: CGEvent,
                screenPoint: CGPoint,
                windowLocalPoint: CGPoint,
                windowID: CGWindowID,
                pid: pid_t,
                clickState: Int64 = 1,
                buttonNumber: Int64 = 0) {
    event.location = screenPoint
    event.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
    event.setIntegerValueField(.mouseEventSubtype, value: 3) // NSEventSubtypeMouseEvent
    event.setIntegerValueField(.mouseEventClickState, value: clickState)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                value: Int64(windowID))
    SkyLight.setWindowLoc?(event, windowLocalPoint)
    SkyLight.setIntField?(event, 40, Int64(pid)) // champ "pid" attendu par Chromium
}

/// Poste un event aux deux chemins per-pid : SkyLight (Chromium) + CGEvent.postToPid
/// (AppKit). Aucun des deux ne bouge le curseur réel.
func postToTarget(_ event: CGEvent, pid: pid_t) {
    event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    SkyLight.postToPid?(pid, event)
    event.postToPid(pid)
}

/// Étape "prep" : verrouille la cible, fait focus-without-raise + mouseMoved +
/// amorce off-screen pour ouvrir la porte d'activation utilisateur de Chromium.
/// NE poste PAS de mouseDown — c'est la machine à états qui décide quand cliquer.
func bgPrime(at point: CGPoint, gesture: inout Gesture) {
    guard let tgt = windowAtPoint(point) else {
        print("⚠️  Aucune fenêtre sous (\(Int(point.x)), \(Int(point.y))) — geste ignoré")
        return
    }
    gesture.target = tgt
    let localPt = bgWindowLocal(point, target: tgt)
    let winNum = Int(tgt.windowID)

    _ = activateWithoutRaise(pid: tgt.pid, windowID: tgt.windowID)
    usleep(50_000)

    if let move = makeMouseEvent(type: .mouseMoved, windowNumber: winNum, clickCount: 0) {
        stampEvent(move, screenPoint: point, windowLocalPoint: localPt,
                   windowID: tgt.windowID, pid: tgt.pid, clickState: 0)
        postToTarget(move, pid: tgt.pid)
    }
    usleep(15_000)

    let primerPt = CGPoint(x: -1, y: -1)
    if let pDown = makeMouseEvent(type: .leftMouseDown, windowNumber: winNum, clickCount: 1),
       let pUp   = makeMouseEvent(type: .leftMouseUp,   windowNumber: winNum, clickCount: 1) {
        stampEvent(pDown, screenPoint: primerPt, windowLocalPoint: primerPt,
                   windowID: tgt.windowID, pid: tgt.pid)
        stampEvent(pUp,   screenPoint: primerPt, windowLocalPoint: primerPt,
                   windowID: tgt.windowID, pid: tgt.pid)
        postToTarget(pDown, pid: tgt.pid)
        usleep(1_000)
        postToTarget(pUp, pid: tgt.pid)
    }
}

func bgPostClickPair(button: Gesture.BgButton, at point: CGPoint, gesture: Gesture) {
    guard let tgt = gesture.target else { return }
    let localPt = bgWindowLocal(point, target: tgt)
    let winNum = Int(tgt.windowID)

    guard let down = makeMouseEvent(type: button.downType, windowNumber: winNum, clickCount: 1),
          let up   = makeMouseEvent(type: button.upType,   windowNumber: winNum, clickCount: 1)
    else { return }

    stampEvent(down, screenPoint: point, windowLocalPoint: localPt,
               windowID: tgt.windowID, pid: tgt.pid, buttonNumber: button.number)
    stampEvent(up,   screenPoint: point, windowLocalPoint: localPt,
               windowID: tgt.windowID, pid: tgt.pid, buttonNumber: button.number)
    postToTarget(down, pid: tgt.pid)
    usleep(1_000)
    postToTarget(up, pid: tgt.pid)
}

func bgPostMouseDown(at point: CGPoint, gesture: Gesture) {
    guard let tgt = gesture.target else { return }
    let localPt = bgWindowLocal(point, target: tgt)
    let winNum = Int(tgt.windowID)
    if let down = makeMouseEvent(type: .leftMouseDown, windowNumber: winNum, clickCount: 1) {
        stampEvent(down, screenPoint: point, windowLocalPoint: localPt,
                   windowID: tgt.windowID, pid: tgt.pid)
        postToTarget(down, pid: tgt.pid)
    }
}

func bgPostMouseDragged(at point: CGPoint, gesture: Gesture) {
    guard let tgt = gesture.target else { return }
    let localPt = bgWindowLocal(point, target: tgt)
    let winNum = Int(tgt.windowID)
    if let drag = makeMouseEvent(type: .leftMouseDragged, windowNumber: winNum, clickCount: 1) {
        stampEvent(drag, screenPoint: point, windowLocalPoint: localPt,
                   windowID: tgt.windowID, pid: tgt.pid)
        postToTarget(drag, pid: tgt.pid)
    }
}

func bgPostMouseUp(at point: CGPoint, gesture: Gesture) {
    guard let tgt = gesture.target else { return }
    let localPt = bgWindowLocal(point, target: tgt)
    let winNum = Int(tgt.windowID)
    if let up = makeMouseEvent(type: .leftMouseUp, windowNumber: winNum, clickCount: 1) {
        stampEvent(up, screenPoint: point, windowLocalPoint: localPt,
                   windowID: tgt.windowID, pid: tgt.pid)
        postToTarget(up, pid: tgt.pid)
    }
}

// ============================================
// Helpers bas-niveau pour les actions de geste
// ============================================

/// Sauvegarde la position du curseur dans `gesture.savedCursorPosition`, cache le
/// curseur, le téléporte au point cible, et poste un mouseMoved pour notifier les
/// apps qui écoutent le flux d'événements (Moonlight, RDP/VNC, jeux en streaming).
func beginCursorWarp(to point: CGPoint, gesture: inout Gesture) {
    let nsPos = NSEvent.mouseLocation
    let mainH = NSScreen.screens[0].frame.height
    gesture.savedCursorPosition = CGPoint(x: nsPos.x, y: mainH - nsPos.y)

    CGDisplayHideCursor(CGMainDisplayID())
    CGWarpMouseCursorPosition(point)
    usleep(10_000)

    if let move = CGEvent(mouseEventSource: nil,
                          mouseType: .mouseMoved,
                          mouseCursorPosition: point,
                          mouseButton: .left) {
        move.post(tap: .cghidEventTap)
        usleep(10_000)
    }
}

/// Téléporte le curseur de retour à sa position originale et le réaffiche.
func endCursorWarp(gesture: Gesture) {
    usleep(10_000)
    CGWarpMouseCursorPosition(gesture.savedCursorPosition)
    CGDisplayShowCursor(CGMainDisplayID())
}

/// Poste un CGEvent souris simple via cghidEventTap.
func postMouseEvent(_ type: CGEventType, at point: CGPoint, button: CGMouseButton) {
    guard let event = CGEvent(mouseEventSource: nil,
                              mouseType: type,
                              mouseCursorPosition: point,
                              mouseButton: button) else { return }
    event.post(tap: .cghidEventTap)
}

// ============================================
// Actions de geste
// ============================================

func gestureBegin(at point: CGPoint, gesture: inout Gesture) {
    if clickMode == .backgroundClick {
        bgPrime(at: point, gesture: &gesture)
    }
    // moveCursorAndClick / clickInPlace : no-op, prep se fait au moment du clic.
}

func gestureTap(at point: CGPoint, gesture: inout Gesture) {
    let now = Date()
    guard now.timeIntervalSince(lastClickTime) > debounceInterval else { return }
    lastClickTime = now

    switch clickMode {
    case .moveCursorAndClick:
        beginCursorWarp(to: point, gesture: &gesture)
        postMouseEvent(.leftMouseDown, at: point, button: .left)
        usleep(20_000)
        postMouseEvent(.leftMouseUp, at: point, button: .left)
        endCursorWarp(gesture: gesture)
        print("🖱️  Tap → left click @ (\(Int(point.x)), \(Int(point.y)))")

    case .backgroundClick:
        guard let tgt = gesture.target else { return }
        bgPostClickPair(button: .left, at: point, gesture: gesture)
        print("🖱️  Tap → bg left @ (\(Int(point.x)), \(Int(point.y))) → pid=\(tgt.pid) wid=\(tgt.windowID)")

    case .clickInPlace:
        return
    }
}

func gestureLongPress(at point: CGPoint, gesture: inout Gesture) {
    switch clickMode {
    case .moveCursorAndClick:
        beginCursorWarp(to: point, gesture: &gesture)
        postMouseEvent(.rightMouseDown, at: point, button: .right)
        usleep(20_000)
        postMouseEvent(.rightMouseUp, at: point, button: .right)
        endCursorWarp(gesture: gesture)
        print("🖱️  Long-press → right click @ (\(Int(point.x)), \(Int(point.y)))")

    case .backgroundClick:
        guard let tgt = gesture.target else { return }
        bgPostClickPair(button: .right, at: point, gesture: gesture)
        print("🖱️  Long-press → bg right @ (\(Int(point.x)), \(Int(point.y))) → pid=\(tgt.pid) wid=\(tgt.windowID)")

    case .clickInPlace:
        return
    }
}

func gestureDragBegin(at point: CGPoint, gesture: inout Gesture) {
    switch clickMode {
    case .moveCursorAndClick:
        beginCursorWarp(to: point, gesture: &gesture)
        postMouseEvent(.leftMouseDown, at: point, button: .left)
        print("🖱️  Drag start @ (\(Int(point.x)), \(Int(point.y)))")

    case .backgroundClick:
        guard let tgt = gesture.target else { return }
        bgPostMouseDown(at: point, gesture: gesture)
        print("🖱️  Drag start → pid=\(tgt.pid) wid=\(tgt.windowID) @ (\(Int(point.x)), \(Int(point.y)))")

    case .clickInPlace:
        return
    }
}

func gestureDragMove(to point: CGPoint, gesture: inout Gesture) {
    switch clickMode {
    case .moveCursorAndClick:
        CGWarpMouseCursorPosition(point)
        postMouseEvent(.leftMouseDragged, at: point, button: .left)

    case .backgroundClick:
        bgPostMouseDragged(at: point, gesture: gesture)

    case .clickInPlace:
        return
    }
    gesture.lastDragPoint = point
}

func gestureDragEnd(at point: CGPoint, gesture: Gesture) {
    switch clickMode {
    case .moveCursorAndClick:
        postMouseEvent(.leftMouseUp, at: point, button: .left)
        endCursorWarp(gesture: gesture)
        print("🖱️  Drag end @ (\(Int(point.x)), \(Int(point.y)))")

    case .backgroundClick:
        bgPostMouseUp(at: point, gesture: gesture)
        if let tgt = gesture.target {
            print("🖱️  Drag end → pid=\(tgt.pid) wid=\(tgt.windowID) @ (\(Int(point.x)), \(Int(point.y)))")
        }

    case .clickInPlace:
        return
    }
}

// ============================================
// Hold timer & machine à états
// ============================================

func scheduleHoldTimer() {
    holdTimer?.cancel()
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now() + .milliseconds(longPressDurationMs))
    t.setEventHandler {
        guard var g = currentGesture, !g.dragActive, !g.holdFired else { return }
        g.holdFired = true
        gestureLongPress(at: g.beginPoint, gesture: &g)
        currentGesture = g
    }
    t.resume()
    holdTimer = t
}

func cancelHoldTimer() {
    holdTimer?.cancel()
    holdTimer = nil
}

func handleTouchTransition(wasTouching: Bool, isTouching: Bool, screenPoint: CGPoint) {
    switch (wasTouching, isTouching) {
    case (false, true):
        // Touch begin : on diffère toute action. Hold timer ou mouvement décident.
        var g = Gesture(beginPoint: screenPoint)
        gestureBegin(at: screenPoint, gesture: &g)
        currentGesture = g
        scheduleHoldTimer()

    case (true, true):
        // Touch move : franchit-on le seuil de drag ?
        guard var g = currentGesture else { return }
        if g.holdFired { return } // right click déjà émis

        if !g.dragActive {
            let dx = screenPoint.x - g.beginPoint.x
            let dy = screenPoint.y - g.beginPoint.y
            if (dx*dx + dy*dy) > (dragMoveThresholdPx * dragMoveThresholdPx) {
                cancelHoldTimer()
                g.dragActive = true
                gestureDragBegin(at: g.beginPoint, gesture: &g)
            }
        }

        if g.dragActive {
            gestureDragMove(to: screenPoint, gesture: &g)
        }
        currentGesture = g

    case (true, false):
        // Touch end : tap / fin de drag / hold déjà émis.
        cancelHoldTimer()
        guard var g = currentGesture else { return }
        currentGesture = nil

        if g.dragActive {
            gestureDragEnd(at: screenPoint, gesture: g)
        } else if !g.holdFired {
            gestureTap(at: screenPoint, gesture: &g)
        }

    default:
        break
    }
}

func injectClick(at point: CGPoint) {
    // Vérifier le debounce
    let now = Date()
    guard now.timeIntervalSince(lastClickTime) > debounceInterval else { return }
    lastClickTime = now

    // Sauvegarder la position actuelle du curseur
    let originalPosition = NSEvent.mouseLocation
    // Convertir de NSScreen (origine bas-gauche) vers CG (origine haut-gauche)
    let mainScreenHeight = NSScreen.screens[0].frame.height
    let originalCGPosition = CGPoint(x: originalPosition.x, y: mainScreenHeight - originalPosition.y)

    switch clickMode {
    case .moveCursorAndClick:
        // Cacher le curseur pour éviter le curseur fantôme
        CGDisplayHideCursor(CGMainDisplayID())

        // Téléporter le curseur
        CGWarpMouseCursorPosition(point)

        // Petit délai pour que le système enregistre la position
        usleep(10000) // 10ms

        // Poster un mouseMoved explicite : CGWarpMouseCursorPosition est une
        // API de positionnement, pas un CGEvent — elle déplace le curseur mais
        // ne génère AUCUN événement de mouvement. Les apps qui écoutent le
        // flux d'événements (Moonlight, jeux en streaming, RDP/VNC, anti-cheat)
        // ratent donc complètement le déplacement. On poste un mouseMoved
        // CGEvent via cghidEventTap pour qu'elles voient le curseur arriver.
        if let moveEvent = CGEvent(mouseEventSource: nil,
                                    mouseType: .mouseMoved,
                                    mouseCursorPosition: point,
                                    mouseButton: .left) {
            moveEvent.post(tap: .cghidEventTap)
            usleep(10000) // 10ms pour que l'app traite le mouvement avant le clic
        }

    case .clickInPlace:
        break // Ne pas bouger le curseur

    case .backgroundClick:
        // La callback HID route .backgroundClick via la machine à états avant
        // d'appeler injectClick. Présent uniquement pour satisfaire l'exhaustivité.
        return
    }

    // Créer et poster les événements souris
    guard let mouseDown = CGEvent(mouseEventSource: nil,
                                   mouseType: .leftMouseDown,
                                   mouseCursorPosition: point,
                                   mouseButton: .left) else {
        print("❌ Erreur création événement mouseDown")
        return
    }

    guard let mouseUp = CGEvent(mouseEventSource: nil,
                                 mouseType: .leftMouseUp,
                                 mouseCursorPosition: point,
                                 mouseButton: .left) else {
        print("❌ Erreur création événement mouseUp")
        return
    }

    // Poster les événements
    mouseDown.post(tap: .cghidEventTap)
    usleep(20000) // 20ms entre down et up
    mouseUp.post(tap: .cghidEventTap)

    // Restaurer la position originale du curseur
    if clickMode == .moveCursorAndClick {
        usleep(10000) // 10ms avant de restaurer
        CGWarpMouseCursorPosition(originalCGPosition)

        // Réafficher le curseur
        CGDisplayShowCursor(CGMainDisplayID())
    }

    print("🖱️  Clic injecté à (\(Int(point.x)), \(Int(point.y)))")
}

func injectDrag(to point: CGPoint) {
    guard let dragEvent = CGEvent(mouseEventSource: nil,
                                   mouseType: .leftMouseDragged,
                                   mouseCursorPosition: point,
                                   mouseButton: .left) else {
        return
    }
    
    if clickMode == .moveCursorAndClick {
        CGWarpMouseCursorPosition(point)
    }
    
    dragEvent.post(tap: .cghidEventTap)
}

// ============================================
// Callback HID
// ============================================

func hidInputCallback(context: UnsafeMutableRawPointer?,
                      result: IOReturn,
                      sender: UnsafeMutableRawPointer?,
                      value: IOHIDValue) {

    // Toujours mettre à jour la géométrie de l'écran (NSScreen peut changer à tout moment)
    updateScreenFromCurrentList()

    let element = IOHIDValueGetElement(value)
    let usagePage = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)
    
    // Mettre à jour les coordonnées
    if usagePage == 0x01 { // Generic Desktop
        switch usage {
        case 0x30: // X
            currentX = CGFloat(intValue)
        case 0x31: // Y
            currentY = CGFloat(intValue)
        default:
            break
        }
    }
    
    // Détecter le toucher (Tip Switch OU Button 1)
    // Le Xeneon Edge utilise Button 1 (usagePage 0x09, usage 0x01) au lieu de Tip Switch.
    // IMPORTANT : le touchscreen n'émet Button 1 QUE sur transition (touch begin = 1,
    // touch end = 0). Pendant un maintien, on reçoit uniquement des updates X/Y. Pour
    // détecter les mouvements/drag il faut donc aussi dispatcher sur les coord updates.
    let isTouchButton = (usagePage == 0x0D && usage == 0x42) || (usagePage == 0x09 && usage == 0x01)
    let isCoordUpdate = (usagePage == 0x01 && (usage == 0x30 || usage == 0x31))

    let screenPoint = convertToScreenCoordinates(rawX: Int(currentX), rawY: Int(currentY))

    if isTouchButton {
        let wasTouching = isTouching
        isTouching = intValue != 0

        if clickMode == .clickInPlace {
            // Comportement historique non-modifié pour ce mode.
            switch (wasTouching, isTouching) {
            case (false, true): injectClick(at: screenPoint)
            default: break
            }
        } else {
            handleTouchTransition(wasTouching: wasTouching,
                                   isTouching: isTouching,
                                   screenPoint: screenPoint)
        }
    } else if isCoordUpdate && isTouching {
        // Update X ou Y pendant un maintien = mouvement. Une vraie "frame" HID arrive en
        // deux callbacks (X puis Y), donc on dispatch potentiellement deux fois par frame
        // physique — inoffensif : la machine à états gère le drag idempotemment.
        if clickMode == .clickInPlace {
            injectDrag(to: screenPoint)
        } else {
            handleTouchTransition(wasTouching: true,
                                   isTouching: true,
                                   screenPoint: screenPoint)
        }
    }
}

// ============================================
// Configuration de l'écran
// ============================================

func setupScreen() {
    // Trouver l'écran Corsair Xeneon Edge
    // Par défaut on prend l'écran principal, mais tu peux ajuster
    
    let screens = NSScreen.screens
    print("📺 Écrans détectés:")
    
    for (index, screen) in screens.enumerated() {
        let frame = screen.frame
        let name = screen.localizedName
        print("   [\(index)] \(name): \(Int(frame.width))x\(Int(frame.height)) @ (\(Int(frame.origin.x)), \(Int(frame.origin.y)))")
    }
    
    // Chercher l'écran Corsair (ou prendre le principal)
    // Tu peux ajuster cette logique selon ta configuration
    if let xeneonScreen = screens.first(where: { $0.localizedName.contains("XENEON") || $0.localizedName.contains("Corsair") }) {
        targetScreen = xeneonScreen
        print("✅ Écran Xeneon Edge trouvé!")
    } else if screens.count > 1 {
        // Prendre le deuxième écran (souvent l'externe)
        targetScreen = screens[1]
        print("⚠️  Xeneon non identifié par nom, utilisation de l'écran secondaire")
    } else {
        targetScreen = NSScreen.main
        print("⚠️  Un seul écran détecté, utilisation de l'écran principal")
    }
    
    updateScreenGeometry()
}

var xeneonDisplayID: CGDirectDisplayID = 0

func findXeneonDisplayID() {
    // L'ID CGDirectDisplay du targetScreen identifié dans setupScreen() est
    // stocké dans son deviceDescription sous la clé "NSScreenNumber". C'est
    // la source autoritative — bien plus fiable que de prendre "le premier
    // display non-principal", qui se trompe dès qu'il y a 3+ écrans.
    if let screen = targetScreen,
       let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        xeneonDisplayID = CGDirectDisplayID(num.uint32Value)
        print("🆔 Xeneon display ID: \(xeneonDisplayID)")
        return
    }

    // Fallback : premier display non-principal (l'ancienne heuristique).
    var displayCount: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &displayCount)

    var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetActiveDisplayList(displayCount, &displays, &displayCount)

    for display in displays {
        if display != CGMainDisplayID() {
            xeneonDisplayID = display
            print("⚠️  Xeneon display ID (fallback non-main): \(xeneonDisplayID)")
            break
        }
    }
}

func updateScreenFromCurrentList() {
    guard xeneonDisplayID != 0 else { return }

    // Utiliser CGDisplayBounds qui se met à jour en temps réel (contrairement à NSScreen.screens)
    let bounds = CGDisplayBounds(xeneonDisplayID)

    // CGDisplayBounds utilise le système de coordonnées avec origine en haut à gauche
    screenOffsetX = bounds.origin.x
    screenOffsetY = bounds.origin.y
    screenWidth = bounds.width
    screenHeight = bounds.height
}

func updateScreenGeometry() {
    if let screen = targetScreen {
        let frame = screen.frame
        let scaleFactor = screen.backingScaleFactor

        // NSScreen utilise l'origine en bas à gauche, mais CGEvent utilise l'origine en haut à gauche
        // On doit convertir les coordonnées Y
        let mainScreenHeight = NSScreen.screens[0].frame.height

        screenOffsetX = frame.origin.x
        // Convertir Y: cgY = mainHeight - nsY - screenHeight
        screenOffsetY = mainScreenHeight - frame.origin.y - frame.height

        // CGEvent utilise les coordonnées en points logiques
        // frame.size donne déjà la taille logique, c'est ce qu'on veut
        screenWidth = frame.width
        screenHeight = frame.height

        print("📐 Écran cible: \(Int(screenWidth))x\(Int(screenHeight)) points")
        print("   Backing scale factor: \(scaleFactor)x (HiDPI: \(scaleFactor > 1 ? "oui" : "non"))")
        print("   NSScreen origin: (\(Int(frame.origin.x)), \(Int(frame.origin.y)))")
        print("   CGEvent origin:  (\(Int(screenOffsetX)), \(Int(screenOffsetY)))")
    }
}

// ============================================
// Observer pour les changements d'écran
// ============================================

// Sauvegarde de la dernière géométrie connue pour détecter les changements
var lastKnownScreenOriginX: CGFloat = 0
var lastKnownScreenOriginY: CGFloat = 0
var lastKnownScreenWidth: CGFloat = 0
var lastKnownScreenHeight: CGFloat = 0

class ScreenChangeObserver {
    var timer: DispatchSourceTimer?

    init() {
        // Observer les changements de configuration d'écran (connexion/déconnexion)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            print("\n🔄 Configuration d'écran modifiée! Mise à jour...")
            setupScreen()
            saveCurrentGeometry()
        }

        // Timer GCD pour vérifier les changements de position
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer?.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer?.setEventHandler {
            checkForGeometryChanges()
        }
        timer?.resume()
    }
}

func saveCurrentGeometry() {
    if let screen = targetScreen {
        lastKnownScreenOriginX = screen.frame.origin.x
        lastKnownScreenOriginY = screen.frame.origin.y
        lastKnownScreenWidth = screen.frame.width
        lastKnownScreenHeight = screen.frame.height
    }
}

func checkForGeometryChanges() {
    // Chercher l'écran Xeneon dans la liste actuelle (qui est mise à jour par le système)
    guard let currentXeneon = NSScreen.screens.first(where: {
        $0.localizedName.contains("XENEON") || $0.localizedName.contains("Corsair")
    }) ?? (NSScreen.screens.count > 1 ? NSScreen.screens[1] : nil) else {
        return
    }

    let frame = currentXeneon.frame
    if frame.origin.x != lastKnownScreenOriginX ||
       frame.origin.y != lastKnownScreenOriginY ||
       frame.width != lastKnownScreenWidth ||
       frame.height != lastKnownScreenHeight {

        print("\n🔄 Changement de disposition détecté!")
        print("   Avant: (\(Int(lastKnownScreenOriginX)), \(Int(lastKnownScreenOriginY))) \(Int(lastKnownScreenWidth))x\(Int(lastKnownScreenHeight))")
        print("   Après: (\(Int(frame.origin.x)), \(Int(frame.origin.y))) \(Int(frame.width))x\(Int(frame.height))")

        // Mettre à jour la référence à l'écran
        targetScreen = currentXeneon
        updateScreenGeometry()
        saveCurrentGeometry()
    }
}

var screenObserver: ScreenChangeObserver?

// ============================================
// Vérification des permissions
// ============================================

func checkAccessibilityPermission() -> Bool {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

// ============================================
// Programme principal
// ============================================

func main() {
    print("""
    ╔════════════════════════════════════════════════════════════╗
    ║   Touchscreen Driver - Corsair Xeneon Edge      v1.3.0     ║
    ║   Convertit les touches en clics absolus                   ║
    ╚════════════════════════════════════════════════════════════╝

    """)
    
    // Vérifier les permissions Accessibilité
    print("🔐 Vérification des permissions Accessibilité...")
    if !checkAccessibilityPermission() {
        print("""
        
        ⚠️  PERMISSION REQUISE
        
        Pour injecter des clics, cette app doit être ajoutée à:
        Préférences Système → Confidentialité → Accessibilité
        
        Une fenêtre de demande devrait s'être ouverte.
        Après avoir accordé la permission, relance le programme.
        
        """)
        exit(1)
    }
    print("✅ Permission Accessibilité accordée")
    
    // Configurer l'écran cible
    setupScreen()
    findXeneonDisplayID()
    saveCurrentGeometry()

    // Initialiser l'observer pour les changements d'écran
    screenObserver = ScreenChangeObserver()

    let modeLabel: String
    switch clickMode {
    case .moveCursorAndClick: modeLabel = "Déplacer curseur + clic"
    case .clickInPlace:       modeLabel = "Clic sur place (cghidEventTap)"
    case .backgroundClick:    modeLabel = "Background (per-pid, ne bouge JAMAIS le curseur)"
    }

    if clickMode == .backgroundClick {
        if SkyLight.available {
            print("🛰️  SkyLight SPIs résolues — chemin per-pid prêt")
        } else {
            print("⚠️  SkyLight.framework introuvable — backgroundClick ne peut pas démarrer")
        }
    }

    print("""

    📊 Configuration actuelle:
       Touchscreen: X=[0, \(Int(touchscreenMaxX))], Y=[0, \(Int(touchscreenMaxY))]
       Mode clic: \(modeLabel)
       Mode capture: \(captureMode == .exclusive ? "EXCLUSIF (bloque événements système)" : "PARTAGÉ (peut causer des doubles clics)")
    
    ⚠️  Si les clics ne sont pas à la bonne position, ajuste les valeurs
       touchscreenMaxX/Y dans le code source après avoir utilisé HIDAnalyzer.
    
    """)
    
    // Créer le HID Manager
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    
    // Filtrer pour notre écran tactile
    let deviceMatch: [String: Any] = [
        kIOHIDVendorIDKey as String: TOUCHSCREEN_VENDOR_ID,
        kIOHIDProductIDKey as String: TOUCHSCREEN_PRODUCT_ID
    ]
    
    IOHIDManagerSetDeviceMatching(manager, deviceMatch as CFDictionary)
    
    // Ouvrir le manager avec le mode approprié
    // kIOHIDOptionsTypeSeizeDevice = 0x01 - prend le contrôle exclusif du périphérique
    let openOptions: IOOptionBits
    if captureMode == .exclusive {
        openOptions = IOOptionBits(kIOHIDOptionsTypeSeizeDevice)
        print("🔒 Ouverture en mode EXCLUSIF (seize device)...")
    } else {
        openOptions = IOOptionBits(kIOHIDOptionsTypeNone)
        print("🔓 Ouverture en mode PARTAGÉ...")
    }
    
    let openResult = IOHIDManagerOpen(manager, openOptions)
    if openResult != kIOReturnSuccess {
        print("❌ Erreur: Impossible d'ouvrir IOHIDManager (code: \(openResult))")
        if captureMode == .exclusive {
            print("""
            
            💡 Le mode exclusif peut échouer si:
               - Un autre programme utilise déjà le périphérique
               - Les permissions sont insuffisantes
               
            Tu peux essayer le mode PARTAGÉ en changeant:
               var captureMode: CaptureMode = .shared
               
            """)
        }
        exit(1)
    }
    
    // Vérifier le périphérique
    guard let deviceSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !deviceSet.isEmpty else {
        print("❌ Erreur: Écran tactile non trouvé!")
        exit(1)
    }
    
    print("✅ Écran tactile connecté!")
    
    // Enregistrer le callback
    IOHIDManagerRegisterInputValueCallback(manager, hidInputCallback, nil)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    
    print("""
    
    🎯 Driver actif! Touche l'écran pour cliquer.
       (Ctrl+C pour quitter)
    
    """)
    
    // Lancer le RunLoop
    CFRunLoopRun()
}

// Désactiver le buffering pour voir la sortie en temps réel
setbuf(stdout, nil)

// Point d'entrée
main()
