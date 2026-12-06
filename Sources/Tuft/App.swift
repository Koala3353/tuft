import AppKit
import SpriteKit
import IOKit.ps
import ServiceManagement
import CoreAudio
import CoreMediaIO

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class OverlayView: SKView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, checked: Bool = false, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// Tells whether a call is likely on, by asking whether any app is using the microphone or a camera.
/// It never opens either device itself, so it needs no permission.
enum CallWatch {
    static func micInUse() -> Bool {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr,
              dev != 0 else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        a.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &running) == noErr && running != 0
    }

    static func cameraInUse() -> Bool {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                          mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                          mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        let sys = CMIOObjectID(kCMIOObjectSystemObject)
        guard CMIOObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == 0, size > 0 else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(sys, &a, 0, nil, size, &used, &ids) == 0 else { return false }
        a.mSelector = CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere)
        for id in ids {
            var running: UInt32 = 0
            if CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running) == 0,
               running != 0 { return true }
        }
        return false
    }
}

/// Tells whether some other app is playing sound right now. It asks macOS which processes have audio output
/// running; it never listens to the sound itself, so it needs no permission.
enum SoundWatch {
    static func othersPlaying() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return false }
        let me = getpid()
        for id in ids {
            var pid: pid_t = 0
            var n = UInt32(MemoryLayout<pid_t>.size)
            var pa = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &pa, 0, nil, &n, &pid) == noErr, pid != me else { continue }
            var running: UInt32 = 0
            n = UInt32(MemoryLayout<UInt32>.size)
            pa.mSelector = kAudioProcessPropertyIsRunningOutput
            if AudioObjectGetPropertyData(id, &pa, 0, nil, &n, &running) == noErr, running != 0 { return true }
        }
        return false
    }
}

/// Where the menu bar's status items are, so pets up there can play with them. Positions only: no titles, no contents.
enum BarWatch {
    static func items() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = Int(getpid())
        var out: [CGRect] = []
        for w in list where (w[kCGWindowLayer as String] as? Int) == 25 && (w[kCGWindowOwnerPID as String] as? Int) != me {
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width > 8, r.width < 320, r.height < 60 else { continue }
            out.append(r)
        }
        return out
    }
}

/// Asks GitHub for the newest release, and only when you choose "Check for updates…". Nothing about you is sent.
enum Updates {
    static let page = URL(string: "https://github.com/Koala3353/tuft/releases/latest")!
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// True when version `a` is newer than `b` ("2.0.1" against "2.0.0"; a leading "v" is ignored).
    static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] { v.drop { !$0.isNumber }.split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The latest release's version, or nil when GitHub could not be reached.
    static func latest(_ done: @escaping (String?) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/Koala3353/tuft/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let tag = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["tag_name"] as? String
            DispatchQueue.main.async { done(tag) }
        }.resume()
    }
}

/// Current conditions from Open-Meteo (free, no account). Only the city name and its coordinates are sent.
enum RealWeather {
    private static func json(_ url: String, _ done: @escaping ([String: Any]?) -> Void) {
        guard let u = URL(string: url) else { done(nil); return }
        URLSession.shared.dataTask(with: u) { data, _, _ in
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            DispatchQueue.main.async { done(obj) }
        }.resume()
    }

    static func geocode(_ city: String, done: @escaping ((Double, Double, String)?) -> Void) {
        let q = city.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? city
        json("https://geocoding-api.open-meteo.com/v1/search?count=1&name=\(q)") { o in
            guard let r = (o?["results"] as? [[String: Any]])?.first,
                  let la = r["latitude"] as? Double, let lo = r["longitude"] as? Double else { done(nil); return }
            done((la, lo, r["name"] as? String ?? city))
        }
    }

    static func current(lat: Double, lon: Double, done: @escaping (Weather?) -> Void) {
        json("https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=weather_code,is_day") { o in
            guard let c = o?["current"] as? [String: Any], let code = c["weather_code"] as? Int else { done(nil); return }
            let day = (c["is_day"] as? Int ?? 1) == 1
            switch code {
            case 71...77, 85, 86: done(.snow)
            case 51...67, 80...82, 95...99: done(.rain)
            case 0: done(day ? .sakura : .starfall)          // clear
            default: done(day ? .leaves : .fireflies)        // cloudy or foggy
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panels: [OverlayPanel] = []
    private var scenes: [WeatherScene] = []
    private var pollTimer: Timer?
    private var slowTimer: Timer?
    private var lastPoll = CACurrentMediaTime()
    private let s = Settings.shared
    var debug = false
    private var asleep = false
    private var ticks = 0
    private var activity: NSObjectProtocol?
    private var moodItem: NSMenuItem?
    private var focusItem: NSMenuItem?
    private var didApplyOnce = false
    private var lastRebuild = CACurrentMediaTime()
    private var lastChange = CACurrentMediaTime(), pollTick = 0
    private var soundOn = 0, soundOff = 0
    private var doneUntil: Date?           // the menu bar says "done" for a while after a focus session
    private var chimes: [NSSound] = []
    private var guardPending = false, guardBusyUntil = 0.0
    private var lastNag: [String: Double] = [:]

    /// Opens the Accessibility list with Tuft already in it, then watches for you to flip the switch.
    private func setUpAccess() {
        FocusGuard.setUp()
        scenes.first?.banner("Turn on Tuft", "In the Accessibility list that just opened, switch Tuft on.", seconds: 6, party: false)
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            tries += 1
            if FocusGuard.trusted {
                t.invalidate()
                self?.rebuildMenu()
                self?.scenes.first?.banner("Accessibility is on", "Pets can now watch Zen and Firefox during focus.", seconds: 4, party: false)
            } else if tries > 180 { t.invalidate() }
        }
    }

    /// During focus: is the frontmost browser showing a social media tab? If so a pet goes up and deals with it.
    private func guardTick() {
        let now = CACurrentMediaTime()
        guard s.focusing, s.guardMode > 0, !s.hidden, !asleep, !guardPending, now > guardBusyUntil else { return }
        guardPending = true
        FocusGuard.check { [weak self] hit in
            guard let self else { return }
            self.guardPending = false
            guard let hit, self.s.focusing, self.s.guardMode > 0 else { return }
            let closing = self.s.guardMode == 2
            if !closing, let t = self.lastNag[hit.site], now - t < 60 { return }       // one reminder a minute per site
            self.lastNag[hit.site] = now
            self.guardBusyUntil = now + 8
            let word = (closing ? ["nope!", "not now!", "back to work!", "focus!"] : ["psst, focus!", "back to work?", "later, ok?"]).randomElement()!
            let act = { if closing { FocusGuard.close(hit) } }
            // No pet to send, or the overlay is hidden under a full-screen window: just do it.
            if self.scenes.first?.covered != false || self.scenes.first?.guardFly(word: word, hit: act) != true { act() }
        }
    }
    private var focusMins: Int {
        get { let m = UserDefaults.standard.integer(forKey: "focusMins"); return m > 0 ? m : 25 }
        set { UserDefaults.standard.set(newValue, forKey: "focusMins") }
    }

    private var demoWindow: NSWindow?

    /// `--demo <time 0-7>`: a mock desktop in its own window, so clips can be recorded without showing a real screen.
    private func startDemo(time: Int) {
        s.demo = true
        let frame = CGRect(x: 60, y: 130, width: 1200, height: 750)
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .floating
        win.backgroundColor = .black
        let view = SKView(frame: CGRect(origin: .zero, size: frame.size))
        let scene = WeatherScene(screen: NSScreen.screens[0], index: 0)
        scene.enterDemo(frame: frame, time: DayTime(rawValue: time) ?? .night)
        view.presentScene(scene)
        win.contentView = view
        win.orderFrontRegardless()
        demoWindow = win
        scenes = [scene]
        scene.barItems = (0..<9).map { CGRect(x: frame.width - 250 + CGFloat($0) * 26, y: frame.height - 26, width: 22, height: 26) }
        if let i = CommandLine.arguments.firstIndex(of: "--act"), i + 1 < CommandLine.arguments.count {
            let act = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak scene] _ in scene?.demoAct(act) }
        }
        pollTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let sc = self?.scenes.first else { return }
            let r = sc.demoWindow, top = NSScreen.screens[0].frame.height
            sc.setWindows([Win(id: 9001, rect: CGRect(x: frame.minX + r.minX, y: top - (frame.minY + r.maxY),
                                                      width: r.width, height: r.height))], dt: 0.1)
        }
        RunLoop.main.add(pollTimer!, forMode: .common)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let i = CommandLine.arguments.firstIndex(of: "--demo") {
            startDemo(time: i + 1 < CommandLine.arguments.count ? Int(CommandLine.arguments[i + 1]) ?? 7 : 7)
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        s.tickMood()
        buildOverlays()
        rebuildMenu()
        refreshPower()

        // Keep App Nap from freezing the animation while the app has no regular window.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                         reason: "Animating the desktop overlay")
        pollTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
        pollTimer?.tolerance = 0.02
        RunLoop.main.add(pollTimer!, forMode: .common)
        slowTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.housekeeping() }
        slowTimer?.tolerance = 0.2
        RunLoop.main.add(slowTimer!, forMode: .common)

        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        followTimeOfDay()
        applySound()
        if s.syncWeather { syncNow() }
        if CommandLine.arguments.contains("--ax-setup") {        // for checking the setup button without clicking it
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.setUpAccess() }
        }
    }

    // MARK: Overlays

    private func buildOverlays() {
        panels.forEach { $0.close() }
        panels = []; scenes = []
        for (i, screen) in NSScreen.screens.enumerated() {
            let panel = OverlayPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .statusBar
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            // No .fullScreenAuxiliary: the overlay stays out of full-screen spaces.
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            let view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.allowsTransparency = true
            view.ignoresSiblingOrder = true
            let scene = WeatherScene(screen: screen, index: i)
            scene.debug = debug
            view.presentScene(scene)
            panel.contentView = view
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            panels.append(panel)
            scenes.append(scene)
        }
        applyPause()
    }

    @objc private func screensChanged() { buildOverlays() }
    @objc private func screensSlept() { asleep = true; applyPause() }
    /// After sleep SpriteKit can leave its drawing loop stopped, so start over with fresh overlays.
    @objc private func screensWoke() {
        asleep = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.rebuildIfDue(force: true) }
    }

    private func rebuildIfDue(force: Bool) {
        let now = CACurrentMediaTime()
        guard force ? now - lastRebuild > 3 : now - lastRebuild > 10 else { return }
        lastRebuild = now
        buildOverlays()
    }

    private func housekeeping() {
        s.busy = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 5
        ticks += 1
        s.tickMood()
        if let end = s.focusEnd, Date() >= end {            // focus session done: make sure you notice
            s.focusEnd = nil
            s.celebrate = true
            s.cheer(10)
            doneUntil = Date().addingTimeInterval(120)
            chimes = []
            for i in 0..<3 {                                // three chimes, not one
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.75) { [weak self] in
                    guard let snd = NSSound(named: "Glass")?.copy() as? NSSound else { return }
                    self?.chimes.append(snd)
                    snd.play()
                }
            }
            let mins = focusMins
            scenes.forEach { $0.banner("Focus done", "\(mins) minutes. Time for a break.", seconds: 10, party: true) }
            rebuildMenu()
        }
        if ticks % 3 == 0 {
            let call = CallWatch.micInUse() || CallWatch.cameraInUse()
            let quiet = s.hideOnCalls && call
            if quiet != s.quiet { s.quiet = quiet; applySound() }
            // Music: sound from another app for a few seconds running, and not a call.
            if s.music, !call, SoundWatch.othersPlaying() { soundOn += 1; soundOff = 0 } else { soundOff += 1; soundOn = 0 }
            if soundOn >= 2 { s.playing = true } else if soundOff >= 2 { s.playing = false }
            refreshBarItems()
            scenes.forEach { $0.refreshDock() }
        }
        // On battery, stop drawing altogether once you have been away for three minutes; any input brings it back.
        let away = [CGEventType.keyDown, .leftMouseDown, .mouseMoved, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        let nap = s.power < 1 && away > 180
        if nap != s.napping { s.napping = nap; applySound() }
        if ticks % 60 == 0 {
            refreshPower()
            followTimeOfDay()
        }
        if s.syncWeather, ticks % 1200 == 0 { syncNow() }
        guardTick()
        refreshLiveItems()
        // The display itself is the authority on being asleep, in case a wake notification was missed.
        asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        applyPause()
        // Watchdog: a view that should be drawing but has not produced a frame for a while is stuck.
        let now = CACurrentMediaTime()
        for (i, p) in panels.enumerated() where i < scenes.count {
            if let v = p.contentView as? SKView, !v.isPaused, now - scenes[i].lastFrame > 4 {
                rebuildIfDue(force: false)
                break
            }
        }
    }

    /// Stop drawing when hidden, asleep, under a full-screen window, or with nothing to show.
    private func applyPause() {
        for (i, p) in panels.enumerated() {
            guard let v = p.contentView as? SKView, i < scenes.count else { continue }
            let pause = s.hidden || asleep || scenes[i].covered || scenes[i].isIdle
            if v.isPaused != pause {
                v.isPaused = pause
                if !pause { scenes[i].touch() }
            }
            if !pause, scenes[i].isPaused { scenes[i].isPaused = false }
            let fps = s.power < 1 ? 20 : (s.smooth ? 60 : 30)       // a third fewer frames on battery
            if v.preferredFramesPerSecond != fps { v.preferredFramesPerSecond = fps }
            // A paused overlay is taken off screen, so a frozen frame is never left hanging over a full-size window.
            if s.hidden || scenes[i].covered { if p.isVisible { p.orderOut(nil) } } else if !p.isVisible { p.orderFrontRegardless() }
        }
    }

    /// Windows are checked ten times a second while something is moving or the mouse button is down,
    /// and only three times a second (twice on battery) when the desktop is still.
    private func poll() {
        guard !s.hidden, !asleep else { return }
        let now = CACurrentMediaTime()
        pollTick += 1
        let still = now - lastChange > 1.5 && NSEvent.pressedMouseButtons == 0
        if still, pollTick % (s.power < 1 ? 5 : 3) != 0 { return }
        let dt = CGFloat(now - lastPoll)
        lastPoll = now
        let wins = WindowTracker.poll()
        var changed = false
        for sc in scenes where sc.setWindows(wins, dt: dt) { changed = true }
        if changed { lastChange = now }
    }

    private func refreshBarItems() {
        let items = BarWatch.items()
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        for sc in scenes {
            let f = sc.screenFrame, top = primaryH - f.maxY
            sc.barItems = items.filter { abs($0.minY - top) < 4 && $0.midX > f.minX && $0.midX < f.maxX }
                .map { CGRect(x: $0.minX - f.minX, y: f.height - $0.height, width: $0.width, height: $0.height) }
        }
    }

    private func refreshPower() {
        var battery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            battery = type == "Battery Power"
        }
        let p = (battery || ProcessInfo.processInfo.isLowPowerModeEnabled) ? 0.5 : 1.0
        if p != s.power { s.power = p; applyPause() }
    }

    private func applySound() { Ambience.shared.set(s.weather, on: s.sound && !s.hidden) }

    private func setWeather(_ w: Weather, manual: Bool) {
        if manual {
            s.syncWeather = false
            // Picking what falls by hand never swaps the picture: keep the scene that is showing now.
            if s.wallTheme.isEmpty, !Wallpapers.themes().isEmpty { s.wallTheme = sceneTheme }
        }
        guard w != s.weather || manual else { return }
        s.weather = w
        applyPause()
        applySound()
        if s.wallpaperOn { applyWallpaper(DayTime(rawValue: s.wallTime) ?? .night) } else { rebuildMenu() }
    }

    // MARK: Real weather

    private func syncNow() {
        guard !s.city.isEmpty else { return }
        RealWeather.current(lat: s.lat, lon: s.lon) { [weak self] w in
            guard let self, self.s.syncWeather, let w else { return }
            self.setWeather(w, manual: false)
        }
    }

    private func chooseCity(thenSync: Bool) {
        guard let name = prompt("Your city", "Used only to look up the current weather.", s.city), !name.isEmpty else { return }
        RealWeather.geocode(name) { [weak self] hit in
            guard let self else { return }
            guard let hit else { NSSound.beep(); return }
            self.s.city = hit.2; self.s.lat = hit.0; self.s.lon = hit.1
            if thenSync { self.s.syncWeather = true; self.syncNow() }
            self.rebuildMenu()
        }
    }

    // MARK: Wallpaper

    private func followTimeOfDay() {
        guard s.wallpaperOn, s.followTime else { return }
        let now = DayTime.current()
        if now.rawValue != s.wallTime || !didApplyOnce { applyWallpaper(now) }
    }

    /// The scene from your own pictures: the one you picked, or the one that goes with the weather.
    private var sceneTheme: String {
        if !s.wallTheme.isEmpty { return s.wallTheme }
        switch s.weather {
        case .snow: return "snow"
        case .leaves: return "autumn"
        case .rain: return "rain"
        case .starfall: return "stars"
        case .fireflies: return "fireflies"
        case .sakura: return "sky"
        case .off: return "village"
        }
    }

    private func applyWallpaper(_ t: DayTime) {
        didApplyOnce = true
        s.wallpaperOn = true
        s.wallTime = t.rawValue
        Wallpapers.apply(time: t, season: s.weather.season, theme: sceneTheme)
        rebuildMenu()
    }

    // MARK: Menu

    private func prompt(_ title: String, _ info: String, _ value: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespaces) : nil
    }

    private func refreshLiveItems() {
        moodItem?.title = "Pets feel \(s.moodWord.lowercased()) · \(Int(s.happy))/100"
        var badge = ""
        if let end = s.focusEnd {
            let mins = max(1, Int(ceil(end.timeIntervalSinceNow / 60)))
            badge = " \(mins)m"
            focusItem?.title = "Stop focus (\(mins) min left)"
        } else {
            focusItem?.title = "Start focus"
            if let d = doneUntil { if Date() < d { badge = " ✓ focus done" } else { doneUntil = nil } }
        }
        if statusItem.button?.title != badge { statusItem.button?.title = badge }
    }

    private func petMenu(_ slot: Int) -> NSMenu {
        let m = NSMenu()
        for (title, kind) in [("Fox", "fox"), ("Cat", "cat"), ("Dog", "dog"), ("Bunny", "bunny"), ("Panda", "panda"), ("Hamster", "hamster"),
                              ("Penguin", "penguin"), ("Egg", "egg"), ("None", "none")] {
            if kind == "none" { m.addItem(.separator()) }
            m.addItem(ActionItem(title, checked: s.petKind(slot) == kind) { [unowned self] in
                s.setPet(slot, kind); applyPause(); rebuildMenu()
            })
        }
        m.addItem(.separator())
        let hats = NSMenu()
        for (i, title) in ["No hat", "Beanie", "Party hat", "Crown", "Flower"].enumerated() {
            hats.addItem(ActionItem(title, checked: s.hat(slot) == i) { [unowned self] in s.setHat(slot, i); rebuildMenu() })
        }
        m.addItem(sub("Hat", hats))
        let scarves = NSMenu()
        for (title, hex) in [("Default", 0), ("Red", 0xF4727E), ("Teal", 0x4FB7A8), ("Yellow", 0xF7C948), ("Pink", 0xFFA8BE), ("Blue", 0x6FB7E9)] {
            scarves.addItem(ActionItem(title, checked: s.scarf(slot) == hex) { [unowned self] in s.setScarf(slot, hex); rebuildMenu() })
        }
        m.addItem(sub("Scarf or collar colour", scarves))
        let name = s.name(slot)
        m.addItem(ActionItem(name.isEmpty ? "Name…" : "Name: \(name)…") { [unowned self] in
            if let n = prompt("Pet name", "Shown above the pet when you pet it.", name) { s.setName(slot, n); rebuildMenu() }
        })
        return m
    }

    private func rebuildMenu() {
        statusItem.button?.image = NSImage(systemSymbolName: s.weather.symbol, accessibilityDescription: "Tuft")
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        let mood = header("")
        menu.addItem(mood)
        moodItem = mood
        let focus: NSMenuItem
        if s.focusing {
            focus = ActionItem("") { [unowned self] in
                s.focusEnd = nil
                scenes.forEach { $0.banner("Focus stopped", "The pets are waking up.", seconds: 2.5, party: false) }
                rebuildMenu()
            }
        } else {
            let lengths = NSMenu()
            for m in [15, 25, 45, 60] {
                lengths.addItem(ActionItem("\(m) minutes", checked: focusMins == m) { [unowned self] in
                    focusMins = m
                    doneUntil = nil
                    s.focusEnd = Date().addingTimeInterval(Double(m) * 60)
                    scenes.forEach { $0.banner("Focus started", "\(m) minutes. The pets nap until it is done.", seconds: 3.5, party: false) }
                    rebuildMenu()
                })
            }
            lengths.addItem(.separator())
            lengths.addItem(header("At the end: three chimes, a banner and confetti"))
            focus = sub("Start focus", lengths)
        }
        menu.addItem(focus)
        focusItem = focus
        menu.addItem(.separator())

        let weather = NSMenu()
        for w in Weather.allCases {
            if w == .off { weather.addItem(.separator()) }
            weather.addItem(ActionItem(w.title, checked: s.weather == w && !s.syncWeather) { [unowned self] in
                setWeather(w, manual: true)
            })
        }
        weather.addItem(.separator())
        let label = s.city.isEmpty ? "Match real weather…" : "Match real weather in \(s.city)"
        weather.addItem(ActionItem(label, checked: s.syncWeather) { [unowned self] in
            if s.syncWeather { s.syncWeather = false; rebuildMenu() }
            else if s.city.isEmpty { chooseCity(thenSync: true) }
            else { s.syncWeather = true; syncNow(); rebuildMenu() }
        })
        weather.addItem(ActionItem("Change city…") { [unowned self] in chooseCity(thenSync: s.syncWeather) })

        let amount = NSMenu()
        for (title, v) in [("Light", 0.5), ("Normal", 1.0), ("Heavy", 1.8)] {
            amount.addItem(ActionItem(title, checked: s.intensity == v) { [unowned self] in
                s.intensity = v; rebuildMenu()
            })
        }
        weather.addItem(.separator())
        weather.addItem(ActionItem("Settles on the ground", checked: s.ground) { [unowned self] in
            s.ground.toggle(); rebuildMenu()
        })
        weather.addItem(sub("Amount", amount))

        let depth = NSMenu()
        for (title, v) in [("No piling", 0.0), ("Thin", 6.0), ("Medium", 14.0), ("Deep", 26.0)] {
            depth.addItem(ActionItem(title, checked: s.snowCap == v) { [unowned self] in
                s.snowCap = v
                scenes.forEach { $0.refreshPiles() }
                rebuildMenu()
            })
        }
        weather.addItem(sub("Snow depth", depth))
        menu.addItem(sub("Weather", weather))

        let wall = NSMenu()
        for t in DayTime.allCases {
            wall.addItem(ActionItem(t.title, checked: s.wallpaperOn && !s.followTime && s.wallTime == t.rawValue) { [unowned self] in
                s.followTime = false
                applyWallpaper(t)
            })
        }
        wall.addItem(.separator())
        wall.addItem(ActionItem("Follow time of day", checked: s.wallpaperOn && s.followTime) { [unowned self] in
            s.followTime = true
            applyWallpaper(DayTime.current())
        })
        let found = Wallpapers.themes()
        if !found.isEmpty {
            let scene = NSMenu()
            scene.addItem(ActionItem("Change with real weather", checked: s.wallTheme.isEmpty) { [unowned self] in
                s.wallTheme = ""
                applyWallpaper(s.followTime ? DayTime.current() : (DayTime(rawValue: s.wallTime) ?? .night))
            })
            scene.addItem(.separator())
            for name in found {
                scene.addItem(ActionItem(name.capitalized, checked: s.wallTheme == name) { [unowned self] in
                    s.wallTheme = name
                    applyWallpaper(s.followTime ? DayTime.current() : (DayTime(rawValue: s.wallTime) ?? .night))
                })
            }
            wall.addItem(sub("Scene", scene))
        }
        wall.addItem(ActionItem("Use my own pictures…") {
            let dir = Wallpapers.customDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let note = dir.appendingPathComponent("How to use this folder.txt")
            if !FileManager.default.fileExists(atPath: note.path) {
                let text = """
                Put your own pictures here and Tuft uses them instead of its built-in paintings.

                Name each one for the season and whether it is the day or night picture:
                  winter-day   winter-night   autumn-day   autumn-night
                  spring-day   spring-night   summer-day   summer-night
                with the ending .jpg, .png or .heic (for example: winter-night.jpg).

                Seasons you leave out keep the built-in painting. Pick a time under Wallpaper to apply.

                For a full set with its own picture for every time of day, name them scene-time, for example
                snow-night.jpg, where time is one of: dawn sunrise morning midday golden sunset dusk night.
                Each scene then appears under Wallpaper > Scene. The scenes snow, autumn, rain, stars,
                fireflies, sky and village are also picked automatically to match the weather.
                """
                try? text.write(to: note, atomically: true, encoding: .utf8)
            }
            NSWorkspace.shared.open(dir)
        })
        wall.addItem(ActionItem("Restore my wallpaper") { [unowned self] in
            s.wallpaperOn = false
            Wallpapers.restore()
            rebuildMenu()
        })
        menu.addItem(sub("Wallpaper", wall))

        let pets = NSMenu()
        pets.addItem(sub("First pet", petMenu(0)))
        pets.addItem(sub("Second pet", petMenu(1)))
        let home = NSMenu()
        for (title, spot) in [("Both sides of the Dock", "sides"), ("Bottom right", "right"), ("Bottom left", "left"), ("On the Dock", "dock"), ("On the menu bar", "menubar")] {
            home.addItem(ActionItem(title, checked: s.petSpot == spot) { [unowned self] in s.petSpot = spot; rebuildMenu() })
        }
        pets.addItem(sub("Where they live", home))
        pets.addItem(.separator())
        pets.addItem(header("What they do"))
        pets.addItem(ActionItem("Play with toys", checked: s.toys) { [unowned self] in
            s.toys.toggle(); rebuildMenu()
        })
        pets.addItem(ActionItem("Visit the menu bar", checked: s.barVisits) { [unowned self] in
            s.barVisits.toggle(); rebuildMenu()
        })
        pets.addItem(ActionItem("Climb onto windows", checked: s.windowVisits) { [unowned self] in
            s.windowVisits.toggle(); rebuildMenu()
        })
        pets.addItem(ActionItem("Dance when music plays", checked: s.music) { [unowned self] in
            s.music.toggle()
            if !s.music { s.playing = false }
            rebuildMenu()
        })
        pets.addItem(.separator())
        let family = NSMenu()
        family.addItem(ActionItem("Pets can have babies", checked: s.babiesOn) { [unowned self] in
            s.babiesOn.toggle(); rebuildMenu()
        })
        family.addItem(header("Pick one pet up and set it down beside the other"))
        family.addItem(header(s.babies.isEmpty ? "No babies yet (up to \(Settings.babyCap))" : "Babies: \(s.babies.count) of \(Settings.babyCap)"))
        if !s.babies.isEmpty {
            family.addItem(.separator())
            family.addItem(ActionItem("Send the babies off to play") { [unowned self] in
                scenes.forEach { $0.clearBabies() }
                s.babies = []
                rebuildMenu()
            })
        }
        pets.addItem(sub("Babies", family))
        menu.addItem(sub("Pets", pets))

        let deco = NSMenu()
        for (title, kind) in [("Snow bun", "bun"), ("Little tree", "tree"), ("Lantern", "lantern"), ("Gift", "gift")] {
            deco.addItem(ActionItem("Add \(title.lowercased())") { [unowned self] in
                let m = NSEvent.mouseLocation
                let scene = scenes.first { $0.screenFrame.contains(m) } ?? scenes.first
                scene?.addDecor(kind)
            })
        }
        deco.addItem(ActionItem("Roll a snowball (push it with the pointer)") { [unowned self] in
            scenes.first?.addSnowball()
            applyPause()
        })
        deco.addItem(.separator())
        deco.addItem(header("Drag to move · right-click to remove"))
        deco.addItem(ActionItem("Clear all") { [unowned self] in scenes.forEach { $0.clearDecor() } })
        menu.addItem(sub("Decorate", deco))

        let work = NSMenu()
        work.addItem(ActionItem("Calm while I work", checked: s.calm) { [unowned self] in
            s.calm.toggle(); rebuildMenu()
        })
        work.addItem(ActionItem("Weather stays behind the active window", checked: s.behind) { [unowned self] in
            s.behind.toggle(); rebuildMenu()
        })
        work.addItem(ActionItem("Hide during calls", checked: s.hideOnCalls) { [unowned self] in
            s.hideOnCalls.toggle()
            if !s.hideOnCalls { s.quiet = false; applyPause(); applySound() }
            rebuildMenu()
        })
        let guardMenu = NSMenu()
        for (i, title) in ["Off", "A pet reminds me", "A pet closes the tab"].enumerated() {
            guardMenu.addItem(ActionItem(title, checked: s.guardMode == i) { [unowned self] in
                s.guardMode = i
                rebuildMenu()
                if i > 0, FocusGuard.geckoRunning, !FocusGuard.trusted { setUpAccess() }
            })
        }
        guardMenu.addItem(.separator())
        guardMenu.addItem(ActionItem("Sites…") { [unowned self] in
            if let v = prompt("Social media sites", "Site names separated by commas. Leave empty to go back to the built-in list.", FocusGuard.siteList) {
                FocusGuard.siteList = v.isEmpty ? FocusGuard.builtIn : v
            }
        })
        guardMenu.addItem(.separator())
        guardMenu.addItem(header("Only during a focus session"))
        guardMenu.addItem(header("Safari, Chrome, Arc, Brave, Edge: macOS asks you to allow it"))
        guardMenu.addItem(header(FocusGuard.trusted ? "Zen, Firefox: Accessibility is allowed ✓" : "Zen, Firefox: needs Accessibility"))
        if !FocusGuard.trusted {
            guardMenu.addItem(ActionItem("Set up Accessibility…") { [unowned self] in setUpAccess() })
        }
        work.addItem(.separator())
        work.addItem(sub("Social media during focus", guardMenu))
        menu.addItem(sub("While I work", work))

        let prefs = NSMenu()
        prefs.addItem(ActionItem("Ambient sound", checked: s.sound) { [unowned self] in
            s.sound.toggle(); applySound(); rebuildMenu()
        })
        prefs.addItem(ActionItem("Smooth motion (60 fps)", checked: s.smooth) { [unowned self] in
            s.smooth.toggle(); applyPause(); rebuildMenu()
        })
        prefs.addItem(ActionItem("Open at login", checked: SMAppService.mainApp.status == .enabled) { [unowned self] in
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch { NSSound.beep() }
            rebuildMenu()
        })
        prefs.addItem(.separator())
        prefs.addItem(ActionItem("Check for updates…") {
            Updates.latest { tag in
                let alert = NSAlert()
                if let tag, Updates.newer(tag, than: Updates.current) {
                    alert.messageText = "Tuft \(tag.drop { !$0.isNumber }) is available"
                    alert.informativeText = "You have \(Updates.current). Download the new Tuft.zip, quit Tuft, and replace Tuft.app in Applications. Your pets and settings are kept."
                    alert.addButton(withTitle: "Open download page")
                    alert.addButton(withTitle: "Later")
                } else if tag != nil {
                    alert.messageText = "Tuft is up to date"
                    alert.informativeText = "You have the newest version, \(Updates.current)."
                } else {
                    alert.messageText = "Could not check for updates"
                    alert.informativeText = "GitHub could not be reached. Check your connection and try again."
                }
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn, alert.buttons.count == 2 { NSWorkspace.shared.open(Updates.page) }
            }
        })
        prefs.addItem(header("Tuft \(Updates.current)"))
        menu.addItem(sub("Settings", prefs))

        menu.addItem(.separator())
        menu.addItem(ActionItem(s.paused ? "Resume" : "Pause") { [unowned self] in
            s.paused.toggle(); applyPause(); applySound(); rebuildMenu()
        })
        menu.addItem(ActionItem("Quit Tuft") { NSApp.terminate(nil) })
        statusItem.menu = menu
        refreshLiveItems()
    }

    /// A greyed line of text: a heading or a hint.
    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func sub(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}
