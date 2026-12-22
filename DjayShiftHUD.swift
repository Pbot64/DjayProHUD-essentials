import Cocoa
import CoreMIDI

// Patched 2026-12-21 (Nemo, after live MIDISniff capture):
//  1. Pill clicks/double-clicks no longer flip Deck or Shift locally — state changes
//     only from real MIDI or the menu's explicit Flip (Resync) items.
//  2. Dragging the pill no longer silently disables Snap; detach is menu-only.
//  3. djay's all-zero IAC init burst (CC 101-104 = 0 at launch) re-anchors the HUD
//     to Deck 1 / Shift Off via onDjayInit.
//  4. Snap tracking timer raised to ~120 FPS to match a 120 Hz display.
//  5. Deck colors sampled from PB's reference screenshot: Deck 1 = cool blue
//     #3090F0, Deck 2 = warm red #E04060. Pill text vertically centered via
//     VerticallyCenteredTextFieldCell; Shift font pinned identical in both states.

final class MIDIMonitor {
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var synthOut = MIDIEndpointRef()
    private var iacSources = Set<MIDIEndpointRef>()
    private var mpkSources = Set<MIDIEndpointRef>()

    // Track IAC ground truth SEPARATELY for Deck vs Shift
    // (djay Pro scopes modifier1 per-controller, so IAC may carry Deck while MPK carries Shift)
    private var hasReceivedIACDeck = false
    private var hasReceivedIACShift = false
    private var connectedSummary = "Connecting..."

    // djay init-burst detection: CC 101-104 all at value 0 inside a short window
    private var iacZeroSeen = Set<UInt8>()
    private var iacZeroWindowStart: Date?

    // Thread-safe flag for Shift-gated virtual synth forwarding
    private let stateLock = NSLock()
    private var _shiftActive = false
    var shiftActive: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _shiftActive }
        set {
            stateLock.lock()
            let wasOn = _shiftActive
            _shiftActive = newValue
            stateLock.unlock()
            if wasOn && !newValue {
                sendAllNotesOff()
            }
        }
    }

    // Ground truth from djay Pro via IAC Driver
    var onShiftState: ((Bool) -> Void)?
    var onDeckState: ((Int) -> Void)?

    // Fired when djay Pro (re)launches and re-sends its all-zero IAC init burst
    var onDjayInit: (() -> Void)?

    // Direct hardware fallback from MPK mini IV
    var onShiftToggle: (() -> Void)?
    var onDeckToggle: (() -> Void)?

    var onConnectionChange: ((String) -> Void)?

    func start() {
        let notifyProc: MIDINotifyProc = { message, refCon in
            guard let refCon = refCon else { return }
            let monitor = Unmanaged<MIDIMonitor>.fromOpaque(refCon).takeUnretainedValue()
            if message.pointee.messageID == .msgSetupChanged ||
               message.pointee.messageID == .msgObjectAdded ||
               message.pointee.messageID == .msgObjectRemoved {
                DispatchQueue.main.async { monitor.reconnectSources() }
            }
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        MIDIClientCreate("DjayShiftHUD" as CFString, notifyProc, selfPtr, &client)
        MIDISourceCreate(client, "DjayShiftHUD Synth Out" as CFString, &synthOut)

        let readProc: MIDIReadProc = { packetListPtr, readProcRefCon, srcConnRefCon in
            guard let refCon = readProcRefCon else { return }
            let monitor = Unmanaged<MIDIMonitor>.fromOpaque(refCon).takeUnretainedValue()
            let isIAC = (srcConnRefCon != nil)
            monitor.handlePacketList(packetListPtr, isIAC: isIAC)
        }

        MIDIInputPortCreate(client, "DjayShiftHUD Input" as CFString, readProc, selfPtr, &inPort)
        reconnectSources()
    }

    func reconnectSources() {
        for src in iacSources.union(mpkSources) {
            MIDIPortDisconnectSource(inPort, src)
        }
        iacSources.removeAll()
        mpkSources.removeAll()

        let count = MIDIGetNumberOfSources()
        var names: [String] = []

        for i in 0..<count {
            let src = MIDIGetSource(i)
            var nameRef: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &nameRef)
            let name = (nameRef?.takeRetainedValue() as String?) ?? ""

            if name.localizedCaseInsensitiveContains("IAC") || name.localizedCaseInsensitiveContains("Bus 1") {
                MIDIPortConnectSource(inPort, src, UnsafeMutableRawPointer(bitPattern: 1))
                iacSources.insert(src)
                names.append(name)
            } else if name.localizedCaseInsensitiveContains("MPK mini IV") &&
                      name.localizedCaseInsensitiveContains("MIDI") {
                MIDIPortConnectSource(inPort, src, nil)
                mpkSources.insert(src)
                names.append(name)
            }
        }

        if iacSources.isEmpty {
            hasReceivedIACDeck = false
            hasReceivedIACShift = false
        }

        connectedSummary = names.isEmpty ? "Waiting for MIDI..." : names.joined(separator: " + ")
        publishStatus()
    }

    func resetIACLatch() {
        hasReceivedIACDeck = false
        hasReceivedIACShift = false
        publishStatus()
    }

    private func publishStatus() {
        let deckTag = hasReceivedIACDeck ? "IAC" : "MPK"
        let shiftTag = hasReceivedIACShift ? "IAC" : "MPK"
        let line = "Deck:\(deckTag) · Shift:\(shiftTag) (\(connectedSummary))"
        DispatchQueue.main.async {
            self.onConnectionChange?(line)
        }
    }

    private func sendToSynthOut(_ msg: [UInt8]) {
        guard synthOut != 0, !msg.isEmpty, msg.count <= 256 else { return }
        var packetList = MIDIPacketList()
        let packet = MIDIPacketListInit(&packetList)
        msg.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = MIDIPacketListAdd(&packetList, MemoryLayout<MIDIPacketList>.size, packet, 0, msg.count, base)
        }
        MIDIReceived(synthOut, &packetList)
    }

    private func sendAllNotesOff() {
        sendToSynthOut([0xB0, 123, 0])
        sendToSynthOut([0xB0, 64, 0])
    }

    // djay Pro sends CC 101-104 all at value 0 when it launches (verified by live
    // capture 2026-12-21: two identical all-zero bursts at startup, then silence on
    // Bus 1 during use). A full all-zero set inside a short window therefore means
    // "djay (re)started" — the HUD re-anchors to djay's launch state (Deck 1,
    // Shift off) instead of carrying stale state across the restart.
    private func noteIACZero(_ cc: UInt8) {
        let now = Date()
        if let start = iacZeroWindowStart, now.timeIntervalSince(start) > 2.0 {
            iacZeroSeen.removeAll()
            iacZeroWindowStart = now
        } else if iacZeroWindowStart == nil {
            iacZeroWindowStart = now
        }
        iacZeroSeen.insert(cc)
        if iacZeroSeen == [101, 102, 103, 104] {
            iacZeroSeen.removeAll()
            iacZeroWindowStart = nil
            DispatchQueue.main.async { self.onDjayInit?() }
        }
    }

    private func handlePacketList(_ packetListPtr: UnsafePointer<MIDIPacketList>, isIAC: Bool) {
        let numPackets = Int(packetListPtr.pointee.numPackets)
        guard numPackets > 0 else { return }
        let pktOffset = MemoryLayout<MIDIPacketList>.offset(of: \.packet)!
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \.data)!
        var packetPtr = UnsafeRawPointer(packetListPtr).advanced(by: pktOffset).assumingMemoryBound(to: MIDIPacket.self)
        for _ in 0..<numPackets {
            let length = Int(packetPtr.pointee.length)
            if length > 0 {
                let dataPtr = UnsafeRawPointer(packetPtr).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
                let bytes = Array(UnsafeBufferPointer(start: dataPtr, count: length))
                parseMIDIBytes(bytes, isIAC: isIAC)
            }
            packetPtr = UnsafePointer(MIDIPacketNext(packetPtr))
        }
    }

    private func parseMIDIBytes(_ bytes: [UInt8], isIAC: Bool) {
        var i = 0
        while i < bytes.count {
            let status = bytes[i]
            if status >= 0xF8 { i += 1; continue }
            if status == 0xF0 {
                i += 1
                while i < bytes.count && bytes[i] != 0xF7 { i += 1 }
                if i < bytes.count { i += 1 }
                continue
            }
            if status < 0x80 { i += 1; continue }

            let type = status & 0xF0
            let msgLen: Int
            switch status {
            case 0xF1, 0xF3: msgLen = 2
            case 0xF2: msgLen = 3
            case 0xF4...0xF7: msgLen = 1
            default: msgLen = (type == 0xC0 || type == 0xD0) ? 2 : 3
            }

            guard i + msgLen <= bytes.count else { break }
            let channel = status & 0x0F

            // Forward Channel 1 musical keyboard messages to "DjayShiftHUD Synth Out" ONLY when Shift is ON
            if !isIAC && channel == 0 && shiftActive {
                let isKeyboardMsg: Bool
                if type == 0x80 || type == 0x90 || type == 0xA0 || type == 0xD0 || type == 0xE0 {
                    isKeyboardMsg = true
                } else if type == 0xB0 && msgLen == 3 && (bytes[i + 1] == 1 || bytes[i + 1] == 64) {
                    isKeyboardMsg = true
                } else {
                    isKeyboardMsg = false
                }
                if isKeyboardMsg {
                    sendToSynthOut(Array(bytes[i..<(i + msgLen)]))
                }
            }

            if msgLen == 3 {
                let data1 = bytes[i + 1]
                let data2 = bytes[i + 2]

                if isIAC {
                    // djay Pro MIDI Out on IAC Driver Bus 1 (Channel 16 = index 15)
                    if type == 0xB0 && channel == 15 {
                        if data1 >= 101 && data1 <= 104 {
                            if data2 > 0 {
                                iacZeroSeen.removeAll()
                                iacZeroWindowStart = nil
                                if !hasReceivedIACDeck {
                                    hasReceivedIACDeck = true
                                    publishStatus()
                                }
                                let deck = Int(data1 - 100)
                                DispatchQueue.main.async { self.onDeckState?(deck) }
                            } else {
                                noteIACZero(data1)
                            }
                        }
                    }
                } else if channel == 0 {
                    // Shift ALWAYS listens to MPK mini IV Bank + (CC 81) since djay scopes modifier1 per-controller.
                    // Deck uses IAC Driver Bus 1 when live, falling back to MPK CC 80 otherwise.
                    if type == 0xB0 && data1 == 81 && data2 > 0 {
                        DispatchQueue.main.async { self.onShiftToggle?() }
                    } else if type == 0xB0 && data1 == 80 && data2 > 0 && !hasReceivedIACDeck {
                        DispatchQueue.main.async { self.onDeckToggle?() }
                    }
                }
            }
            i += msgLen
        }
    }
}

// NSTextField draws its title at the top of the field by default, which reads
// as "not centered" inside a pill. This cell centers the title vertically.
final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    private func centeredRect(forBounds rect: NSRect) -> NSRect {
        let size = cellSize(forBounds: rect)
        var r = rect
        r.origin.y = rect.origin.y + (rect.height - size.height) / 2
        r.size.height = size.height
        return r
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: centeredRect(forBounds: cellFrame), in: controlView)
    }
}

final class DraggableHUDView: NSView {
    var onDragBegan: (() -> Void)?
    var onDragEnded: (() -> Void)?

    private let deckPill = NSTextField(labelWithString: "DECK 1")
    private let shiftPill = NSTextField(labelWithString: "SHIFT OFF")
    private var dragStart: NSPoint?
    private var didDrag = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.90).cgColor
        layer?.borderWidth = 1.4
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor

        for pill in [deckPill, shiftPill] {
            let cell = VerticallyCenteredTextFieldCell()
            cell.stringValue = pill.stringValue
            pill.cell = cell
            pill.alignment = .center
            pill.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 9
            pill.isBezeled = false
            pill.drawsBackground = false
            pill.isEditable = false
            pill.isSelectable = false
            addSubview(pill)
        }

        deckPill.frame = NSRect(x: 8, y: 7, width: 78, height: 26)
        shiftPill.frame = NSRect(x: 92, y: 7, width: 102, height: 26)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(deck: Int, shiftOn: Bool) {
        // Pin the exact same font in every state — ON/OFF previously only looked
        // like different sizes (8 vs 9 characters, black-on-amber vs grey-on-dark).
        let pillFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        deckPill.font = pillFont
        shiftPill.font = pillFont

        deckPill.stringValue = "DECK \(deck)"
        deckPill.textColor = .white
        let deckColors: [Int: NSColor] = [
            1: NSColor(calibratedRed: 0.19, green: 0.56, blue: 0.94, alpha: 0.95),
            2: NSColor(calibratedRed: 0.88, green: 0.25, blue: 0.38, alpha: 0.95),
            3: NSColor(calibratedRed: 0.16, green: 0.62, blue: 0.42, alpha: 0.95),
            4: NSColor(calibratedRed: 0.80, green: 0.34, blue: 0.24, alpha: 0.95),
        ]
        deckPill.layer?.backgroundColor = (deckColors[deck] ?? deckColors[1]!).cgColor

        if shiftOn {
            shiftPill.stringValue = "SHIFT ON"
            shiftPill.textColor = .black
            shiftPill.layer?.backgroundColor = NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.10, alpha: 1.0).cgColor
            layer?.borderColor = NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.10, alpha: 0.95).cgColor
        } else {
            shiftPill.stringValue = "SHIFT OFF"
            shiftPill.textColor = NSColor(calibratedWhite: 0.78, alpha: 1.0)
            shiftPill.layer?.backgroundColor = NSColor(calibratedWhite: 0.22, alpha: 0.9).cgColor
            layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor
        }
    }

    override func mouseDown(with event: NSEvent) {
        dragStart = event.locationInWindow
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window = window, let start = dragStart else { return }
        let current = event.locationInWindow
        let dx = current.x - start.x
        let dy = current.y - start.y
        // Dragging only moves the pill while the mouse is down. It never changes
        // Snap state: on release the pill glides back if Snap is on, and Snap is
        // toggled only from the menu (no more silent detach from a casual drag).
        if !didDrag {
            guard hypot(dx, dy) > 6 else { return }
            didDrag = true
            onDragBegan?()
        }
        var origin = window.frame.origin
        origin.x += dx
        origin.y += dy
        window.setFrameOrigin(origin)
    }

    override func mouseUp(with event: NSEvent) {
        // Clicks and double-clicks on the pills intentionally do nothing.
        // Deck/Shift state changes only from real MIDI (MPK / IAC) or from the
        // menu's explicit Flip (Resync) items — a local click-flip changes the
        // label without changing djay, which is how the pill ended up reversed.
        onDragEnded?()
        dragStart = nil
        didDrag = false
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let midi = MIDIMonitor()
    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var hudView: DraggableHUDView!
    private var connMenuItem: NSMenuItem!
    private var snapMenuItem: NSMenuItem!
    private var followDjayMenuItem: NSMenuItem!
    private var snapTimer: Timer?

    private var shiftOn = false
    private var activeDeck = 1
    private var userHidPanel = false
    private var onlyShowOverDjay = true
    private var snapToDjayTop = true
    private var isDragging = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        connMenuItem = NSMenuItem(title: "MIDI: Connecting...", action: nil, keyEquivalent: "")
        connMenuItem.isEnabled = false
        menu.addItem(connMenuItem)
        let synthItem = NSMenuItem(title: "Synth Out: DjayShiftHUD Synth Out (Shift ON)", action: nil, keyEquivalent: "")
        synthItem.isEnabled = false
        menu.addItem(synthItem)
        menu.addItem(NSMenuItem.separator())

        snapMenuItem = NSMenuItem(title: "Snap to Top of djay Pro", action: #selector(toggleSnap), keyEquivalent: "")
        snapMenuItem.state = .on
        menu.addItem(snapMenuItem)

        followDjayMenuItem = NSMenuItem(title: "Only Show Over djay Pro", action: #selector(toggleFollowDjay), keyEquivalent: "")
        followDjayMenuItem.state = .on
        menu.addItem(followDjayMenuItem)

        menu.addItem(NSMenuItem(title: "Toggle Floating Pill", action: #selector(togglePanel), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Flip Shift (Resync)", action: #selector(flipShift), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Flip Deck (Resync)", action: #selector(flipDeck), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Reset (Deck 1 / Shift Off)", action: #selector(resetState), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit DjayShiftHUD", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem.menu = menu

        let width: CGFloat = 202
        let height: CGFloat = 40
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let panelRect = NSRect(
            x: screenFrame.midX - width / 2,
            y: screenFrame.maxY - height - 8,
            width: width,
            height: height
        )

        panel = NSPanel(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        hudView = DraggableHUDView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        hudView.onDragBegan = { [weak self] in
            self?.isDragging = true
        }
        hudView.onDragEnded = { [weak self] in
            guard let self = self else { return }
            self.isDragging = false
            self.alignToDjayWindowIfNeeded()
        }
        panel.contentView = hudView

        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification
        ] {
            wsCenter.addObserver(self, selector: #selector(workspaceDidChange(_:)), name: name, object: nil)
        }

        // ~120 FPS window tracking (only active while Snap is on & djay Pro is frontmost)
        snapTimer = Timer.scheduledTimer(withTimeInterval: 0.0083, repeats: true) { [weak self] _ in
            self?.alignToDjayWindowIfNeeded()
        }

        midi.onShiftState = { [weak self] on in
            guard let self = self else { return }
            self.shiftOn = on
            self.midi.shiftActive = on
            self.refreshUI()
        }
        midi.onDeckState = { [weak self] deck in
            guard let self = self else { return }
            self.activeDeck = deck
            self.refreshUI()
        }
        midi.onDjayInit = { [weak self] in
            // djay (re)launched: its selected deck and modifier reset at launch,
            // so re-anchor the pill instead of trusting pre-restart state.
            self?.resetState()
        }
        midi.onShiftToggle = { [weak self] in
            guard let self = self else { return }
            self.shiftOn.toggle()
            self.midi.shiftActive = self.shiftOn
            self.refreshUI()
        }
        midi.onDeckToggle = { [weak self] in
            guard let self = self, !self.shiftOn else { return }
            self.activeDeck = (self.activeDeck == 1) ? 2 : 1
            self.refreshUI()
        }
        midi.onConnectionChange = { [weak self] status in
            self?.connMenuItem.title = status
        }

        refreshUI()
        updatePanelVisibility()
        midi.start()
    }

    private func isDjayFrontmost() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let bid = app.bundleIdentifier?.lowercased() ?? ""
        let name = app.localizedName?.lowercased() ?? ""
        return bid.contains("algoriddim.djay") || name.contains("djay")
    }

    private func djayMainWindowFrame() -> NSRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }

        var bestRect: NSRect?
        var bestArea: CGFloat = 0

        for info in list {
            let owner = (info[kCGWindowOwnerName as String] as? String)?.lowercased() ?? ""
            guard owner.contains("djay") else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = boundsDict["X"], let y = boundsDict["Y"],
                  let w = boundsDict["Width"], let h = boundsDict["Height"],
                  w > 300, h > 200 else { continue }

            let area = w * h
            if area > bestArea {
                bestArea = area
                let appKitY = primaryHeight - (y + h)
                bestRect = NSRect(x: x, y: appKitY, width: w, height: h)
            }
        }
        return bestRect
    }

    private func alignToDjayWindowIfNeeded() {
        guard snapToDjayTop, !isDragging, panel.isVisible, isDjayFrontmost(),
              let win = djayMainWindowFrame() else { return }
        let pw = panel.frame.width
        let ph = panel.frame.height
        let targetOrigin = NSPoint(
            x: round(win.midX - pw / 2),
            y: round(win.maxY - ph - 4)
        )
        if abs(panel.frame.origin.x - targetOrigin.x) > 0.5 || abs(panel.frame.origin.y - targetOrigin.y) > 0.5 {
            panel.setFrameOrigin(targetOrigin)
        }
    }

    private func updatePanelVisibility() {
        if userHidPanel {
            panel.orderOut(nil)
            return
        }
        if onlyShowOverDjay {
            if isDjayFrontmost() {
                panel.orderFrontRegardless()
                alignToDjayWindowIfNeeded()
            } else {
                panel.orderOut(nil)
            }
        } else {
            panel.orderFrontRegardless()
            alignToDjayWindowIfNeeded()
        }
    }

    @objc private func workspaceDidChange(_ note: Notification) {
        updatePanelVisibility()
    }

    private func refreshUI() {
        hudView.update(deck: activeDeck, shiftOn: shiftOn)
        let shiftTag = shiftOn ? "SHIFT ON" : "shift"
        statusItem.button?.title = "D\(activeDeck) · \(shiftTag)"
    }

    @objc private func toggleSnap() {
        snapToDjayTop.toggle()
        snapMenuItem.state = snapToDjayTop ? .on : .off
        alignToDjayWindowIfNeeded()
    }

    @objc private func toggleFollowDjay() {
        onlyShowOverDjay.toggle()
        followDjayMenuItem.state = onlyShowOverDjay ? .on : .off
        updatePanelVisibility()
    }

    @objc private func togglePanel() {
        userHidPanel.toggle()
        updatePanelVisibility()
    }

    @objc private func flipShift() {
        shiftOn.toggle()
        midi.shiftActive = shiftOn
        refreshUI()
    }

    @objc private func flipDeck() {
        activeDeck = (activeDeck == 1) ? 2 : 1
        refreshUI()
    }

    @objc private func resetState() {
        activeDeck = 1
        shiftOn = false
        midi.shiftActive = false
        midi.resetIACLatch()
        refreshUI()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
