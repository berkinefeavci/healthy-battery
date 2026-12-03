import SwiftUI

/// "Uyanık tut": keeps the Mac from idle-sleeping for a chosen time, optionally with the lid closed.
/// Lives as a popover card and on the Sleep Behavior settings page.
struct KeepAwakeCard: View {
    @ObservedObject private var controller = KeepAwakeController.shared
    @State private var optionsOpen = false
    @State private var untilOpen = false
    @State private var untilTime = Date().addingTimeInterval(60 * 60)

    init(optionsOpen: Bool = false) {
        _optionsOpen = State(initialValue: optionsOpen)
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
    private let choices: [KeepAwakeChoice] = KeepAwakeChoice.presets.map { .minutes($0) } + [.indefinite]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(choices, id: \.self) { choice in chip(choice) }
                untilChip
            }
            Text(controller.lastStop?.message ?? String(localized: "Başlatmak için bir süreye tıklayın; durdurmak için yeniden tıklayın."))
                .font(.system(size: 10))
                .foregroundStyle(controller.lastStop?.message == nil ? Color.secondary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
            optionsSection
            Divider()
            lidRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { controller.refreshLidState() }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: controller.isActive ? "cup.and.saucer.fill" : "cup.and.saucer")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(controller.isActive ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text("Uyanık tut").font(.system(size: 12, weight: .semibold))
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(statusText(now: context.date))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            Spacer(minLength: 8)
            Toggle("Uyanık tut", isOn: Binding(
                get: { controller.isActive },
                set: { $0 ? controller.start(.indefinite) : controller.stop() }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(controller.isActive ? String(localized: "Uyanık tutmayı durdur") : String(localized: "Siz durdurana kadar uyanık tut"))
        }
    }

    private func statusText(now: Date) -> String {
        guard let session = controller.session else { return String(localized: "Mac normal enerji kurallarını izliyor") }
        guard let end = session.endsAt else { return String(localized: "Uyanık · siz durdurana kadar") }
        let time = end.formatted(date: Calendar.current.isDate(end, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
        return String(localized: "Uyanık · \(time) saatine kadar · \(KeepAwakePolicy.remainingText(until: end, now: now))")
    }

    // MARK: Chips

    private func chip(_ choice: KeepAwakeChoice) -> some View {
        let selected = controller.session?.choice == choice
        return Button { controller.toggle(choice) } label: {
            Text(choice.chipTitle)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(ChipButtonStyle(selected: selected, compact: true))
        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
        .accessibilityValue(selected ? String(localized: "Seçili") : "")
        .help(selected ? String(localized: "Durdur")
              : choice == .indefinite ? String(localized: "Siz durdurana kadar uyanık tut")
              : String(localized: "\(choice.chipTitle) boyunca uyanık tut"))
    }

    private var untilChip: some View {
        let selected = controller.session?.choice == .until
        return Button {
            if selected { controller.stop() } else {
                untilTime = Date().addingTimeInterval(60 * 60)
                untilOpen = true
            }
        } label: {
            Text(KeepAwakeChoice.until.chipTitle)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(ChipButtonStyle(selected: selected, compact: true))
        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
        .help(selected ? String(localized: "Durdur") : String(localized: "Seçtiğiniz saate kadar uyanık tut"))
        .popover(isPresented: $untilOpen, arrowEdge: .bottom) { untilPicker }
    }

    private var untilPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Şu saate kadar uyanık tut").font(.system(size: 12, weight: .semibold))
            DatePicker("Saat", selection: $untilTime, displayedComponents: .hourAndMinute)
                .datePickerStyle(.field)
                .labelsHidden()
            let end = KeepAwakePolicy.nextOccurrence(of: untilTime, after: Date())
            Text(Calendar.current.isDateInToday(end) ? String(localized: "Bugün") : String(localized: "Yarın"))
                .font(.system(size: 10)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("İptal") { untilOpen = false }
                Button("Başlat") {
                    controller.start(.until, until: KeepAwakePolicy.nextOccurrence(of: untilTime, after: Date()))
                    untilOpen = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 220)
    }

    // MARK: Options

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { optionsOpen.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(optionsOpen ? 90 : 0))
                    Text("Seçenekler").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(optionsOpen ? String(localized: "Açık") : String(localized: "Kapalı"))

            if optionsOpen {
                VStack(alignment: .leading, spacing: 8) {
                    optionToggle(String(localized: "Ekranı da açık tut"), isOn: controller.options.keepDisplayOn) { value in
                        controller.setOptions { $0.keepDisplayOn = value }
                    }
                    HStack {
                        Text("Pil şu seviyeye inince durdur").font(.system(size: 11))
                        Spacer()
                        Picker("Pil şu seviyeye inince durdur", selection: Binding(
                            get: { controller.options.batteryFloor },
                            set: { value in controller.setOptions { $0.batteryFloor = value } })) {
                            ForEach(KeepAwakePreferences.batteryFloorChoices, id: \.self) { floor in
                                Text(floor == 0 ? String(localized: "Hiçbir zaman") : String(localized: "%\(floor)")).tag(floor)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    optionToggle(String(localized: "Adaptör çıkınca durdur"), isOn: controller.options.stopWhenUnplugged) { value in
                        controller.setOptions { $0.stopWhenUnplugged = value }
                    }
                }
                .padding(.leading, 14)
                .transition(.opacity)
            }
        }
    }

    private func optionToggle(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 11))
            Spacer()
            Toggle(title, isOn: Binding(get: { isOn }, set: set))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
    }

    // MARK: Lid closed

    private var lidRow: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Kapak kapalıyken de çalışsın").font(.system(size: 12, weight: .medium))
                Text(lidText)
                    .font(.system(size: 10))
                    .foregroundStyle(lidFailed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if controller.lidState == .working {
                ProgressView().controlSize(.small)
            }
            Toggle("Kapak kapalıyken de çalışsın", isOn: Binding(
                get: { controller.options.lidClosed },
                set: { controller.setLidClosed($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(controller.lidState == .working)
        }
    }

    private var lidFailed: Bool {
        if case .failed = controller.lidState { return true }
        return false
    }

    private var lidText: String {
        switch controller.lidState {
        case .off:
            return String(localized: "Kapak kapanınca ekran söner, Mac çalışmaya devam eder. İlk açılışta bir kez yönetici parolası ister.")
        case .needsInstall:
            return String(localized: "Açmak için bir kez yönetici parolası gerekir.")
        case .ready:
            return controller.isActive ? String(localized: "Hazır. Parola sormadan açılıp kapanır.")
                : String(localized: "Hazır. Bir süre başlatınca devreye girer; parola sormaz.")
        case .working:
            return String(localized: "Hazırlanıyor…")
        case .engaged:
            return String(localized: "Etkin: kapak kapalıyken de Mac uyumaz. Pil \(KeepAwakePolicy.lidClosedHeatLimitC) °C'ye ısınırsa durur.")
        case .failed(let message):
            return message
        }
    }
}
