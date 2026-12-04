import Combine
import Foundation
import IOKit.pwr_mgt

// MARK: - Preferences

enum KeepAwakePreferences {
    static let keepDisplayOn = "keepAwakeDisplayOn"
    /// Battery level (%) at which a session ends while running on battery; 0 = never.
    static let batteryFloor = "keepAwakeBatteryFloor"
    static let stopWhenUnplugged = "keepAwakeStopWhenUnplugged"
    static let lidClosed = "keepAwakeLidClosed"

    static let batteryFloorChoices = [0, 10, 20, 30, 50]
    static let defaultBatteryFloor = 20

    static func register(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [batteryFloor: defaultBatteryFloor])
    }
}

// MARK: - Pure model

/// What the user picked; drives which chip is highlighted.
enum KeepAwakeChoice: Hashable {
    case minutes(Int)
    case indefinite
    case until

    static let presets = [15, 60, 240]

    var chipTitle: String {
        switch self {
        case .minutes(let minutes):
            return minutes < 60 ? String(localized: "\(minutes) dk") : String(localized: "\(minutes / 60) sa")
        case .indefinite: return "∞"
        case .until: return String(localized: "Saate kadar…")
        }
    }
}

struct KeepAwakeSession: Equatable {
    let choice: KeepAwakeChoice
    let startedAt: Date
    /// nil = until the user stops it.
    let endsAt: Date?
}

struct KeepAwakeOptions: Equatable {
    var keepDisplayOn = false
    var batteryFloor = KeepAwakePreferences.defaultBatteryFloor
    var stopWhenUnplugged = false
    var lidClosed = false

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        .init(keepDisplayOn: defaults.bool(forKey: KeepAwakePreferences.keepDisplayOn),
              batteryFloor: defaults.object(forKey: KeepAwakePreferences.batteryFloor) as? Int ?? KeepAwakePreferences.defaultBatteryFloor,
              stopWhenUnplugged: defaults.bool(forKey: KeepAwakePreferences.stopWhenUnplugged),
              lidClosed: defaults.bool(forKey: KeepAwakePreferences.lidClosed))
    }
}

struct KeepAwakeBatteryState: Equatable {
    var percentage: Int?
    var externalConnected: Bool
    var temperatureC: Double?
}

enum KeepAwakeStopReason: Equatable {
    case user
    case expired
    case batteryLow(Int)
    case unplugged
    case tooHot(Int)
    case failed(String)

    /// Shown under the chips after a session ended by itself; nil for a plain user stop.
    var message: String? {
        switch self {
        case .user: return nil
        case .expired: return String(localized: "Süre doldu; Mac yeniden normal enerji kurallarını izliyor.")
        case .batteryLow(let floor): return String(localized: "Pil %\(floor) seviyesine indiği için durduruldu.")
        case .unplugged: return String(localized: "Adaptör çıkarıldığı için durduruldu.")
        case .tooHot(let limit): return String(localized: "Pil \(limit) °C üstüne ısındığı için kapak kapalı çalışma durduruldu.")
        case .failed(let detail): return detail
        }
    }
}

enum KeepAwakePolicy {
    /// Lid-closed running traps heat (e.g. a Mac in a bag); above this the session ends.
    static let lidClosedHeatLimitC = 45

    static func endDate(for choice: KeepAwakeChoice, now: Date, until: Date? = nil) -> Date? {
        switch choice {
        case .minutes(let minutes): return now.addingTimeInterval(TimeInterval(minutes * 60))
        case .indefinite: return nil
        case .until: return until
        }
    }

    /// Next occurrence of the picked wall-clock time: later today, otherwise tomorrow.
    static func nextOccurrence(of time: Date, after now: Date, calendar: Calendar = .current) -> Date {
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return calendar.nextDate(after: now, matching: DateComponents(hour: parts.hour, minute: parts.minute, second: 0),
                                 matchingPolicy: .nextTime) ?? now.addingTimeInterval(24 * 60 * 60)
    }

    static func stopReason(session: KeepAwakeSession, options: KeepAwakeOptions,
                           battery: KeepAwakeBatteryState, now: Date) -> KeepAwakeStopReason? {
        if let endsAt = session.endsAt, now >= endsAt { return .expired }
        if !battery.externalConnected {
            if options.stopWhenUnplugged { return .unplugged }
            if options.batteryFloor > 0, let percentage = battery.percentage, percentage <= options.batteryFloor {
                return .batteryLow(options.batteryFloor)
            }
        }
        if options.lidClosed, let temperature = battery.temperatureC, temperature >= Double(lidClosedHeatLimitC) {
            return .tooHot(lidClosedHeatLimitC)
        }
        return nil
    }

    /// Why a session would end the moment it starts; the chips refuse to start instead.
    static func startBlock(options: KeepAwakeOptions, battery: KeepAwakeBatteryState) -> KeepAwakeStopReason? {
        let probe = KeepAwakeSession(choice: .indefinite, startedAt: .distantPast, endsAt: nil)
        return stopReason(session: probe, options: options, battery: battery, now: .distantPast)
    }

    static func remainingText(until end: Date, now: Date) -> String {
        let minutes = max(0, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
        if minutes < 60 { return String(localized: "\(minutes) dk kaldı") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? String(localized: "\(hours) sa kaldı") : String(localized: "\(hours) sa \(rest) dk kaldı")
    }
}

// MARK: - Backends

enum KeepAwakeAssertion {
    enum Kind: Equatable { case system, display }

    static func acquire(_ kind: Kind) throws -> UInt32 {
        var identifier = IOPMAssertionID(kIOPMNullAssertionID)
        let type = kind == .display ? "PreventUserIdleDisplaySleep" : "PreventUserIdleSystemSleep"
        let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 String(localized: "Healthy Battery: Uyanık tut") as CFString, &identifier)
        guard result == kIOReturnSuccess else { throw SleepAssertionError.creationFailed(result) }
        return identifier
    }

    static func release(_ identifier: UInt32) { _ = IOPMAssertionRelease(IOPMAssertionID(identifier)) }
}

/// Root side of "keep going with the lid closed". Calls block (socket, maybe an admin prompt).
struct KeepAwakeLidBackend {
    var installed: () -> Bool
    /// (disabled, allowInstall)
    var set: (Bool, Bool) throws -> Void

    static let system = KeepAwakeLidBackend(
        installed: { SystemPowerModeService.sleepControlInstalled() },
        set: { try SystemPowerModeService.setSleepDisabled($0, allowInstall: $1) })
}

// MARK: - Controller

final class KeepAwakeController: ObservableObject {
    static let shared = KeepAwakeController()

    enum LidState: Equatable {
        case off
        case needsInstall
        case ready
        case working
        case engaged
        case failed(String)
    }

    @Published private(set) var session: KeepAwakeSession?
    @Published private(set) var lastStop: KeepAwakeStopReason?
    @Published private(set) var lidState = LidState.off
    @Published private(set) var options: KeepAwakeOptions
    var isActive: Bool { session != nil }

    typealias Acquire = (KeepAwakeAssertion.Kind) throws -> UInt32
    typealias Release = (UInt32) -> Void
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> () -> Void

    private let acquire: Acquire
    private let release: Release
    private let schedule: Schedule
    private let lid: KeepAwakeLidBackend
    private let defaults: UserDefaults
    private let runRoot: (@escaping () -> Void) -> Void
    private let now: () -> Date
    private var assertion: (id: UInt32, kind: KeepAwakeAssertion.Kind)?
    private var cancelEnd: (() -> Void)?
    private var cancelRenew: (() -> Void)?
    /// The app sets this from `ProFeature.keepAwakeLocked`; a locked controller never starts a session.
    var isLocked: () -> Bool = { false }
    private var lidHeld = false
    private var lidGeneration = 0
    private var battery = KeepAwakeBatteryState(percentage: nil, externalConnected: true, temperatureC: nil)

    init(acquire: @escaping Acquire = KeepAwakeAssertion.acquire,
         release: @escaping Release = KeepAwakeAssertion.release,
         schedule: @escaping Schedule = { delay, action in
             let timer = Timer.scheduledTimer(withTimeInterval: max(0.5, delay), repeats: false) { _ in action() }
             timer.tolerance = 1
             return { timer.invalidate() }
         },
         lid: KeepAwakeLidBackend = .system,
         defaults: UserDefaults = .standard,
         runRoot: @escaping (@escaping () -> Void) -> Void = { work in
             KeepAwakeController.rootQueue.async(execute: work)
         },
         now: @escaping () -> Date = Date.init) {
        KeepAwakePreferences.register(in: defaults)
        self.acquire = acquire
        self.release = release
        self.schedule = schedule
        self.lid = lid
        self.defaults = defaults
        self.runRoot = runRoot
        self.now = now
        self.options = KeepAwakeOptions.load(defaults)
    }

    private static let rootQueue = DispatchQueue(label: "io.github.berkinefeavci.cellkeep.keepawake", qos: .userInitiated)

    // MARK: Session

    /// A chip: starts that duration; pressing the chip of the running session stops it.
    func toggle(_ choice: KeepAwakeChoice) {
        if session?.choice == choice { stop(.user); return }
        start(choice)
    }

    func start(_ choice: KeepAwakeChoice, until: Date? = nil) {
        precondition(Thread.isMainThread)
        if isLocked() { return }
        if let block = KeepAwakePolicy.startBlock(options: options, battery: battery) {
            lastStop = block
            return
        }
        let start = now()
        let end = KeepAwakePolicy.endDate(for: choice, now: start, until: until)
        if let end, end <= start { return }
        do { try holdAssertion() } catch {
            stop(.failed(error.localizedDescription))
            return
        }
        cancelEnd?()
        cancelEnd = end.map { end in schedule(end.timeIntervalSince(start)) { [weak self] in self?.evaluate() } }
        session = KeepAwakeSession(choice: choice, startedAt: start, endsAt: end)
        lastStop = nil
        syncLid()
    }

    /// Takes the assertion matching the display option, swapping a held one of the other kind.
    private func holdAssertion() throws {
        let kind: KeepAwakeAssertion.Kind = options.keepDisplayOn ? .display : .system
        guard assertion?.kind != kind else { return }
        let replacement = try acquire(kind)
        if let assertion { release(assertion.id) }
        assertion = (replacement, kind)
    }

    func stop(_ reason: KeepAwakeStopReason = .user) {
        precondition(Thread.isMainThread)
        cancelEnd?(); cancelEnd = nil
        if let assertion { release(assertion.id) }
        assertion = nil
        let wasActive = session != nil
        session = nil
        if wasActive || reason != .user { lastStop = reason }
        syncLid()
    }

    /// Battery updates and timers land here; ends the session when a rule says so.
    func update(battery: KeepAwakeBatteryState) {
        precondition(Thread.isMainThread)
        self.battery = battery
        evaluate()
    }

    private func evaluate() {
        guard let session else { return }
        if let reason = KeepAwakePolicy.stopReason(session: session, options: options, battery: battery, now: now()) {
            stop(reason)
        }
    }

    /// Releases everything synchronously; for app termination.
    func shutdown() {
        precondition(Thread.isMainThread)
        cancelEnd?(); cancelEnd = nil
        cancelRenew?(); cancelRenew = nil
        if let assertion { release(assertion.id) }
        assertion = nil
        session = nil
        if lidHeld { try? lid.set(false, false); lidHeld = false }
    }

    // MARK: Options

    func setOptions(_ change: (inout KeepAwakeOptions) -> Void) {
        precondition(Thread.isMainThread)
        var next = options
        change(&next)
        guard next != options else { return }
        defaults.set(next.keepDisplayOn, forKey: KeepAwakePreferences.keepDisplayOn)
        defaults.set(next.batteryFloor, forKey: KeepAwakePreferences.batteryFloor)
        defaults.set(next.stopWhenUnplugged, forKey: KeepAwakePreferences.stopWhenUnplugged)
        defaults.set(next.lidClosed, forKey: KeepAwakePreferences.lidClosed)
        let displayChanged = next.keepDisplayOn != options.keepDisplayOn
        options = next
        if displayChanged, session != nil {
            do { try holdAssertion() } catch { stop(.failed(error.localizedDescription)) }
        }
        evaluate()
        syncLid()
    }

    /// Lid toggle. Turning it on the first time installs the helper (one administrator prompt).
    func setLidClosed(_ enabled: Bool) {
        setOptions { $0.lidClosed = enabled }
        if enabled, !lidHeld, session == nil { refreshLidState(installIfNeeded: true) }
    }

    /// Reads whether the helper is ready; with `installIfNeeded` it installs it now.
    func refreshLidState(installIfNeeded: Bool = false) {
        lidGeneration += 1
        guard options.lidClosed else { if !lidHeld { lidState = .off }; return }
        if lidHeld { lidState = .engaged; return }
        let lid = self.lid, generation = lidGeneration
        if installIfNeeded { lidState = .working }
        runRoot { [weak self] in
            var result = LidState.ready
            if !lid.installed() {
                if installIfNeeded {
                    do { try lid.set(false, true) } catch { result = .failed(error.localizedDescription) }
                } else { result = .needsInstall }
            }
            DispatchQueue.main.async {
                // Only the latest check may set the state (an install outranks an older plain read).
                guard let self, generation == self.lidGeneration, self.options.lidClosed, !self.lidHeld else { return }
                if case .failed = self.lidState, !installIfNeeded { return }
                self.lidState = result
            }
        }
    }

    /// Holds `disablesleep` exactly while a session runs with the lid option on, renewing the lease.
    private func syncLid() {
        let want = session != nil && options.lidClosed
        if want == lidHeld {
            if !want { refreshLidState() }
            return
        }
        cancelRenew?(); cancelRenew = nil
        lidHeld = want
        lidGeneration += 1
        let lid = self.lid
        if want {
            lidState = .working
            runRoot { [weak self] in
                let error: String?
                do { try lid.set(true, true); error = nil } catch let failure { error = failure.localizedDescription }
                DispatchQueue.main.async {
                    guard let self, self.lidHeld else {
                        // Session ended while we were working: give the setting back.
                        if error == nil { self?.runRoot { try? lid.set(false, false) } }
                        return
                    }
                    if let error {
                        self.lidHeld = false
                        self.setOptions { $0.lidClosed = false }
                        self.lidGeneration += 1
                        self.lidState = .failed(error)
                        self.lastStop = .failed(String(localized: "Kapak kapalı çalışma açılamadı: \(error)"))
                    } else {
                        self.lidState = .engaged
                        self.scheduleRenewal()
                    }
                }
            }
        } else {
            lidState = options.lidClosed ? .working : .off
            runRoot { [weak self] in
                try? lid.set(false, false)
                DispatchQueue.main.async { self?.refreshLidState() }
            }
        }
    }

    private func scheduleRenewal() {
        let interval = TimeInterval(SystemPowerModeService.sleepLeaseSeconds) / 3
        cancelRenew = schedule(interval) { [weak self] in
            guard let self, self.lidHeld else { return }
            let lid = self.lid
            self.runRoot { try? lid.set(true, false) }
            self.scheduleRenewal()
        }
    }
}
