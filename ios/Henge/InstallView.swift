import SwiftUI
import UniformTypeIdentifiers

/// Download macOS (or use a copy already on this device) and install it on a new Mac.
struct InstallView: View {
    @Environment(\.locale) private var interfaceLocale
    private enum InstallDialog {
        case deleteDownload(MacOSRelease)
        case ejectSSD
        case clearSSD(ExternalDriveHengeSummary)
    }

    @ObservedObject private var installer = Installer.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var extStorage = ExternalInstallStorage.shared
    @ObservedObject private var machines = Machines.shared
    @State private var jitReady = JITBootstrap.ready
    @StateObject private var display = DisplayRouter()
    @State private var release = MacOSRelease.all.first(where: Installer.haveImage) ?? MacOSRelease.recommended
    @State private var name = "Mac"
    @State private var ramMB = Device.adaptiveGuestRAMMB
    @State private var deleteAfter = ExternalInstallStorage.shared.mode.needsExternalDrive
    @State private var softwareCompatibility = false
    @State private var refresh = 0 // redraws the list when a download is deleted
    @State private var details = false
    @State private var stageStarted = Date()
    @State private var stageSeen = -1
    @State private var activeDialog: InstallDialog?
    @State private var pickingExternalFolder = false
    @State private var importingIPSW = false
    @State private var importError: String?
    @State private var importedRelease: MacOSRelease?
    @AppStorage("henge.imported.ipsw.name") private var importedName: String = "" 
    @AppStorage("henge.cpus") private var cpus = 4
    @AppStorage("henge.diskGB") private var diskGB = 64

    private var displayedReleases: [MacOSRelease] {
        if let importedRelease { return MacOSRelease.all + [importedRelease] }
        return MacOSRelease.all
    }

    private var clampedCPUs: Int { min(max(1, cpus), Device.maxCPUCount) }
    private var clampedDiskGB: Int { min(max(64, diskGB), 512) }

    private var dialogTitle: String {
        switch activeDialog {
        case .deleteDownload:
            return L10n.text("Delete this installer image?")
        case .ejectSSD:
            return L10n.text("Safely eject external SSD?")
        case .clearSSD(let summary):
            return L10n.format("Erase iDream data on \"%@\"?", String(describing: summary.driveName))
        case .none:
            return ""
        }
    }

    var body: some View {
        let _ = interfaceLocale
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    switch installer.phase {
                    case .idle: chooser
                    case .checking:
                        ProgressView(L10n.text("Preparing macOS installation…"))
                            .padding(20)
                    case .downloading, .preparing, .installing: progress
                    case .done(let text): finished(text)
                    case .failed(let text): failed(text)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .deskColumn()
            }
            .background(Desk.page)
            .navigationTitle(installer.busy ? L10n.text("Installing") : L10n.text("Install macOS"))
            .task {
                while !Task.isCancelled { // the region may be claimed after a hand-off to StikDebug
                    jitReady = JITBootstrap.ready
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            .fileImporter(isPresented: $pickingExternalFolder, allowedContentTypes: [.folder]) { result in
                if case let .success(url) = result {
                    if extStorage.selectFolder(url) {
                        deleteAfter = true
                        if !Installer.haveImage(release), let found = MacOSRelease.all.first(where: Installer.haveImage) {
                            release = found
                        }
                    }
                    refresh += 1
                }
            }
            .fileImporter(isPresented: $importingIPSW, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data]) { result in
                guard case let .success(url) = result else { return }
                Task {
                    do {
                        let imported = try await MacOSRelease.imported(url: url)
                        importedRelease = imported
                        importedName = imported.name
                        release = imported
                        refresh += 1
                    } catch {
                        importError = error.localizedDescription
                        HengeLog.log("install", "import failed: \(error.localizedDescription)")
                    }
                }
            }
            .alert(L10n.text("That file could not be used"), isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
                Button(L10n.text("OK"), role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
            .onAppear { loadImported() }
            .confirmationDialog(
                dialogTitle,
                isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
                titleVisibility: .visible,
                presenting: activeDialog
            ) { dialog in
                switch dialog {
                case .deleteDownload(let r):
                    Button(L10n.text("Delete Download"), role: .destructive) {
                        Installer.deleteImage(r)
                        if r.id == "imported" { importedRelease = nil; importedName = "" }
                        refresh += 1
                    }
                case .ejectSSD:
                    Button(L10n.text("Safe Eject SSD (Preserve Data)")) {
                        _ = extStorage.safeEjectDrive()
                        refresh += 1
                    }
                case .clearSSD(let summary):
                    Button(
                        summary.totalBytes > 0
                            ? L10n.format("Erase iDream Data Only (Free %@)", String(describing: ByteText.string(UInt64(summary.totalBytes))))
                            : L10n.text("Confirm Erase iDream Data"),
                        role: .destructive
                    ) {
                        extStorage.clearAllHengeDataOnDrive(confirmed: summary) { _ in
                            refresh += 1
                        }
                    }
                }
            } message: { dialog in
                switch dialog {
                case .deleteDownload:
                    Text(L10n.text("Deletes the downloaded macOS recovery image. You can re-download it anytime."))
                case .ejectSSD:
                    Text(L10n.format("Verifies no VMs or active installations are running, then releases access permissions and mount records for \"%@\". All macOS images and personal files on the SSD remain intact.", String(describing: extStorage.effectiveDriveName)))
                case .clearSSD(let summary):
                    if summary.isEmpty {
                        Text(L10n.format("No iDream VMs or temporary install files found on \"%@\". Other personal files on your SSD are unaffected.", String(describing: summary.driveName)))
                    } else {
                        let extra = summary.hasInstallFiles ? L10n.text(", including temporary installer files") : ""
                        let freed = ByteText.string(UInt64(summary.totalBytes))
                        Text(L10n.format("Deletes only iDream data on \"%@\" (%@ Mac(s)%@, freeing ~%@). All other personal files on your SSD remain intact. This action cannot be undone.", String(describing: summary.driveName), String(describing: summary.machineCount), extra, freed))
                    }
                }
            }
            .onAppear {
                extStorage.refreshConnection()
                refresh += 1
            }
        }
    }

    // MARK: Choosing

    @ViewBuilder private var chooser: some View {
        DeskHeading(L10n.text("Select Version"))
        VStack(spacing: 0) {
            ForEach(displayedReleases) { r in
                HStack(spacing: 0) {
                    Button { release = r } label: { versionRow(r) }
                        .buttonStyle(.plain)
                    if ((Installer.haveImage(r) && Installer.isManagedImage(Installer.imagePath(r))) || Installer.partSize(r) != nil) && !installer.busy {
                        Button { activeDialog = .deleteDownload(r) } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Desk.dim)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.format("Delete %@ installer", String(describing: r.name)))
                        .padding(.trailing, 6)
                    }
                }
                    .contextMenu {
                        if (Installer.haveImage(r) && Installer.isManagedImage(Installer.imagePath(r))) || Installer.partSize(r) != nil {
                            Button(L10n.text("Delete Download"), role: .destructive) { activeDialog = .deleteDownload(r) }
                        }
                    }
                if r.id != displayedReleases.last?.id { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
        }
        .deskCard()
        .id(refresh)

        Button(L10n.text("Import an IPSW file…")) { importingIPSW = true }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Desk.accentLight)
            .padding(.top, 8)
            .padding(.bottom, 4)

        DeskHeading(L10n.text("Install Storage Location"))
        VStack(spacing: 0) {
            ForEach(InstallStorageMode.allCases) { mode in
                Button {
                    extStorage.mode = mode
                    if mode.needsExternalDrive {
                        deleteAfter = true
                        if !extStorage.isConfigured {
                            pickingExternalFolder = true
                        }
                    }
                    refresh += 1
                } label: {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.text(mode.title))
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(Desk.text)
                            Text(L10n.text(mode.subtitle))
                                .font(.system(size: 13))
                                .foregroundStyle(Desk.dim)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer()
                        if extStorage.mode == mode {
                            Image(systemName: "checkmark")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(Desk.accentLight)
                        }
                    }
                    .padding(.horizontal, 17)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if mode != InstallStorageMode.allCases.last {
                    Rectangle().fill(Desk.hairline).frame(height: 0.5)
                }
            }

            if extStorage.mode.needsExternalDrive || extStorage.isConfigured {
                Rectangle().fill(Desk.hairline).frame(height: 0.5)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Label(
                            extStorage.isConfigured ? (extStorage.configuredName ?? L10n.text("External SSD")) : L10n.text("No External Drive Selected"),
                            systemImage: "externaldrive.fill"
                        )
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Desk.text)
                        Spacer()
                        if extStorage.isConfigured {
                            if extStorage.isConnected {
                                Text(L10n.format("Connected%@ • %@ free", String(describing: extStorage.filesystemType.map { " (\($0))" } ?? ""), String(describing: ByteText.string(UInt64(max(extStorage.freeBytes, 0))))))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Desk.good)
                            } else {
                                Text(L10n.text("Disconnected"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Desk.bad)
                            }
                        } else {
                            Text(L10n.text("Required"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Desk.bad)
                        }
                    }

                    if extStorage.mode == .externalFull && extStorage.isConnected && !extStorage.supportsSparseFiles {
                        Text(L10n.format("Note: This drive is formatted as %@, which does not support sparse files. Full External mode will immediately allocate 64 GB and take several minutes to create; APFS is recommended for external SSDs.", String(describing: extStorage.filesystemType ?? "exFAT")))
                            .font(.system(size: 12))
                            .foregroundStyle(Desk.warn)
                    }

                    if extStorage.isClearing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L10n.text("Erasing iDream data on SSD…"))
                                .font(.system(size: 13))
                                .foregroundStyle(Desk.dim)
                        }
                    }
                    if let msg = extStorage.statusMessage {
                        Text(L10n.text(msg))
                            .font(.system(size: 13))
                            .foregroundStyle(Desk.good)
                    }
                    if let err = extStorage.lastError {
                        Text(L10n.text(err))
                            .font(.system(size: 13))
                            .foregroundStyle(Desk.bad)
                    }

                    HStack(spacing: 14) {
                        Button(extStorage.isConfigured ? L10n.text("Change External Folder…") : L10n.text("Select External SSD Folder…")) {
                            pickingExternalFolder = true
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                        .disabled(extStorage.isClearing || machines.isBusy || Machines.isVMRunning)
                        Spacer()
                        if extStorage.isConfigured && !extStorage.isConnected {
                            Button(L10n.text("Re-detect")) {
                                extStorage.refreshConnection()
                                refresh += 1
                            }
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Desk.accentLight)
                        }
                    }

                    if extStorage.isConfigured {
                        HStack(spacing: 16) {
                            Button {
                                activeDialog = .ejectSSD
                            } label: {
                                Label(L10n.text("Safe Eject SSD (Preserve Data)"), systemImage: "eject")
                                    .font(.system(size: 14, weight: .medium))
                            }
                            .foregroundStyle(Desk.dim)
                            .disabled(extStorage.isClearing || machines.isBusy || Machines.isVMRunning)

                            Spacer()

                            if extStorage.canClearDrive {
                                Button(role: .destructive) {
                                    if let summary = extStorage.inspectHengeDataOnDrive() {
                                        activeDialog = .clearSSD(summary)
                                    }
                                } label: {
                                    Label(L10n.text("Erase SSD Data…"), systemImage: "trash")
                                        .font(.system(size: 14, weight: .medium))
                                }
                                .foregroundStyle(Desk.bad)
                                .disabled(extStorage.isClearing || machines.isBusy || Machines.isVMRunning)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
            }
        }
        .deskCard()

        DeskHeading(L10n.text("New Mac"))
        VStack(spacing: 0) {
            TextField(L10n.text("Name"), text: $name)
                .font(.system(size: 16))
                .padding(.horizontal, 17)
                .padding(.vertical, 14)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Stepper(value: $ramMB, in: Device.memoryChoicesMB, step: GuestRAMBudget.stepMB) {
                HStack {
                    Text(L10n.text("Memory")).font(.system(size: 16))
                    Spacer()
                    Text(GuestRAMBudget.text(ramMB)).font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            Button {
                ramMB = Device.adaptiveGuestRAMMB
            } label: {
                Label(
                    Device.memoryBudget.physicalRAMMB > Device.memoryChoicesMB.upperBound ? L10n.text("Allocate Max Limit (16 GB)") : L10n.text("Allocate All Physical RAM"),
                    systemImage: "memorychip.fill"
                )
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Desk.accentLight)
            }
            .padding(.horizontal, 17)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            MemoryStatusView(ramMB: ramMB)
                .padding(.horizontal, 17)
                .padding(.bottom, 12)
            if ramMB < 2048 {
                Text(L10n.text("macOS Recovery requires at least 2 GB during installation; your chosen RAM allocation applies once installed."))
                    .font(.system(size: 13))
                    .foregroundStyle(Desk.warn)
                    .padding(.horizontal, 17)
                    .padding(.bottom, 12)
            }
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Stepper(
                value: Binding(
                    get: { clampedCPUs },
                    set: { cpus = $0 }
                ),
                in: 1...Device.maxCPUCount
            ) {
                HStack {
                    Text(L10n.text("CPU Cores")).font(.system(size: 16))
                    Spacer()
                    Text(L10n.format("%@ Cores", String(describing: clampedCPUs))).font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            Stepper(
                value: Binding(
                    get: { clampedDiskGB },
                    set: { diskGB = $0 }
                ),
                in: 64...512,
                step: 64
            ) {
                HStack {
                    Text(L10n.text("Disk Size")).font(.system(size: 16))
                    Spacer()
                    Text("\(clampedDiskGB) GB").font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 10)
            Rectangle().fill(Desk.hairline).frame(height: 0.5)
            if release.supportsSoftwareCompatibility {
                Toggle("Apple Account compatibility (experimental)", isOn: $softwareCompatibility)
                    .font(.system(size: 16))
                    .padding(.horizontal, 17)
                    .padding(.vertical, 10)
                if softwareCompatibility {
                    Text("Requires a new Mac running \(release.name). Creates and saves its own software identity (Macmini8,1 serial, board serial and MAC) for Apple Account sign-in. iMessage and FaceTime depend on account activation and are not guaranteed. Instant Resume is unavailable for this Mac.")
                        .font(.system(size: 13))
                        .foregroundStyle(Desk.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 17)
                        .padding(.bottom, 10)
                }
                Rectangle().fill(Desk.hairline).frame(height: 0.5)
            }
            Toggle(extStorage.mode.needsExternalDrive ? L10n.text("Clean up temp installer files after install") : L10n.text("Delete downloaded image after install"), isOn: $deleteAfter)
                .font(.system(size: 16))
                .padding(.horizontal, 17)
                .padding(.vertical, 10)
        }
        .deskCard()
        .onChange(of: release.id) { _ in
            if !release.supportsSoftwareCompatibility { softwareCompatibility = false }
        }

        Button(Installer.haveImage(release) ? L10n.text("Install Now") : L10n.text("Download & Install")) {
            installer.start(release, name: name.isEmpty ? "Mac" : name, ramMB: ramMB, cpus: clampedCPUs, diskGB: clampedDiskGB, keepImage: !deleteAfter,
                            softwareCompatibility: softwareCompatibility && release.supportsSoftwareCompatibility)
        }
        .buttonStyle(DeskButtonStyle(enabled: canInstall))
        .disabled(!canInstall)
        .padding(.top, 20)
        Text(spaceCaption)
            .font(.system(size: 13))
            .foregroundStyle((extStorage.mode.needsExternalDrive && (!extStorage.isConfigured || !extStorage.isConnected)) ? Desk.bad : Desk.dim)
            .multilineTextAlignment(.center)
            .padding(.top, 10)
        if !jitReady && !Device.chipTooOld {
            // Before any Mac exists, this is the only place to ask for JIT (#23).
            Button(L10n.text("Enable JIT")) { jit.enable() }
                .buttonStyle(DeskButtonStyle())
                .padding(.top, 12)
        }
    }

    private var canInstall: Bool {
        guard jitReady && !Device.chipTooOld && !extStorage.isClearing else { return false }
        if extStorage.mode.needsExternalDrive {
            return extStorage.isConfigured && extStorage.isConnected
        }
        return true
    }

    private var spaceCaption: String {
        if Device.chipTooOld { return Device.chipTooOldText }
        if !jitReady { return JITBootstrap.lastFailure ?? L10n.format("Enable JIT first. %@", String(describing: jit.automaticDescription)) }
        if extStorage.mode.needsExternalDrive {
            if !extStorage.isConfigured {
                return L10n.text("Select an external USB-C SSD folder first, or switch back to \"Internal Storage\".")
            }
            if !extStorage.isConnected {
                return L10n.format("Connect \"%@\" first, or switch back to \"Internal Storage\".", String(describing: extStorage.configuredName ?? L10n.text("External Drive")))
            }
        }
        let internalNeed = ByteText.string(UInt64(Installer.internalSpaceNeeded(release)))
        let extNeed = ByteText.string(UInt64(Installer.externalSpaceNeeded(release, diskGB: clampedDiskGB)))
        let drive = extStorage.configuredName ?? L10n.text("External SSD")
        switch extStorage.mode {
        case .internalOnly:
            return L10n.format("Keep iDream open during installation. This %@ requires at least %@ of free local space.", String(describing: Device.name), String(describing: internalNeed))
        case .externalStaging:
            return L10n.format("Keep drive connected during installation. This %@ needs ~%@ (for the installed system), and \"%@\" needs ~%@ (auto-cleaned after install).", String(describing: Device.name), String(describing: internalNeed), String(describing: drive), String(describing: extNeed))
        case .externalFull:
            return L10n.format("Keep iDream open and \"%@\" connected during installation. The external drive needs ~%@, while this %@ only needs ~%@ of buffer space; portable across iPads once finished.", String(describing: drive), String(describing: extNeed), String(describing: Device.name), String(describing: internalNeed))
        }
    }

    private func versionRow(_ r: MacOSRelease) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(r.name).font(.system(size: 16, weight: .medium)).foregroundStyle(Desk.text)
                    if r.id == "26B123" || r.name.contains("27.2") {
                        Text(L10n.text("Recommended"))
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Desk.accent.opacity(0.22), in: Capsule())
                            .foregroundStyle(Desk.accentLight)
                        Text(L10n.text("Tested • Apple ID"))
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Desk.good.opacity(0.2), in: Capsule())
                            .foregroundStyle(Desk.good)
                    } else {
                        Text(L10n.text("Untested"))
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Desk.raised.opacity(0.8), in: Capsule())
                            .foregroundStyle(Desk.dim)
                    }
                }
                if let size = Installer.imageSize(r) {
                    Text(L10n.format("Downloaded, %@", String(describing: ByteText.string(UInt64(size))))).font(.system(size: 13)).foregroundStyle(Desk.good)
                } else if let part = Installer.partSize(r) {
                    Text(L10n.format("Downloaded %@ of %@ (resumable)", String(describing: ByteText.string(UInt64(part))), String(describing: ByteText.string(UInt64(r.bytes)))))
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                } else {
                    Text(L10n.format("Download size: %@", String(describing: ByteText.string(UInt64(r.bytes))))).font(.system(size: 13)).foregroundStyle(Desk.dim)
                }
                Text(L10n.text(r.note)).font(.system(size: 13)).foregroundStyle(Desk.dim)
            }
            Spacer()
            if release == r { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Desk.accentLight) }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    // MARK: Going

    private static let stages = [L10n.text("Download"), L10n.text("Boot Installer"), L10n.text("Install macOS"), L10n.text("Verify"), L10n.text("Finish")]

    private var stage: Int {
        switch installer.phase {
        case .downloading: return 0
        case .preparing: return 1
        default:
            switch installer.step {
            case 0, 1: return 1
            case 2: return 2
            case 3: return 3
            default: return 4
            }
        }
    }

    private var fraction: Double {
        if case .downloading = installer.phase {
            return installer.expected > 0 ? Double(installer.received) / Double(installer.expected) : 0
        }
        return installer.stepProgress
    }

    /// From how this step has gone so far; nothing until there is enough to go on.
    private var timeLeft: String? {
        let elapsed = Date().timeIntervalSince(stageStarted)
        guard stageSeen == stage, fraction > 0.03, fraction < 1, elapsed > 10 else { return nil }
        let minutes = Int((elapsed / fraction * (1 - fraction) / 60).rounded(.up))
        return minutes <= 1 ? L10n.text("About 1 min remaining for this step") : L10n.format("About %@ min remaining for this step", String(describing: minutes))
    }

    @ViewBuilder private var progress: some View {
        let activeRelease = installer.installingReleaseName.isEmpty ? release.name : installer.installingReleaseName
        let activeTarget = installer.installingTargetLabel.isEmpty ? L10n.format("this %@", String(describing: Device.name)) : installer.installingTargetLabel
        Text(L10n.format("Installing %@ to %@. Please keep iDream open in the foreground.", String(describing: activeRelease), String(describing: activeTarget)))
            .font(.system(size: 16))
            .foregroundStyle(Desk.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.bottom, 16)

        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 0) {
                Text("\(Int(fraction * 100))%")
                    .font(.system(size: 66, weight: .bold))
                    .monospacedDigit()
                Text(timeLeft ?? L10n.format("Step %@ of %@", String(describing: stage + 1), String(describing: Self.stages.count)))
                    .font(.system(size: 15))
                    .foregroundStyle(Desk.dim)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                DeskBar(fraction: fraction, height: 11)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .deskCard(radius: 30)
        }
        .onChange(of: stage) { value in
            stageSeen = value
            stageStarted = Date()
        }
        .onAppear {
            stageSeen = stage
            stageStarted = Date()
        }

        DeskHeading(L10n.text("Installation Progress"))
        VStack(spacing: 0) {
            ForEach(Array(Self.stages.enumerated()), id: \.offset) { i, title in
                HStack {
                    Text(L10n.text(title))
                        .font(.system(size: 16, weight: i == stage ? .semibold : .regular))
                        .foregroundStyle(i > stage ? Desk.faint : Desk.text)
                    Spacer()
                    if i < stage {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Desk.good)
                    } else if i == stage {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
                if i < Self.stages.count - 1 { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
            }
        }
        .deskCard()

        Button(details ? L10n.text("Hide Details") : L10n.text("Show Details")) { withAnimation { details.toggle() } }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Desk.accentLight)
            .padding(.top, 14)
        if details {
            VStack(spacing: 12) {
                if case .installing = installer.phase {
                    BootDisplay(display: display, role: .device)
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                LogTail()
            }
            .padding(14)
            .deskCard()
            .padding(.top, 10)
        }
    }

    private func finished(_ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(Desk.good).padding(.top, 8)
            Text(L10n.text("Installation Complete")).font(.system(size: 24, weight: .bold))
            Text(L10n.text(text)).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .deskCard(radius: 30)
        .padding(.top, 8)
    }

    @ViewBuilder private func failed(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Installation Incomplete")).font(.system(size: 22, weight: .bold))
            Text(L10n.text(text)).font(.system(size: 15))
            Text(L10n.text("Force quit iDream from the App Switcher and reopen to retry (only one installation can be initialized per launch)."))
                .font(.system(size: 13)).foregroundStyle(Desk.dim)
            Button(L10n.text("Back")) { installer.reset() }.buttonStyle(DeskButtonStyle()).padding(.top, 6)
        }
        .padding(18)
        .deskCard(radius: 30)
        .padding(.top, 8)
        DeskHeading(L10n.text("Logs"))
        LogTail().padding(14).frame(maxWidth: .infinity, alignment: .leading).deskCard()
    }

    private func loadImported() {
        guard !importedName.isEmpty else { return }
        let url = Installer.imageDirectory.appendingPathComponent("imported.ipsw")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let r = MacOSRelease(id: "imported", name: importedName, url: url, bytes: Int64(size),
                            note: "Imported from a file on this device.")
        importedRelease = r
        if release.id != r.id && !MacOSRelease.all.contains(where: { $0.id == release.id }) { release = r }
    }
}

/// The last lines of Henge's log.
private struct LogTail: View {
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                lines = Array(HengeLog.recentLines(14))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
