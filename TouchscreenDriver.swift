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

// ============================================
// Machine à états du geste (mode moveCursorAndClick)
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
    var savedCursorPosition: CGPoint = .zero

    init(beginPoint: CGPoint) {
        self.beginPoint = beginPoint
        self.lastDragPoint = beginPoint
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
    case moveCursorAndClick  // Téléporte le curseur puis clique
    case clickInPlace        // Clique sans bouger le curseur (peut ne pas marcher avec toutes les apps)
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
    // No-op pour moveCursorAndClick : la préparation se fait au moment du clic.
}

func gestureTap(at point: CGPoint, gesture: inout Gesture) {
    let now = Date()
    guard now.timeIntervalSince(lastClickTime) > debounceInterval else { return }
    lastClickTime = now

    beginCursorWarp(to: point, gesture: &gesture)
    postMouseEvent(.leftMouseDown, at: point, button: .left)
    usleep(20_000)
    postMouseEvent(.leftMouseUp, at: point, button: .left)
    endCursorWarp(gesture: gesture)

    print("🖱️  Tap → left click @ (\(Int(point.x)), \(Int(point.y)))")
}

func gestureLongPress(at point: CGPoint, gesture: inout Gesture) {
    beginCursorWarp(to: point, gesture: &gesture)
    postMouseEvent(.rightMouseDown, at: point, button: .right)
    usleep(20_000)
    postMouseEvent(.rightMouseUp, at: point, button: .right)
    endCursorWarp(gesture: gesture)

    print("🖱️  Long-press → right click @ (\(Int(point.x)), \(Int(point.y)))")
}

func gestureDragBegin(at point: CGPoint, gesture: inout Gesture) {
    beginCursorWarp(to: point, gesture: &gesture)
    postMouseEvent(.leftMouseDown, at: point, button: .left)
    print("🖱️  Drag start @ (\(Int(point.x)), \(Int(point.y)))")
}

func gestureDragMove(to point: CGPoint, gesture: inout Gesture) {
    CGWarpMouseCursorPosition(point)
    postMouseEvent(.leftMouseDragged, at: point, button: .left)
    gesture.lastDragPoint = point
}

func gestureDragEnd(at point: CGPoint, gesture: Gesture) {
    postMouseEvent(.leftMouseUp, at: point, button: .left)
    endCursorWarp(gesture: gesture)
    print("🖱️  Drag end @ (\(Int(point.x)), \(Int(point.y)))")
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
    
    print("""
    
    📊 Configuration actuelle:
       Touchscreen: X=[0, \(Int(touchscreenMaxX))], Y=[0, \(Int(touchscreenMaxY))]
       Mode clic: \(clickMode == .moveCursorAndClick ? "Déplacer curseur + clic" : "Clic sans déplacer")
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
