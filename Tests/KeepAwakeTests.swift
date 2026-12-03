import Foundation

@main enum KeepAwakeTests {
    static func main() {
        policy()
        controller()
        lidClosed()
        layout()
        pmsetParsing()
        print("Keep awake: policy, controller, lid-closed lease and layout checks passed.")
    }

    static let now = Date(timeIntervalSince1970: 1_000_000)

    static func policy() {
        let options = KeepAwakeOptions()
        let plugged = KeepAwakeBatteryState(percentage: 50, externalConnected: true, temperatureC: 30)
        let timed = KeepAwakeSession(choice: .minutes(15), startedAt: now, endsAt: now.addingTimeInterval(900))
        precondition(KeepAwakePolicy.endDate(for: .minutes(15), now: now) == now.addingTimeInterval(900))
        precondition(KeepAwakePolicy.endDate(for: .indefinite, now: now) == nil)
        precondition(KeepAwakePolicy.stopReason(session: timed, options: options, battery: plugged, now: now.addingTimeInterval(899)) == nil)
        precondition(KeepAwakePolicy.stopReason(session: timed, options: options, battery: plugged, now: now.addingTimeInterval(900)) == .expired)

        // Battery floor only applies on battery power.
        var onBattery = KeepAwakeBatteryState(percentage: 20, externalConnected: false, temperatureC: 30)
        let forever = KeepAwakeSession(choice: .indefinite, startedAt: now, endsAt: nil)
        precondition(KeepAwakePolicy.stopReason(session: forever, options: options, battery: onBattery, now: now) == .batteryLow(20))
        onBattery.percentage = 21
        precondition(KeepAwakePolicy.stopReason(session: forever, options: options, battery: onBattery, now: now) == nil)
        var noFloor = options; noFloor.batteryFloor = 0
        onBattery.percentage = 3
        precondition(KeepAwakePolicy.stopReason(session: forever, options: noFloor, battery: onBattery, now: now) == nil)
        precondition(KeepAwakePolicy.stopReason(session: forever, options: options,
                                                battery: .init(percentage: 5, externalConnected: true, temperatureC: nil), now: now) == nil)
        var unplug = options; unplug.stopWhenUnplugged = true
        precondition(KeepAwakePolicy.stopReason(session: forever, options: unplug, battery: .init(percentage: 90, externalConnected: false, temperatureC: nil), now: now) == .unplugged)

        // Heat limit only matters with the lid option on.
        let hot = KeepAwakeBatteryState(percentage: 80, externalConnected: true, temperatureC: 45)
        precondition(KeepAwakePolicy.stopReason(session: forever, options: options, battery: hot, now: now) == nil)
        var lid = options; lid.lidClosed = true
        precondition(KeepAwakePolicy.stopReason(session: forever, options: lid, battery: hot, now: now) == .tooHot(45))
        precondition(KeepAwakePolicy.startBlock(options: lid, battery: hot) == .tooHot(45))

        // "Until…" picks the next occurrence of the wall-clock time.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let noon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 12, minute: 0))!
        let at1430 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 14, minute: 30))!
        let at0900 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 9, minute: 0))!
        precondition(KeepAwakePolicy.nextOccurrence(of: at1430, after: noon, calendar: calendar)
                     == calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 14, minute: 30)))
        precondition(KeepAwakePolicy.nextOccurrence(of: at0900, after: noon, calendar: calendar)
                     == calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9, minute: 0)))
    }

    final class Harness {
        var clock = KeepAwakeTests.now
        var acquired: [KeepAwakeAssertion.Kind] = []
        var released: [UInt32] = []
        var scheduled: [(TimeInterval, () -> Void, Bool)] = []
        var lidCalls: [(Bool, Bool)] = []
        var lidInstalled = true
        var lidFails = false
        let defaults: UserDefaults
        lazy var controller = KeepAwakeController(
            acquire: { [unowned self] kind in self.acquired.append(kind); return UInt32(self.acquired.count) },
            release: { [unowned self] in self.released.append($0) },
            schedule: { [unowned self] delay, action in
                let index = self.scheduled.count
                self.scheduled.append((delay, action, false))
                return { [unowned self] in self.scheduled[index].2 = true }
            },
            lid: KeepAwakeLidBackend(installed: { [unowned self] in self.lidInstalled },
                                     set: { [unowned self] on, install in
                                         self.lidCalls.append((on, install))
                                         if self.lidFails { throw SystemPowerModeService.WriteError.cancelled }
                                         self.lidInstalled = true
                                     }),
            defaults: defaults,
            runRoot: { $0() },
            now: { [unowned self] in self.clock })

        init() {
            let suite = "keep-awake-tests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
        }

        /// Runs main-queue hops the controller made (runRoot is synchronous here).
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    static func controller() {
        let h = Harness()
        let c = h.controller
        precondition(!c.isActive && c.options.batteryFloor == 20)

        c.toggle(.minutes(30))
        precondition(c.isActive && h.acquired == [.system] && c.session?.endsAt == now.addingTimeInterval(1800))
        precondition(h.scheduled.count == 1 && h.scheduled[0].0 == 1800)

        // Another chip switches without a second assertion; the same chip again stops.
        c.toggle(.minutes(60))
        precondition(h.acquired == [.system] && h.scheduled[0].2 && c.session?.choice == .minutes(60))
        c.toggle(.minutes(60))
        precondition(!c.isActive && h.released == [1] && c.lastStop == .user && c.lastStop?.message == nil)

        // Display option swaps the held assertion kind and keeps the end time.
        c.start(.minutes(15))
        let end = c.session?.endsAt
        h.clock = now.addingTimeInterval(60)
        c.setOptions { $0.keepDisplayOn = true }
        precondition(h.acquired == [.system, .system, .display] && h.released == [1, 2] && c.session?.endsAt == end)
        precondition(h.defaults.bool(forKey: KeepAwakePreferences.keepDisplayOn))

        // Timer firing after the end stops the session.
        h.clock = now.addingTimeInterval(15 * 60)
        h.scheduled.last!.1()
        precondition(!c.isActive && c.lastStop == .expired && h.released == [1, 2, 3])

        // Battery floor ends an indefinite session on battery, and refuses to start below it.
        c.start(.indefinite)
        c.update(battery: .init(percentage: 30, externalConnected: false, temperatureC: nil))
        precondition(c.isActive)
        c.update(battery: .init(percentage: 20, externalConnected: false, temperatureC: nil))
        precondition(!c.isActive && c.lastStop == .batteryLow(20))
        c.start(.minutes(15))
        precondition(!c.isActive && c.lastStop == .batteryLow(20))
        c.update(battery: .init(percentage: 20, externalConnected: true, temperatureC: nil))
        c.start(.until, until: h.clock.addingTimeInterval(-1))
        precondition(!c.isActive, "an end time in the past does not start")
        c.start(.until, until: h.clock.addingTimeInterval(3600))
        precondition(c.isActive && c.session?.choice == .until)
        c.shutdown()
        precondition(!c.isActive)
    }

    static func lidClosed() {
        let h = Harness()
        let c = h.controller
        // Option alone does not hold disablesleep; it installs/checks the helper.
        h.lidInstalled = false
        c.setLidClosed(true)
        h.drain()
        precondition(h.lidCalls.count == 1 && h.lidCalls[0] == (false, true) && c.lidState == .ready)

        // A session with the option holds it and renews the lease.
        h.lidCalls = []
        c.start(.indefinite)
        h.drain()
        precondition(h.lidCalls.count == 1 && h.lidCalls[0] == (true, true) && c.lidState == .engaged)
        let renewal = h.scheduled.last!
        precondition(renewal.0 == 60)
        renewal.1()
        precondition(h.lidCalls.count == 2 && h.lidCalls[1] == (true, false))

        // Heat ends the session and gives sleep back.
        c.update(battery: .init(percentage: 80, externalConnected: true, temperatureC: 46))
        h.drain()
        precondition(!c.isActive && c.lastStop == .tooHot(45))
        precondition(h.lidCalls.last! == (false, false) && h.scheduled.last!.2, "renewal cancelled, sleep restored")

        // Turning the option off mid-session releases it; shutdown releases synchronously.
        c.update(battery: .init(percentage: 80, externalConnected: true, temperatureC: 30))
        c.start(.minutes(30))
        h.drain()
        precondition(c.lidState == .engaged)
        c.setLidClosed(false)
        h.drain()
        precondition(h.lidCalls.last! == (false, false) && c.lidState == .off && c.isActive)
        c.setLidClosed(true)
        h.drain()
        precondition(c.lidState == .engaged)
        h.lidCalls = []
        c.shutdown()
        precondition(h.lidCalls.count == 1 && h.lidCalls[0] == (false, false))

        // A refused install turns the option back off and explains why; the session keeps running.
        let f = Harness()
        f.lidInstalled = false
        f.lidFails = true
        f.controller.start(.indefinite)
        f.controller.setLidClosed(true)
        f.drain()
        precondition(!f.controller.options.lidClosed && f.controller.isActive)
        if case .failed = f.controller.lastStop {} else { preconditionFailure("failure is shown") }
    }

    static func layout() {
        precondition(PopoverLayout.defaults.map(\.widget).prefix(2) == [.statusExplanation, .keepAwake])
        precondition(PanelWidget.keepAwake.supportedSizes == [.wide] && !PanelWidget.keepAwake.isChart)
        let saved = try! PopoverLayout.encode([PlacedWidget(.powerFlow), PlacedWidget(.statusExplanation), PlacedWidget(.chartLevel, size: .square)])
        let updated = PopoverLayout.introducing(.keepAwake, after: .statusExplanation, into: saved)!
        let items = PopoverLayout.decode(updated, legacy: []).items
        precondition(items.map(\.widget) == [.powerFlow, .statusExplanation, .keepAwake, .chartLevel] && items[3].size == .square)
        precondition(PopoverLayout.introducing(.keepAwake, after: .statusExplanation, into: updated) == nil, "only once")
        precondition(PopoverLayout.introducing(.keepAwake, after: .statusExplanation, into: Data()) == nil)
        precondition(PopoverLayout.introducing(.keepAwake, after: .statusExplanation, into: Data("junk".utf8)) == nil)
        let noStatus = try! PopoverLayout.encode([PlacedWidget(.powerFlow)])
        precondition(PopoverLayout.decode(PopoverLayout.introducing(.keepAwake, after: .statusExplanation, into: noStatus)!, legacy: []).items.first?.widget == .keepAwake)
    }

    static func pmsetParsing() {
        let sample = "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n standby              1\n"
        precondition(SystemPowerModeService.parseSleepDisabled(sample) == true)
        precondition(SystemPowerModeService.parseSleepDisabled(sample.replacingOccurrences(of: "\t\t1", with: "\t\t0")) == false)
        precondition(SystemPowerModeService.parseSleepDisabled("Currently in use:\n standby 1\n") == nil)
    }
}
