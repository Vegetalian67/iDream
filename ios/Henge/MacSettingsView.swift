import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One Mac: what it has, and what can be done with it.
struct MacSettingsView: View {
    @AppStorage(CameraForwarder.qualityKey) private var cameraQuality = "1080p"
    @State private var customWidthText = ""
    @State private var customHeightText = ""
    @Environment(\.locale) private var interfaceLocale
    private enum ManageDialog {
        case confirmEject
        case confirmDelete
        case confirmExpandDisk
    }

    private let apfsResizeCommand = "sudo diskutil apfs resizeContainer disk0s2 0"

    @ObservedObject private var machines = Machines.shared
    @Environment(\.dismiss) private var dismiss
    @State private var mac: VirtualMac
    @State private var targetDiskGB: Int
    @State private var activeDialog: ManageDialog?
    @State private var movingExport = false
    @State private var pickingReconnect = false
    @State private var removed = false
    @State private var copiedResizeCommand = false

    init(mac: VirtualMac) {
        var initialMac = mac
        _ = initialMac.ensureHardwareIdentity()
        _mac = State(initialValue: initialMac)
        let stepped = ((mac.diskGB / 16) + 1) * 16
        let minNext = min(512, max(64, stepped))
        let suggested = min(512, max(minNext, mac.diskGB + 64))
        _targetDiskGB = State(initialValue: suggested)
    }

    private var hardwareLocked: Bool {
        machines.deleting != nil || machines.moving != nil || machines.resizing != nil || Machines.isVMRunning
    }

    private var minExpandableGB: Int {
        let stepped = ((mac.diskGB / 16) + 1) * 16
        return min(512, max(64, stepped))
    }

    private var quickDiskChoicesGB: [Int] {
        [128, 256, 512].filter { $0 > mac.diskGB }
    }

    private var dialogTitle: String {
        switch activeDialog {
        case .confirmEject:
            return L10n.format("Safely eject \"%@\"?", String(describing: mac.name))
        case .confirmDelete:
            return mac.isExternal ? L10n.format("Permanently delete \"%@\" from SSD?", String(describing: mac.name)) : L10n.format("Delete \"%@\"?", String(describing: mac.name))
        case .confirmExpandDisk:
            return L10n.format("Expand \"%@\" disk to %@ GB?", String(describing: mac.name), String(describing: targetDiskGB))
        case .none:
            return ""
        }
    }

    var body: some View {
        let _ = interfaceLocale
        ScrollView {
            VStack(spacing: 0) {
                if let notice = machines.statusNotice {
                    VStack(alignment: .leading, spacing: 10) {
                        Button { machines.statusNotice = nil } label: {
                            HStack(spacing: 11) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Desk.good)
                                Text(L10n.text(notice))
                                    .font(.system(size: 15))
                                    .foregroundStyle(Desk.text)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                Text(L10n.text("OK"))
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Desk.accentLight)
                            }
                        }
                        .buttonStyle(.plain)

                        if notice.contains("diskutil apfs resizeContainer") {
                            resizeCommandBox
                        }
                    }
                    .padding(14)
                    .deskCard()
                    .padding(.top, 12)
                }

                if let err = machines.lastError {
                    Button { machines.lastError = nil } label: {
                        NoticeRow(symbol: "exclamationmark.triangle.fill", text: err, trailing: L10n.text("Dismiss"), tint: Desk.bad)
                    }
                    .padding(.top, 12)
                }

                if Machines.isVMRunning {
                    NoticeRow(symbol: "info.circle.fill", text: L10n.text("VM is currently running. Shut down first to adjust RAM, CPU, or storage settings."), trailing: nil, tint: Desk.warn)
                        .padding(.top, 12)
                }

                DeskHeading(L10n.text("Name"))
                TextField(L10n.text("Name"), text: $mac.name)
                    .font(.system(size: 16))
                    .submitLabel(.done)
                    .disabled(machines.deleting != nil || machines.moving != nil || machines.resizing != nil)
                    .padding(.horizontal, 17)
                    .padding(.vertical, 14)
                    .deskCard()
                    .onSubmit(save)

                if mac.isExternal {
                    DeskHeading(L10n.text("Portable SSD Auto-Adapt"))
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(L10n.format("Auto-adapt RAM & display to this %@", String(describing: Device.name)), isOn: Binding(
                            get: { mac.adaptsToHost },
                            set: {
                                mac.autoAdaptToHost = $0
                                save()
                            }
                        ))
                        .font(.system(size: 16))
                        .disabled(hardwareLocked)
                        Text(L10n.format("When enabled, boots using this %@'s detected RAM (%@), %@ cores, and full screen. RAM is not strictly reserved for iOS; high allocations show a warning.", String(describing: Device.name), String(describing: GuestRAMBudget.text(Device.adaptiveGuestRAMMB)), String(describing: Device.maxSafeCPUs)))
                            .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    }
                    .padding(17)
                    .deskCard()
                }

                DeskHeading(L10n.text("Memory"))
                VStack(alignment: .leading, spacing: 12) {
                    let currentRAMMB = min(
                        max(Device.memoryChoicesMB.lowerBound, mac.adaptsToHost ? mac.effectiveRAMMB : mac.ramMB),
                        Device.memoryChoicesMB.upperBound
                    )
                    HStack(alignment: .firstTextBaseline) {
                        Text(mac.adaptsToHost ? L10n.format("Auto · %@", String(describing: GuestRAMBudget.text(currentRAMMB))) : GuestRAMBudget.text(currentRAMMB))
                            .font(.system(size: 26, weight: .bold))
                        Spacer()
                        Text(Entitlements.increasedMemory ? L10n.text("Max memory active") : L10n.text("Max memory not unlocked"))
                            .font(.system(size: 13))
                            .foregroundStyle(Entitlements.increasedMemory ? Desk.dim : Desk.warn)
                            .multilineTextAlignment(.trailing)
                    }
                    Stepper(
                        L10n.text("Memory Capacity"),
                        value: Binding(
                            get: { currentRAMMB },
                            set: { newMB in
                                mac.overrideRAMMB(newMB)
                                save()
                            }
                        ),
                        in: Device.memoryChoicesMB,
                        step: GuestRAMBudget.stepMB
                    )
                    .font(.system(size: 16))
                    .disabled(hardwareLocked)

                    HStack(spacing: 8) {
                        ForEach(Device.quickRAMChoicesGB, id: \.self) { gb in
                            let selected = !mac.adaptsToHost && mac.ramMB == gb * 1024
                            Button("\(gb) GB") {
                                mac.overrideRAMMB(gb * 1024)
                                save()
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                            .foregroundStyle(selected ? Color.white : Desk.text)
                            .disabled(hardwareLocked)
                        }
                    }

                    Button {
                        mac.overrideRAMMB(Device.adaptiveGuestRAMMB)
                        save()
                    } label: {
                        Label(
                            Device.memoryBudget.physicalRAMMB > Device.memoryChoicesMB.upperBound
                                ? L10n.text("Allocate Max Limit (16 GB)")
                                : L10n.format("Allocate All Physical RAM (%@)", String(describing: GuestRAMBudget.text(Device.adaptiveGuestRAMMB))),
                            systemImage: "memorychip.fill"
                        )
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                    }
                    .disabled(hardwareLocked)

                    MemoryStatusView(ramMB: currentRAMMB)

                    Button {
                        MoreRamCoordinator.shared.showSheet = true
                    } label: {
                        Label(
                            Entitlements.increasedMemory ? L10n.text("Max Memory Active · View Status") : L10n.text("Unlock Max Memory…"),
                            systemImage: "memorychip"
                        )
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Entitlements.increasedMemory ? Desk.accentLight : Desk.warn)
                    }
                }
                .padding(17)
                .deskCard()

                DeskHeading(L10n.text("Processor"))
                VStack(alignment: .leading, spacing: 12) {
                    let currentCPUs = mac.effectiveCPUs
                    Stepper(
                        value: Binding(
                            get: { currentCPUs },
                            set: { newCPUs in
                                mac.overrideCPUCount(max(1, min(Device.maxCPUCount, newCPUs)))
                                save()
                            }
                        ),
                        in: 1...Device.maxCPUCount
                    ) {
                        HStack {
                            Text(L10n.text("CPU Cores")).font(.system(size: 16))
                            Spacer()
                            Text(mac.adaptsToHost ? L10n.format("Auto · %@ Cores", String(describing: currentCPUs)) : L10n.format("%@ Cores", String(describing: currentCPUs)))
                                .font(.system(size: 16, weight: .semibold))
                        }
                    }
                    .disabled(hardwareLocked)

                    HStack(spacing: 8) {
                        ForEach(Device.quickCPUChoices, id: \.self) { count in
                            let selected = !mac.adaptsToHost && currentCPUs == count
                            Button(L10n.format("%@ Cores", String(describing: count))) {
                                mac.overrideCPUCount(count)
                                save()
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                            .foregroundStyle(selected ? Color.white : Desk.text)
                            .disabled(hardwareLocked)
                        }
                    }

                    Text(L10n.format("Per-Mac setting (this %@ supports up to %@ cores). Adjust while shut down; applies on next boot.", String(describing: Device.name), String(describing: Device.maxCPUCount)))
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                }
                .padding(17)
                .deskCard()

                DeskHeading(L10n.text("Mac Hardware Identity"))
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        ForEach(MacHardwareIdentity.presets) { preset in
                            let selected = mac.resolvedModelID == preset.modelID && mac.resolvedProductName == preset.productName
                            Button(preset.title) {
                                mac.hardwareProductName = preset.productName
                                mac.hardwareModelID = preset.modelID
                                mac.hardwareBoardID = preset.boardID
                                mac.hardwareChipName = preset.chipName
                                if (mac.hardwareSerial ?? "").isEmpty || (mac.hardwareMLB ?? "").isEmpty || (mac.hardwareMacAddress ?? "").isEmpty {
                                    mac.regenerateHardwareIdentity(resetECID: false)
                                } else {
                                    mac.hardwareMLB = MacHardwareIdentity.generateMLB(boardID: preset.boardID)
                                }
                                save()
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                            .foregroundStyle(selected ? Color.white : Desk.text)
                            .disabled(hardwareLocked)
                        }
                    }

                    identityField(
                        title: L10n.text("Model Name"),
                        text: Binding(
                            get: { mac.hardwareProductName ?? MacHardwareIdentity.defaultProductName },
                            set: { mac.hardwareProductName = String($0.prefix(23)); save() }
                        ),
                        monospaced: false
                    )

                    HStack(spacing: 10) {
                        identityField(
                            title: L10n.text("Model ID"),
                            text: Binding(
                                get: { mac.hardwareModelID ?? MacHardwareIdentity.defaultModelID },
                                set: { mac.hardwareModelID = String($0.prefix(13)); save() }
                            ),
                            monospaced: true
                        )
                        identityField(
                            title: L10n.text("Board ID"),
                            text: Binding(
                                get: { mac.hardwareBoardID ?? MacHardwareIdentity.defaultBoardID },
                                set: { mac.hardwareBoardID = String($0.prefix(16)); save() }
                            ),
                            monospaced: true
                        )
                    }

                    identityField(
                        title: L10n.text("Processor / Chip"),
                        text: Binding(
                            get: { mac.hardwareChipName ?? MacHardwareIdentity.defaultChipName },
                            set: { mac.hardwareChipName = String($0.prefix(31)); save() }
                        ),
                        monospaced: false
                    )

                    identityField(
                        title: L10n.text("Serial Number"),
                        text: Binding(
                            get: { mac.hardwareSerial ?? mac.resolvedSerial },
                            set: { mac.hardwareSerial = String($0.uppercased().prefix(20)); save() }
                        ),
                        monospaced: true
                    )

                    identityField(
                        title: L10n.text("Board Serial (MLB)"),
                        text: Binding(
                            get: { mac.hardwareMLB ?? mac.resolvedMLB },
                            set: { mac.hardwareMLB = String($0.uppercased().prefix(24)); save() }
                        ),
                        monospaced: true
                    )

                    identityField(
                        title: L10n.text("Ethernet MAC (en0)"),
                        text: Binding(
                            get: { mac.hardwareMacAddress ?? mac.resolvedMacAddress },
                            set: { mac.hardwareMacAddress = String($0.uppercased().prefix(17)); save() }
                        ),
                        monospaced: true
                    )

                    HStack {
                        Text(L10n.text("ECID (Boot Signature)"))
                            .font(.system(size: 13))
                            .foregroundStyle(Desk.dim)
                        Spacer()
                        Text(mac.formattedECID)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Desk.text)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 2)

                    divider.padding(.vertical, 2)

                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        mac.regenerateHardwareIdentity(resetECID: false)
                        save()
                    } label: {
                        Label(L10n.text("Regenerate Serial, MLB & MAC"), systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Desk.accentLight)
                    }
                    .disabled(hardwareLocked)

                    Button {
                        let cmd = "sudo nvram 4D1EDE05-38C7-4A6A-9CC6-4BCCA8B38C14:MLB=\(mac.resolvedMLB)"
                        UIPasteboard.general.string = cmd
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Label(L10n.text("Copy NVRAM MLB Command"), systemImage: "doc.on.doc")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Desk.dim)
                    }

                    Text(L10n.text("Generates persistent Apple Silicon hardware identifiers (Model Name max 23 chars) and replaces virtual MAC addresses. ECID stays locked to your installed auxiliary storage so macOS continues booting normally."))
                        .font(.system(size: 13))
                        .foregroundStyle(Desk.dim)
                }
                .padding(17)
                .deskCard()

                DeskHeading("Apple Account")
                VStack(alignment: .leading, spacing: 8) {
                    if let identity = mac.softwareIdentity {
                        Text(identity.serial).font(.system(size: 15, design: .monospaced))
                        Text("\(identity.mlb)  ·  \(identity.mac)")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Desk.dim)
                        Text("This Mac keeps its own software identity (Macmini8,1) for Apple Account sign-in. iMessage and FaceTime are not supported yet, and Instant Resume is unavailable. Applies the next time this Mac starts cold.")
                            .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    } else {
                        Text("Adds the software identity (serial, board serial and MAC) macOS needs to sign in to an Apple Account. Experimental: it is applied the next time this Mac starts cold; if macOS still refuses, install the release again with compatibility on.")
                            .font(.system(size: 13)).foregroundStyle(Desk.dim)
                        Button("Add a software identity") {
                            mac.softwareIdentity = SoftwareIdentity.make()
                            save()
                        }
                        .disabled(hardwareLocked)
                    }
                }
                .padding(17)
                .deskCard()

                if true {
                    DeskHeading(L10n.text("Camera"))
                    VStack(alignment: .leading, spacing: 10) {
                        Picker(L10n.text("Camera Quality"), selection: $cameraQuality) {
                            Text("480p").tag("480p")
                            Text("720p").tag("720p")
                            Text("1080p").tag("1080p")
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: cameraQuality) { _ in
                            CameraForwarder.shared.restartIfRunning()
                        }
                        Text(L10n.text("Front UVC webcam capture quality passed to macOS (480p, 720p, or 1080p Full HD)."))
                            .font(.system(size: 13))
                            .foregroundStyle(Desk.dim)
                    }
                    .padding(17)
                    .deskCard()

                    DeskHeading(L10n.text("Display"))
                    VStack(alignment: .leading, spacing: 14) {
                        if mac.adaptsToHost {
                            if Device.isPad {
                                Toggle(L10n.text("Retina High Resolution"), isOn: Binding(get: { mac.isRetina }, set: { mac.retina = $0; save() }))
                                    .font(.system(size: 16))
                                    .disabled(machines.deleting != nil || machines.moving != nil || machines.resizing != nil)
                            }
                            Text(L10n.format("Auto-configured for this %@ at %@ × %@. Turn off \"Portable SSD Auto-Adapt\" above to choose manual presets or custom resolution. Applies on next boot.", String(describing: Device.name), String(describing: mac.screen.width), String(describing: mac.screen.height)))
                                .font(.system(size: 13)).foregroundStyle(Desk.dim)
                        } else {
                            let resolutionGroups: [(String, [(String, Int, Int)])] = [
                                ("iPad Pro 13″ (M5)", [("100%", 2752, 2064), ("60%", 1652, 1238), ("50%", 1376, 1032)]),
                                ("iPad Pro 11″ (M5)", [("100%", 2420, 1668), ("60%", 1452, 1002), ("50%", 1210, 834)]),
                                ("iPad mini (A20 Pro)", [("100%", 2316, 1512), ("60%", 1390, 908), ("50%", 1158, 756)]),
                                ("iPhone Duo (Unfolded)", [("100%", 2670, 1878), ("60%", 1602, 1128), ("50%", 1336, 940)]),
                                ("iPhone 18 Pro", [("100%", 2622, 1206), ("60%", 1574, 724), ("50%", 1312, 604)]),
                                ("iPhone 18 Pro Max", [("100%", 2868, 1320), ("60%", 1720, 792), ("50%", 1434, 660)])
                            ]

                            ForEach(resolutionGroups, id: \.0) { group in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(group.0)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Desk.dim)
                                    HStack(spacing: 8) {
                                        ForEach(group.1, id: \.0) { step in
                                            let isMatch = !mac.isRetina && mac.screen.width == step.1 && mac.screen.height == step.2
                                            Button {
                                                mac.retina = false
                                                mac.screenWidth = step.1
                                                mac.screenHeight = step.2
                                                customWidthText = "\(step.1)"
                                                customHeightText = "\(step.2)"
                                                save()
                                            } label: {
                                                VStack(spacing: 2) {
                                                    Text(step.0)
                                                        .font(.system(size: 12, weight: .bold))
                                                    Text("\(step.1)×\(step.2)")
                                                        .font(.system(size: 11, design: .monospaced))
                                                }
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 8)
                                                .background(isMatch ? Desk.accent : Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                .foregroundStyle(isMatch ? Color.white : Desk.text)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(machines.deleting != nil || machines.moving != nil || machines.resizing != nil)
                                        }
                                    }
                                }
                            }

                            divider.padding(.vertical, 2)

                            VStack(alignment: .leading, spacing: 6) {
                                Text(L10n.text("Custom Resolution"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Desk.dim)
                                HStack(spacing: 8) {
                                    TextField("Width", text: $customWidthText)
                                        .keyboardType(.numberPad)
                                        .font(.system(size: 14, design: .monospaced))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    Text("×")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Desk.dim)
                                    TextField("Height", text: $customHeightText)
                                        .keyboardType(.numberPad)
                                        .font(.system(size: 14, design: .monospaced))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(Desk.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    Button(L10n.text("Apply")) {
                                        if let w = Int(customWidthText.trimmingCharacters(in: .whitespaces)),
                                           let h = Int(customHeightText.trimmingCharacters(in: .whitespaces)),
                                           w >= 640, w <= 5120, h >= 480, h <= 3200 {
                                            mac.retina = false
                                            mac.screenWidth = w
                                            mac.screenHeight = h
                                            save()
                                        }
                                    }
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Desk.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .foregroundStyle(Color.white)
                                    .disabled(machines.deleting != nil || machines.moving != nil || machines.resizing != nil)
                                }
                            }
                            .onAppear {
                                if customWidthText.isEmpty { customWidthText = "\(mac.screen.width)" }
                                if customHeightText.isEmpty { customHeightText = "\(mac.screen.height)" }
                            }

                            Text(L10n.format("Active resolution: %@ × %@. Applies on next boot.", String(describing: mac.screen.width), String(describing: mac.screen.height)))
                                .font(.system(size: 13)).foregroundStyle(Desk.dim)
                        }
                    }
                    .padding(17)
                    .deskCard()
                }

                DeskHeading(L10n.text("Storage Location"))
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Text(mac.isExternal ? L10n.format("External SSD (%@)", String(describing: mac.externalDriveName ?? L10n.text("External Drive"))) : L10n.format("Stored locally on this %@", String(describing: Device.name)))
                            .font(.system(size: 15, weight: .semibold))
                        Spacer()
                        if mac.isExternal {
                            Text(mac.isAvailable ? L10n.text("Connected") : L10n.text("Disconnected"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(mac.isAvailable ? Desk.good : Desk.bad)
                        }
                    }
                    if mac.isAvailable {
                        HStack {
                            Text(L10n.format("Used %@", String(describing: ByteText.string(UInt64(max(mac.bytesUsed, 0)))))).font(.system(size: 16))
                            Spacer()
                            Text(L10n.format("Limit %@", String(describing: ByteText.string(UInt64(max(mac.diskBytes, 0)))))).font(.system(size: 16)).foregroundStyle(Desk.dim)
                        }
                        DeskBar(fraction: Double(mac.bytesUsed) / Double(max(mac.diskBytes, 1)))

                        divider.padding(.vertical, 2)

                        if mac.diskGB >= 512 {
                            Text(L10n.text("Maximum virtual disk capacity (512 GB) reached."))
                                .font(.system(size: 13))
                                .foregroundStyle(Desk.dim)
                        } else if let resizingName = machines.resizing {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(L10n.format("Expanding \"%@\" disk…", String(describing: resizingName)))
                                    .font(.system(size: 14))
                                    .foregroundStyle(Desk.dim)
                            }
                        } else {
                            let safeTarget = min(512, max(minExpandableGB, targetDiskGB))
                            if minExpandableGB < 512 {
                                Stepper(
                                    value: Binding(
                                        get: { safeTarget },
                                        set: { targetDiskGB = $0 }
                                    ),
                                    in: minExpandableGB...512,
                                    step: 16
                                ) {
                                    HStack {
                                        Text(L10n.text("Target Disk Size")).font(.system(size: 15))
                                        Spacer()
                                        Text("\(safeTarget) GB")
                                            .font(.system(size: 15, weight: .semibold))
                                    }
                                }
                                .disabled(hardwareLocked)
                            } else {
                                HStack {
                                    Text(L10n.text("Target Disk Size")).font(.system(size: 15))
                                    Spacer()
                                    Text("512 GB").font(.system(size: 15, weight: .semibold))
                                }
                            }

                            if !quickDiskChoicesGB.isEmpty {
                                HStack(spacing: 8) {
                                    ForEach(quickDiskChoicesGB, id: \.self) { gb in
                                        let selected = safeTarget == gb
                                        Button("\(gb) GB") {
                                            targetDiskGB = gb
                                        }
                                        .font(.system(size: 13, weight: .semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(selected ? Desk.accent : Desk.raised.opacity(0.6), in: Capsule())
                                        .foregroundStyle(selected ? Color.white : Desk.text)
                                        .disabled(hardwareLocked)
                                    }
                                }
                            }

                            Button {
                                targetDiskGB = safeTarget
                                activeDialog = .confirmExpandDisk
                            } label: {
                                Label(
                                    L10n.format("Expand Virtual Disk to %@ GB…", String(describing: safeTarget)),
                                    systemImage: "arrow.up.left.and.arrow.down.right"
                                )
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Desk.accentLight)
                            }
                            .disabled(hardwareLocked || safeTarget <= mac.diskGB)

                            Text(L10n.text("Expands disk.img up to 512 GB while shut down. Afterward, boot macOS and run this command in Terminal to claim the added space:"))
                                .font(.system(size: 13))
                                .foregroundStyle(Desk.dim)

                            resizeCommandBox
                        }

                        if let movingName = machines.moving {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L10n.format("Moving \"%@\"… %@%% (keep iDream open)", String(describing: movingName), String(describing: Int(machines.moved * 100))))
                                    .font(.system(size: 13))
                                    .foregroundStyle(Desk.dim)
                                DeskBar(fraction: machines.moved)
                            }
                            .padding(.top, 4)
                        } else if mac.isExternal {
                            Button(L10n.format("Move back to this %@'s local storage", String(describing: Device.name))) {
                                save()
                                machines.moveStorage(mac, toExternal: false) { updated in
                                    mac = updated
                                }
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Desk.accentLight)
                            .disabled(machines.isBusy || Machines.isVMRunning)
                            .padding(.top, 4)
                        } else if ExternalInstallStorage.shared.isConfigured && ExternalInstallStorage.shared.isConnected {
                            Button(L10n.format("Move to External SSD (%@)", String(describing: ExternalInstallStorage.shared.configuredName ?? L10n.text("External Drive")))) {
                                save()
                                machines.moveStorage(mac, toExternal: true) { updated in
                                    mac = updated
                                }
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Desk.accentLight)
                            .disabled(machines.isBusy || Machines.isVMRunning)
                            .padding(.top, 4)
                        }
                    } else {
                        Text(L10n.format("Connect \"%@\" to read the disk, or tap below to relink the folder.", String(describing: mac.externalDriveName ?? L10n.text("External Drive"))))
                            .font(.system(size: 13))
                            .foregroundStyle(Desk.bad)
                        Button(L10n.text("Relink External SSD Folder…")) {
                            pickingReconnect = true
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                    }
                    if mac.isExternal {
                        Text(L10n.text("Before unplugging a USB-C external SSD, shut down macOS and tap \"Safe Eject\" below to prevent disk corruption."))
                            .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    }
                }
                .padding(17)
                .deskCard()

                DeskHeading(L10n.text("Manage & Eject"))
                manage
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .deskColumn()
        }
        .background(Desk.page)
        .navigationTitle(mac.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: save)
        .fileImporter(isPresented: $pickingReconnect, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result {
                if machines.reconnectExternal(mac, to: url),
                   let updated = machines.all.first(where: { $0.id == mac.id }) {
                    mac = updated
                }
            }
        }
        .fileMover(isPresented: $movingExport, file: machines.lastExport) { result in
            switch result {
            case .success: machines.lastExport = nil
            case .failure(let error): machines.lastError = error.localizedDescription
            }
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
            titleVisibility: .visible,
            presenting: activeDialog
        ) { dialog in
            switch dialog {
            case .confirmEject:
                Button(L10n.text("Safe Eject (Preserve SSD Data)")) {
                    if machines.ejectExternalMac(mac.id) {
                        removed = true
                        dismiss()
                    }
                }
            case .confirmDelete:
                Button(mac.isExternal ? L10n.format("Permanently Delete from SSD (%@)", String(describing: ByteText.string(UInt64(max(mac.bytesUsed, 0))))) : L10n.text("Permanently Delete"), role: .destructive) {
                    machines.deleteMacAsync(mac.id, deleteExternalFiles: true) { ok in
                        if ok {
                            removed = true
                            dismiss()
                        }
                    }
                }
            case .confirmExpandDisk:
                Button(L10n.format("Expand to %@ GB", String(describing: targetDiskGB))) {
                    save()
                    machines.expandDisk(mac, toGB: targetDiskGB) { updated in
                        mac = updated
                        let next = min(512, ((updated.diskGB / 16) + 1) * 16)
                        targetDiskGB = max(next, min(512, updated.diskGB + 64))
                    }
                }
            }
        } message: { dialog in
            switch dialog {
            case .confirmEject:
                Text(L10n.format("Removes the mount record and releases access permissions on this %@ only. macOS and all data on the external SSD remain intact and can be reattached anytime.", String(describing: Device.name)))
            case .confirmDelete:
                if mac.isExternal {
                    Text(L10n.format("Deletes only \"%@\"'s VM files on \"%@\". Other personal files on your SSD are unaffected. This action cannot be undone.", String(describing: mac.name), String(describing: mac.externalDriveName ?? L10n.text("External Drive"))))
                } else {
                    Text(L10n.format("Permanently deletes all disk files for this virtual Mac on this %@. This action cannot be undone.", String(describing: Device.name)))
                }
            case .confirmExpandDisk:
                Text(L10n.format("Increases the virtual disk limit from %@ GB to %@ GB. Virtual disks cannot be shrunk later. After expanding, start macOS and run \"sudo diskutil apfs resizeContainer disk0s2 0\" in Terminal.", String(describing: mac.diskGB), String(describing: targetDiskGB)))
            }
        }
    }

    private var resizeCommandBox: some View {
        HStack(spacing: 10) {
            Text(apfsResizeCommand)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(Desk.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                UIPasteboard.general.string = apfsResizeCommand
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                copiedResizeCommand = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    copiedResizeCommand = false
                }
            } label: {
                Label(
                    copiedResizeCommand ? L10n.text("Copied") : L10n.text("Copy"),
                    systemImage: copiedResizeCommand ? "checkmark" : "doc.on.doc"
                )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(copiedResizeCommand ? Desk.good : Desk.accentLight)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Desk.card, in: Capsule())
                .overlay(Capsule().stroke(Desk.hairline, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Desk.raised.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))
    }

    private var manage: some View {
        VStack(spacing: 0) {
            if let deletingName = machines.deleting {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L10n.format("Safely erasing \"%@\"…", String(describing: deletingName))).font(.system(size: 15)).foregroundStyle(Desk.dim)
                    Spacer()
                }
                .padding(17)
                divider
            }
            if let name = machines.exporting {
                VStack(alignment: .leading, spacing: 9) {
                    Text(L10n.format("Exporting \"%@\"… Keep iDream open", String(describing: name))).font(.system(size: 15))
                    DeskBar(fraction: machines.exported)
                }
                .padding(17)
            } else if !mac.isExternal || mac.isAvailable {
                row(L10n.text("Export Package"), symbol: "square.and.arrow.up", tint: Desk.accentLight) { machines.export(mac) }
                    .disabled(machines.isBusy || Machines.isVMRunning)
            }
            if let folder = machines.lastExport {
                divider
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.format("Saved to \"Files › On My iPad/iPhone › iDream › Exports › %@\". Deleting the app removes this folder, so move it elsewhere first.", String(describing: folder.lastPathComponent)))
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    Button(L10n.text("Move Out of iDream Folder…")) { movingExport = true }
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.accentLight)
                }
                .padding(17)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !mac.isExternal || mac.isAvailable || machines.exporting != nil || machines.lastExport != nil {
                divider
            }
            if mac.isExternal {
                row(L10n.text("Safe Eject (Preserve SSD Data)"), symbol: "eject", tint: Desk.accentLight) {
                    activeDialog = .confirmEject
                }
                .disabled(machines.isBusy || Machines.isVMRunning)
                if mac.isAvailable {
                    divider
                    row(L10n.text("Permanently Delete from SSD…"), symbol: "trash", tint: Desk.bad) {
                        activeDialog = .confirmDelete
                    }
                    .disabled(machines.isBusy || Machines.isVMRunning)
                }
            } else {
                row(L10n.text("Delete This Mac…"), symbol: "trash", tint: Desk.bad) {
                    activeDialog = .confirmDelete
                }
                .disabled(machines.isBusy || Machines.isVMRunning)
            }
        }
        .deskCard()
    }

    private var divider: some View { Rectangle().fill(Desk.hairline).frame(height: 0.5) }

    private func row(_ title: String, symbol: String?, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(L10n.text(title)).font(.system(size: 16)).foregroundStyle(tint)
                Spacer()
                if let symbol { Image(systemName: symbol).foregroundStyle(tint) }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
    }

    private func save() {
        guard !removed, machines.deleting == nil, machines.moving == nil, machines.resizing == nil else { return }
        if mac.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { mac.name = "Mac" }
        guard let current = machines.all.first(where: { $0.id == mac.id }), current != mac else { return }
        machines.update(mac)
    }

    private func identityField(title: String, text: Binding<String>, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Desk.dim)
            TextField(title, text: text)
                .font(monospaced ? .system(size: 14, design: .monospaced) : .system(size: 15))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .disabled(hardwareLocked)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Desk.raised.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))
                .onSubmit(save)
        }
    }
}
