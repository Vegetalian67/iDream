import Foundation
import UIKit

/// A macOS restore image Apple publishes for virtual Macs (VirtualMac2,1).
struct MacOSRelease: Identifiable, Hashable {
    let id: String        // build
    let name: String
    let url: URL
    let bytes: Int64
    let note: String
    /// Room the new Mac takes once installed and set up, with a margin for its first updates and caches
    /// (installed and set up on the Mac in phone mode: Sonoma 21 GB, Ventura 19 GB).
    var macBytes: Int64 = 24 << 30

    /// The builds offered, oldest first. Apple's catalog (mesu.apple.com) only lists the newest;
    /// these are the same images from Apple's CDN, and Apple still signs them for virtual Macs.
    static let all: [MacOSRelease] = [
        /* macOS Monterey 12.6 (21G115, 2022FallFCS/fullrestores/012-40537/0EC7C669-13E9-49FB-BD64-9EECC1D174B2) installs and boots,
           but its GPU driver (protocol 0x1f) never starts WindowServer's GPU work under Henge yet: not offered until it does. */
        MacOSRelease(id: "22G120", name: "macOS Ventura 13.6",
                     url: URL(string: "https://updates.cdn-apple.com/2023FallFCS/fullrestores/042-55833/C0830847-A2F8-458F-B680-967991820931/UniversalMac_13.6_22G120_Restore.ipsw")!,
                     bytes: 12_297 << 20, note: "Compatibility not guaranteed (not actively tested).", macBytes: 23 << 30),
        MacOSRelease(id: "23G93", name: "macOS Sonoma 14.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2024SummerFCS/fullrestores/062-52859/932E0A8F-6644-4759-82DA-F8FA8DEA806A/UniversalMac_14.6.1_23G93_Restore.ipsw")!,
                     bytes: 14_106 << 20, note: "Compatibility not guaranteed (not actively tested).", macBytes: 26 << 30),
        MacOSRelease(id: "24G90", name: "macOS Sequoia 15.6.1",
                     url: URL(string: "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-10809/CFD6DD38-DAF0-40DA-854F-31AAD1294C6F/UniversalMac_15.6.1_24G90_Restore.ipsw")!,
                     bytes: 16_035 << 20, note: "Compatibility not guaranteed (not actively tested)."),
        MacOSRelease(id: "25G83", name: "macOS Tahoe 26.6.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw")!,
                     bytes: 18_856 << 20, note: "Compatibility not guaranteed (not actively tested)."),
        MacOSRelease(id: "26B123", name: "macOS 27.2",
                     url: URL(string: "https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/UniversalMac_27.2_26B123_Restore.ipsw")!,
                     bytes: 24_409 << 20, note: "Primary tested version with full Apple ID, iCloud & feature support. Most demanding — best suited for iPad Pro."),
        MacOSRelease(id: "26C62", name: "macOS 27.3",
                     url: URL(string: "https://updates.cdn-apple.com/2026FallFCS/4686dae0-e307-41d0-91de-505318423d84/UniversalMac_27.3_26C62_Restore.ipsw")!,
                     bytes: 24_500 << 20, note: "Latest macOS 27.3 release with Apple ID , iCloud & native touch support iCloud support. Best suited for iPad Pro."),
    ]

    /// Apple Account compatibility (software identity) has been validated on these exact builds;
    /// other releases use the ordinary hardware identity path.
    var supportsSoftwareCompatibility: Bool { ["24G90", "25G83", "26B123"].contains(id) }

    /// Selected in the Install tab when nothing is downloaded yet: primary tested build.
    static let recommended = all.first { $0.id == "26C62" } ?? all.first { $0.id == "26B123" } ?? all[0]
}

/// Downloads a restore image and installs it on a new virtual Mac, on the
/// iPhone/iPad: the machine boots its ROM in DFU mode and the restore runs over its
/// USB port, as Virtualization.framework's installer does on a Mac.
@MainActor
final class Installer: NSObject, ObservableObject {
    static let shared = Installer()

    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case preparing
        case installing
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var received: Int64 = 0
    @Published private(set) var expected: Int64 = 0
    @Published private(set) var step: Int = 0
    @Published private(set) var stepProgress: Double = 0
    @Published private(set) var machineName = ""
    @Published private(set) var installingReleaseName = ""
    @Published private(set) var installingTargetLabel = ""

    /* Background time, so a moment out of the foreground (a notification, iPhone Mirroring reconnecting)
       does not suspend the restore at once; iOS gives about 30 s. */
    private var grace = UIBackgroundTaskIdentifier.invalid

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .preparing, .installing: return true
        default: return false
        }
    }

    var canCleanStaging: Bool {
        !busy && RestoreImageValidation.canCleanRestoreWork(
            step: henge_install_step(), vmState: henge_vm_state(), canStart: henge_vm_can_start() != 0
        )
    }

    static var activeMode: InstallStorageMode {
        ExternalInstallStorage.shared.mode
    }

    static var usingExternalInstallFiles: Bool {
        activeMode.needsExternalDrive && ExternalInstallStorage.shared.isConfigured && ExternalInstallStorage.shared.isConnected
    }

    static var installingVMOnExternal: Bool {
        activeMode == .externalFull && ExternalInstallStorage.shared.isConfigured && ExternalInstallStorage.shared.isConnected
    }

    static var imageDirectory: URL {
        if usingExternalInstallFiles, let extDir = ExternalInstallStorage.shared.externalRestoreImagesDir {
            return extDir
        }
        return Machines.root.appendingPathComponent("Restore images", isDirectory: true)
    }

    static func managedImagePath(_ r: MacOSRelease) -> URL {
        imageDirectory.appendingPathComponent("\(r.id).ipsw")
    }

    static func imagePath(_ r: MacOSRelease) -> URL {
        let managed = managedImagePath(r)
        if RestoreImageValidation.shared.validatedSize(of: managed, expectedBuild: r.id) != nil {
            return managed
        }
        if usingExternalInstallFiles, let preexisting = ExternalInstallStorage.shared.preexistingImage(for: r) {
            return preexisting
        }
        return managed
    }

    static func isManagedImage(_ url: URL) -> Bool {
        RestoreImageValidation.isManagedFile(url, in: imageDirectory)
    }

    /// The size of the image ready for install, if a whole one is there (the listed sizes are rounded).
    static func imageSize(_ r: MacOSRelease) -> Int64? {
        RestoreImageValidation.shared.validatedSize(of: imagePath(r), expectedBuild: r.id)
    }

    static func haveImage(_ r: MacOSRelease) -> Bool { imageSize(r) != nil }

    static func deleteImage(_ r: MacOSRelease) {
        let directory = imageDirectory
        let target = usingExternalInstallFiles ? ExternalInstallStorage.shared.currentDriveTarget() : nil
        let approvedRoot = target?.rootURL ?? Machines.root
        for image in [directory.appendingPathComponent("\(r.id).ipsw"), directory.appendingPathComponent("\(r.id).ipsw.part"),
                      directory.appendingPathComponent("\(r.id).part")] {
            guard RestoreImageValidation.isManagedFile(image, in: directory) else { continue }
            _ = try? MachineStorageSafety.removeRegularFile(image, approvedRoot: approvedRoot, validating: target)
        }
        ExternalInstallStorage.shared.cleanupEmptyStagingIfUnused()
    }
    /// Where a download in progress (or stopped partway) is kept.
    static func partPath(_ r: MacOSRelease) -> URL { RestoreImageValidation.partialImage(in: imageDirectory, build: r.id) }
    /// Bytes of a download that stopped partway, or nil.
    static func partSize(_ r: MacOSRelease) -> Int64? {
        let n = RangedDownload.size(of: partPath(r))
        return n > 0 ? n : nil
    }

    static func downloadSpaceNeeded(_ r: MacOSRelease) -> Int64 {
        haveImage(r) ? 0 : max(r.bytes - (partSize(r) ?? 0), 0)
    }

    static func vmDiskSpaceNeeded(_ r: MacOSRelease, diskGB: Int = 64) -> Int64 {
        if activeMode == .externalFull && ExternalInstallStorage.shared.isConnected && !ExternalInstallStorage.shared.supportsSparseFiles {
            return Int64(max(64, diskGB)) << 30
        }
        return r.macBytes
    }

    static func externalSpaceNeeded(_ r: MacOSRelease, diskGB: Int = 64) -> Int64 {
        switch activeMode {
        case .internalOnly:
            return 0
        case .externalStaging:
            return downloadSpaceNeeded(r) + (1 << 30)
        case .externalFull:
            return downloadSpaceNeeded(r) + vmDiskSpaceNeeded(r, diskGB: diskGB) + (1 << 30)
        }
    }

    static func internalSpaceNeeded(_ r: MacOSRelease) -> Int64 {
        switch activeMode {
        case .internalOnly:
            return downloadSpaceNeeded(r) + r.macBytes
        case .externalStaging:
            return r.macBytes
        case .externalFull:
            return 2 << 30
        }
    }

    /// Free space an install takes on this device.
    static func spaceNeeded(_ r: MacOSRelease) -> Int64 { internalSpaceNeeded(r) }

    func reset() { if !busy { phase = .idle } }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    private static func cleanupSystemTemporaryDownloads() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) else { return }
        for name in names where name.hasPrefix("CFNetworkDownload_") && name.hasSuffix(".tmp") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    func start(_ release: MacOSRelease, name: String, ramMB: Int, cpus: Int, diskGB: Int = 64, keepImage: Bool,
               softwareCompatibility: Bool = false) {
        guard !busy else { return }
        let safeDiskGB = min(max(64, diskGB), 512)
        phase = .checking
        machineName = name
        installingReleaseName = release.name
        installingTargetLabel = Self.installingVMOnExternal
            ? "External SSD \"\(ExternalInstallStorage.shared.configuredName ?? "External SSD")\""
            : "This \(Device.name)"
        UIApplication.shared.isIdleTimerDisabled = true // the screen locking would suspend the download and the restore
        grace = UIApplication.shared.beginBackgroundTask(withName: "iDream install") {
            MainActor.assumeIsolated { Installer.shared.endGrace() }
        }
        Task {
            defer { UIApplication.shared.isIdleTimerDisabled = false; endGrace() }
            var made: VirtualMac?
            var mode = Self.activeMode
            var usedExternalFiles = false
            var vmOnExternal = false
            var driveName = "External SSD"
            var installDriveTarget: ExternalDriveTarget?
            var machineDriveTarget: ExternalDriveTarget?
            var machineApprovedRoot: URL?
            defer {
                if let target = installDriveTarget, target == ExternalInstallStorage.shared.currentDriveTarget() {
                    ExternalInstallStorage.shared.cleanupEmptyStagingIfUnused()
                }
            }
            do {
                try checkSpace(release, diskGB: safeDiskGB)
                mode = Self.activeMode
                usedExternalFiles = Self.usingExternalInstallFiles
                vmOnExternal = Self.installingVMOnExternal
                installDriveTarget = usedExternalFiles ? ExternalInstallStorage.shared.currentDriveTarget() : nil
                guard !usedExternalFiles || installDriveTarget != nil else {
                    throw message("External SSD disconnected or changed. Please reselect the installation folder.")
                }
                let imageDirectory = Self.imageDirectory
                let externalStagingRoot = usedExternalFiles ? ExternalInstallStorage.shared.stagingRoot : nil
                driveName = ExternalInstallStorage.shared.configuredName ?? "External SSD"
                installingTargetLabel = vmOnExternal ? "External SSD \"\(driveName)\"" : "This \(Device.name)"
                let rom = try await BootROM.file() // before the long download, so a problem shows up at once
                HengeLog.log("install", "boot ROM ready (mode=\(mode.rawValue))")
                let ipsw = try await download(release, directory: imageDirectory, validating: installDriveTarget)
                phase = .preparing
                var mac = try await prepare(name: name, ramMB: ramMB, cpus: cpus, diskGB: safeDiskGB, rom: rom,
                                            onExternal: vmOnExternal,
                                            softwareCompatibility: softwareCompatibility && release.supportsSoftwareCompatibility)
                mac.osName = release.name
                made = mac
                machineDriveTarget = mac.isExternal ? ExternalDriveRegistry.shared.driveTarget(for: mac.id) : nil
                machineApprovedRoot = mac.isExternal ? machineDriveTarget?.rootURL : Machines.root
                phase = .installing
                try await install(mac, ipsw: ipsw, cpus: cpus, externalStagingRoot: externalStagingRoot,
                                  validating: installDriveTarget)
                if !keepImage && RestoreImageValidation.isManagedFile(ipsw, in: imageDirectory) {
                    let approvedRoot = installDriveTarget?.rootURL ?? Machines.root
                    _ = try? MachineStorageSafety.removeRegularFile(ipsw, approvedRoot: approvedRoot,
                                                                    validating: installDriveTarget)
                    _ = try? MachineStorageSafety.removeRegularFile(
                        RestoreImageValidation.partialImage(in: imageDirectory, build: release.id), approvedRoot: approvedRoot,
                        validating: installDriveTarget
                    )
                }
                Self.cleanupSystemTemporaryDownloads()
                HengeLog.log("install", "\(name): installed \(release.name) (mode=\(mode.rawValue))")
                switch mode {
                case .internalOnly:
                    phase = .done("Installed \(release.name) to \"\(name)\". Swipe up from the App Switcher to completely close iDream, then reopen it to tap Start.")
                case .externalStaging:
                    phase = .done("Installed \(release.name) to \"\(name)\" (internal storage) and automatically cleared temporary installer files from \(driveName). You can now unplug the drive. Swipe up from the App Switcher to completely close iDream, then reopen it to tap Start.")
                case .externalFull:
                    phase = .done("Installed \(release.name) completely on \"\(name)\" (External SSD: \(driveName)) and automatically cleared temporary installer files. Make sure the drive stays connected before booting and safely eject before unplugging. Swipe up from the App Switcher to completely close iDream, then reopen it to tap Start.")
                }
            } catch {
                HengeLog.log("install", "failed: \(error.localizedDescription)")
                // A half-installed Mac is no use, and its disk can be many gigabytes. The download stays.
                if let made, !Machines.shared.all.contains(where: { $0.id == made.id }) {
                    if henge_vm_state() == 1 {
                        henge_vm_stop()
                        for _ in 0..<50 where henge_vm_state() == 3 {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                    if RestoreImageValidation.canCleanRestoreWork(
                        step: henge_install_step(), vmState: henge_vm_state(), canStart: henge_vm_can_start() != 0
                    ), let approvedRoot = machineApprovedRoot {
                        _ = try? Machines.safelyDeleteMachineFiles(in: made.directory, allowRemovingDirectory: true,
                                                                 approvedRoot: approvedRoot, validating: machineDriveTarget)
                        if made.isExternal {
                            ExternalDriveRegistry.shared.unregister(
                                id: made.id,
                                releaseEvenIfMounted: false,
                                keepURL: ExternalInstallStorage.shared.folderURL
                            )
                        }
                    }
                }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func checkSpace(_ r: MacOSRelease, diskGB: Int = 64) throws {
        ExternalInstallStorage.shared.refreshConnection()
        if Self.activeMode.needsExternalDrive {
            guard ExternalInstallStorage.shared.isConfigured else {
                throw message("Select an external SSD folder first, or switch the install location back to Internal Storage.")
            }
            guard ExternalInstallStorage.shared.isConnected else {
                let drive = ExternalInstallStorage.shared.configuredName ?? "External SSD"
                throw message("External SSD (\(drive)) is not connected. Plug in the drive or switch back to Internal Storage.")
            }
        }
        let free = ExternalInstallStorage.volumeFreeBytes(at: URL(fileURLWithPath: NSHomeDirectory()))
        let needed = Self.internalSpaceNeeded(r)
        if free > 0 && free < needed {
            throw message("This \(Device.name) needs about \(ByteText.string(UInt64(needed))) of free internal space (\(ByteText.string(UInt64(free))) available).")
        }
        if Self.activeMode.needsExternalDrive {
            let extFree = ExternalInstallStorage.shared.freeBytes
            let extNeeded = Self.externalSpaceNeeded(r, diskGB: diskGB)
            if extFree > 0 && extFree < extNeeded {
                let drive = ExternalInstallStorage.shared.configuredName ?? "External SSD"
                throw message("\"\(drive)\" needs about \(ByteText.string(UInt64(extNeeded))) of free space (only \(ByteText.string(UInt64(extFree))) available).")
            }
        }
    }

    // MARK: Download

    private func download(_ r: MacOSRelease, directory: URL, validating driveTarget: ExternalDriveTarget?) async throws -> URL {
        try Task.checkCancellation()
        guard driveTarget?.isAvailable != false else {
            throw message("External SSD disconnected or changed. Download stopped.")
        }
        let approvedRoot = driveTarget?.rootURL ?? Machines.root
        let dest = directory.appendingPathComponent("\(r.id).ipsw")
        let existing = Self.imagePath(r)
        if MachineStorageSafety.isRegularFile(existing, within: approvedRoot),
           RestoreImageValidation.shared.validatedSize(of: existing, expectedBuild: r.id) != nil {
            HengeLog.log("install", "using the downloaded \(r.name)")
            return existing
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Machines.excludeFromBackup(directory)
        phase = .downloading
        // Into a .part file next to where it ends up: an interrupted download (no network, Henge closed or killed)
        // goes on from where it stopped next time, and Install's trash button deletes a partial one too (#58).
        let part = RestoreImageValidation.partialImage(in: directory, build: r.id)
        if MachineStorageSafety.isRegularFile(part, within: approvedRoot),
           RestoreImageValidation.shared.validatedSize(of: part, expectedBuild: r.id) != nil {
            if FileManager.default.fileExists(atPath: dest.path) {
                guard RestoreImageValidation.isManagedFile(dest, in: directory) else {
                    throw message("The image destination is not a regular file managed by iDream; the existing file was kept.")
                }
                _ = try MachineStorageSafety.removeRegularFile(dest, approvedRoot: approvedRoot, validating: driveTarget)
            }
            try MachineStorageSafety.promoteRegularFile(from: part, to: dest, approvedRoot: approvedRoot,
                                                       validating: driveTarget)
            HengeLog.log("install", "finalized already-downloaded \(r.name)")
            return dest
        }
        received = RangedDownload.size(of: part)
        expected = r.bytes
        if received > 0 { HengeLog.log("install", "going on with \(r.name)'s download from \(ByteText.string(UInt64(received)))") }
        HengeLog.log("install", "downloading \(r.url.absoluteString)")
        for attempt in 1...20 {
            guard driveTarget?.isAvailable != false else {
                throw message("External SSD disconnected or changed. Download stopped.")
            }
            let d = RangedDownload(url: r.url, part: part, approvedRoot: approvedRoot, validating: driveTarget) { have, total in
                Task { @MainActor in
                    Installer.shared.received = have
                    if total > 0 { Installer.shared.expected = total }
                }
            }
            do {
                try await d.run()
                try Task.checkCancellation()
                guard RestoreImageValidation.shared.validatedSize(of: part, expectedBuild: r.id) != nil else {
                    throw RestoreDownloadError.invalidImage
                }
                try Task.checkCancellation()
                if FileManager.default.fileExists(atPath: dest.path) {
                    guard RestoreImageValidation.isManagedFile(dest, in: directory) else {
                        throw message("The image destination is not a regular file managed by iDream; the existing file was kept.")
                    }
                    _ = try MachineStorageSafety.removeRegularFile(dest, approvedRoot: approvedRoot, validating: driveTarget)
                }
                try MachineStorageSafety.promoteRegularFile(from: part, to: dest, approvedRoot: approvedRoot,
                                                           validating: driveTarget)
                return dest
            } catch {
                if error is RestoreDownloadError {
                    HengeLog.log("install", "validation failed for \(part.lastPathComponent): \(error.localizedDescription)")
                    throw error
                }
                if case RangedDownload.Failure.rejectedRange = error,
                   MachineStorageSafety.isRegularFile(part, within: approvedRoot),
                   RestoreImageValidation.shared.validatedSize(of: part, expectedBuild: r.id) != nil {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        guard RestoreImageValidation.isManagedFile(dest, in: directory) else {
                            throw message("The image destination is not a regular file managed by iDream; the existing file was kept.")
                        }
                        _ = try MachineStorageSafety.removeRegularFile(dest, approvedRoot: approvedRoot, validating: driveTarget)
                    }
                    try MachineStorageSafety.promoteRegularFile(from: part, to: dest, approvedRoot: approvedRoot,
                                                               validating: driveTarget)
                    HengeLog.log("install", "finalized completed \(part.lastPathComponent) after range end")
                    return dest
                }
                if (error as? RangedDownload.Failure)?.shouldRestartPartialDownload == true {
                    guard RestoreImageValidation.isManagedFile(part, in: directory) else { throw error }
                    _ = try MachineStorageSafety.removeRegularFile(part, approvedRoot: approvedRoot, validating: driveTarget)
                }
                if Task.isCancelled || attempt == 20 { throw error }
                HengeLog.log("install", "download interrupted (\(error.localizedDescription)) at \(ByteText.string(UInt64(RangedDownload.size(of: part)))); going on")
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        throw message("Download failed repeatedly. Please try again later.")
    }


    // MARK: The new machine

    private func prepare(name: String, ramMB: Int, cpus: Int, diskGB: Int = 64, rom: URL, onExternal: Bool,
                         softwareCompatibility: Bool = false) async throws -> VirtualMac {
        // A new machine identity, as VZMacMachineIdentifier makes one: a random ECID.
        let ecid = UInt64.random(in: 1 << 40 ..< 1 << 62)
        let safeDiskGB = min(max(64, diskGB), 512)
        let diskBytes = Int64(safeDiskGB) << 30
        let identity = softwareCompatibility ? SoftwareIdentity.make() : nil
        var mac = VirtualMac(
            name: name,
            ecid: ecid,
            seed: 0,
            ramMB: ramMB,
            diskBytes: diskBytes,
            reportHostIdentity: identity == nil,
            autoAdaptToHost: false,
            cpuCount: cpus,
            softwareIdentity: identity
        )
        if onExternal {
            guard let bookmark = ExternalInstallStorage.shared.bookmarkData else {
                throw message("External drive permission was lost. Please reselect the external drive folder.")
            }
            let driveName = ExternalInstallStorage.shared.configuredName ?? "External SSD"
            mac.externalFolderBookmark = bookmark
            mac.externalDriveName = driveName
            guard ExternalDriveRegistry.shared.resolveAndRegister(id: mac.id, bookmark: bookmark) != nil else {
                throw message("Cannot access \"\(driveName)\". Make sure the external drive is connected and writable.")
            }
        }
        (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
        let fm = FileManager.default
        let dir = mac.directory
        let romDest = mac.rom
        let diskDest = mac.disk
        let auxDest = mac.aux
        let driveTarget = mac.isExternal ? ExternalDriveRegistry.shared.driveTarget(for: mac.id) : nil
        let approvedRoot = driveTarget?.rootURL ?? Machines.root
        var prepared = false
        defer {
            if !prepared {
                _ = try? Machines.safelyDeleteMachineFiles(in: dir, allowRemovingDirectory: true,
                                                         approvedRoot: approvedRoot, validating: driveTarget)
                if mac.isExternal {
                    ExternalDriveRegistry.shared.unregister(
                        id: mac.id,
                        releaseEvenIfMounted: false,
                        keepURL: ExternalInstallStorage.shared.folderURL
                    )
                }
            }
        }
        guard !mac.isExternal || driveTarget != nil else {
            throw message("External SSD disconnected or changed. Cannot create the virtual Mac.")
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !onExternal {
            Machines.excludeFromBackup(Machines.root)
        }
        try? Data().write(to: dir.appendingPathComponent(Machines.installingMarker), options: .atomic)
        try? fm.removeItem(at: romDest)
        try fm.copyItem(at: rom, to: romDest)
        // Run disk allocation off the main thread so non-sparse volumes (exFAT) never stall the UI or trip the watchdog.
        try await Task.detached(priority: .userInitiated) {
            guard FileManager.default.createFile(atPath: diskDest.path, contents: nil) else {
                throw NSError(domain: "Henge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create virtual disk file disk.img."])
            }
            let h = try FileHandle(forWritingTo: diskDest)
            defer { try? h.close() }
            try h.truncate(atOffset: UInt64(diskBytes))
        }.value
        guard henge_make_aux(auxDest.path) == 0 else { throw message("Could not create auxiliary storage file auxiliary.bin.") }
        Machines.writePortableManifest(for: mac, in: dir)
        mac.diskBytes = diskBytes
        HengeLog.log("install", "new machine \(name): ECID \(ecid), \(safeDiskGB) GB disk (\(onExternal ? "external" : "internal"))")
        prepared = true
        return mac
    }

    // MARK: The restore

    private func install(_ mac: VirtualMac, ipsw: URL, cpus: Int, externalStagingRoot: URL?,
                         validating driveTarget: ExternalDriveTarget?) async throws {
        guard JITBootstrap.ready else { throw message("Enable JIT first: the installer requires JIT to run the macOS recovery environment.") }
        guard SoftwareIdentity.prepare(mac.softwareIdentity) else { throw message("This Mac's software identity is invalid.") }
        // The temporary restore environment needs 2 GB; the installed Mac keeps its selected RAM.
        var restoring = mac
        restoring.autoAdaptToHost = false
        restoring.ramMB = max(mac.ramMB, 2048)
        let ram = GuestMemory.prepare(restoring, requestedRAMMB: restoring.ramMB)
        guard ram >= 2048 else {
            throw message(GuestMemory.lastFailure ?? "Installation requires at least 2 GB of free internal space for the virtual memory buffer.")
        }
        setenv("HV_WRITE_CACHE", "0", 1) // the ~15 GB the restore writes goes straight to storage (host/disk.c); this process runs no other Mac
        let work: URL
        let approvedRoot: URL
        let workDriveTarget: ExternalDriveTarget?
        if let staging = externalStagingRoot {
            work = staging.appendingPathComponent("restore-\(mac.id.uuidString)", isDirectory: true)
            approvedRoot = driveTarget?.rootURL ?? Machines.root
            workDriveTarget = driveTarget
        } else {
            work = mac.directory.appendingPathComponent("restore", isDirectory: true)
            workDriveTarget = mac.isExternal ? ExternalDriveRegistry.shared.driveTarget(for: mac.id) : nil
            approvedRoot = workDriveTarget?.rootURL ?? Machines.root
        }
        guard workDriveTarget?.isAvailable != false else {
            throw message("External SSD disconnected or changed. Installation stopped.")
        }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer {
            if RestoreImageValidation.canCleanRestoreWork(
                step: henge_install_step(), vmState: henge_vm_state(), canStart: henge_vm_can_start() != 0
            ) {
                _ = try? MachineStorageSafety.removeManagedDirectory(work, approvedRoot: approvedRoot,
                                                                    validating: workDriveTarget)
            }
        }
        var buffer = [CChar](repeating: 0, count: 256)
        let rc = henge_vm_install(mac.rom.path, mac.disk.path, mac.aux.path, mac.ecid, ipsw.path, work.path, ram, Int32(cpus),
                                  &buffer, buffer.count)
        if rc != 0 { throw message(String(cString: buffer)) }
        while true {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            step = Int(henge_install_step())
            stepProgress = henge_install_progress()
            if step == 100 { break }
            if step == 101 { throw message("System restore installation failed. Check the log for details (Settings → Share idream.log).") }
            if henge_vm_state() == 2 && step < 100 {
                // The restore ends with the machine restarting, and idevicerestore finishes a
                // little after; a stop with no result after that is a failure.
                for _ in 0..<90 where henge_install_step() < 100 { try await Task.sleep(nanoseconds: 1_000_000_000) }
                if henge_install_step() == 100 { break }
                throw message("The virtual machine stopped unexpectedly during installation (\(String(cString: henge_vm_exit_reason()))).")
            }
        }
        // In the list before anything else: stopping the restore system can take a while, and if Henge is
        // stopped meanwhile (the phone locked) a finished Mac must not be left on the disk unlisted.
        try? (mac.osName ?? "").write(to: mac.directory.appendingPathComponent(Machines.installedMarker), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: mac.directory.appendingPathComponent(Machines.installingMarker))
        Machines.writePortableManifest(for: mac, in: mac.directory)
        Machines.shared.add(mac)
        HengeLog.log("install", "\(mac.name): restore finished, added to the Macs")
        let shutdown = try await RestoreImageValidation.finishRestoreShutdown(vmState: henge_vm_state, requestStop: henge_vm_stop, outcome: {
            switch henge_vm_exit_outcome() {
            case Int32(HENGE_VM_OUTCOME_HOST_STOP.rawValue), Int32(HENGE_VM_OUTCOME_RESTART.rawValue),
                 Int32(HENGE_VM_OUTCOME_SHUTDOWN.rawValue): return .clean
            case Int32(HENGE_VM_OUTCOME_STORAGE_ERROR.rawValue): return .diskError
            default: return .unconfirmed
            }
        })
        switch shutdown {
        case .clean: break
        case .diskError:
            throw message(L10n.text("Post-restore disk sync failed. The virtual Mac and restore image were kept; verify that your storage device is connected and writable."))
        case .unconfirmed:
            throw message(L10n.text("Could not confirm that the disk stopped cleanly after restore. The virtual Mac and restore image were kept; keep your storage device connected."))
        }
    }

    static func stepName(_ step: Int) -> String {
        switch step {
        case 0: return "Locating virtual Mac"
        case 1: return "Starting installer"
        case 2: return "Writing macOS system"
        case 3: return "Verifying macOS"
        case 4: return "Installing firmware"
        case 6, 7: return "Installing system files"
        default: return "Installing"
        }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 2, userInfo: [NSLocalizedDescriptionKey: text])
    }
}

private enum RestoreDownloadError: LocalizedError {
    case invalidImage

    var errorDescription: String? {
        "The downloaded IPSW is incomplete, corrupted, or mismatched and will be re-downloaded; any pre-copied image will not be deleted."
    }
}


extension MacOSRelease {
    /// A restore image the user brought in themselves instead of downloading from Apple, copied
    /// into the app's own folder first: the restore reads the image's zip hundreds of times over
    /// the hour it runs, so it must not be a security-scoped URL, or one a Files provider still has
    /// to fetch. The copy is checked, not assumed. A provider that handed over part of the file, or
    /// an iCloud item picked before it had finished downloading, used to arrive in the restore as a
    /// truncated archive (libzip's "possibly truncated or corrupted archive") and was reported as a
    /// bad IPSW after the pick had looked like it worked.
    static func imported(url: URL) async throws -> MacOSRelease {
        let imageDir = await Installer.imageDirectory
        return try await Task.detached(priority: .userInitiated) { try copyImport(from: url, imageDir: imageDir) }.value
    }

    /// The copy, its check, and the move into place, off the main actor.
    private static func copyImport(from url: URL, imageDir: URL) throws -> MacOSRelease {
        let fm = FileManager.default
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // An image in iCloud is a placeholder until it is fetched, and copying one gives the
        // placeholder, not the image: ask for it, and give it a few minutes to arrive.
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            try? fm.startDownloadingUbiquitousItem(at: url)
            for _ in 0..<600 {
                let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
                if status == .current { break }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        try fm.createDirectory(at: imageDir, withIntermediateDirectories: true)
        Machines.excludeFromBackup(imageDir)
        let dest = imageDir.appendingPathComponent("imported.ipsw")
        let part = dest.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        do {
            try fm.copyItem(at: url, to: part)
        } catch {
            throw failure("That file could not be copied: \(error.localizedDescription). If it is in iCloud Drive, download it in Files first.")
        }
        let copied = (try? part.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size > 0 && copied != size {
            try? fm.removeItem(at: part)
            throw failure("Only \(ByteText.string(UInt64(copied))) of \(ByteText.string(UInt64(size))) was copied: the file changed while it was being read, or this \(Device.name) ran out of space. Free some space and try again.")
        }
        if let problem = zipProblem(part) {
            HengeLog.log("install", "import refused: \(copied) bytes; \(problem)")
            try? fm.removeItem(at: part)
            throw failure("That file is not a complete restore image: \(problem). Download it again, or let Henge download the version in Install.")
        }
        do {
            // Only a file that passed the check replaces the last one: a pick that arrived in part
            // must not take a good image with it.
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: part, to: dest)
        } catch {
            throw failure("The image could not be kept: \(error.localizedDescription).")
        }
        HengeLog.log("install", "imported \(url.lastPathComponent), \(copied) bytes")
        return MacOSRelease(id: "imported", name: url.deletingPathExtension().lastPathComponent,
                            url: url, bytes: Int64(copied),
                            note: "Imported from a file on this device.")
    }

    /// What is wrong with a restore image's zip, or nil when its directory is where its end record
    /// says it is. The restore reads the image with libzip, which looks for the end record in the
    /// file's last 64 KB and follows it to the central directory; a copy that a Files provider handed
    /// over in part has the size but not the bytes, and every such image comes back as libzip's
    /// "possibly truncated or corrupted archive" (its error 35) only once the restore has begun.
    ///
    /// The check is the reading libzip does: the end record gives the directory's offset and size
    /// (zip64 puts those in its own record, named by the locator just before the end record), the
    /// directory has to end exactly where that trailer starts, and it has to open with a central
    /// header. Scanning the tail for the end record's four-byte signature alone is not enough: those
    /// bytes also occur in an image's compressed data, so a short copy can show one.
    fileprivate static func zipProblem(_ file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return "it could not be opened" }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd() else { return "it could not be read" }
        let size = Int64(clamping: end)
        guard size >= 22 else { return "it is shorter than a zip's end record" }
        let window = min(size, 66_000)
        guard (try? h.seek(toOffset: UInt64(size - window))) != nil,
              let tail = try? h.read(upToCount: Int(window)), tail.count >= 22 else { return "it could not be read" }
        let bytes = [UInt8](tail)
        let base = size - Int64(bytes.count)
        var sawRecord = false
        // Backwards from the last place a 22-byte end record can start, as a reader scans for it.
        for at in stride(from: bytes.count - 22, through: 0, by: -1) {
            guard has(bytes, at, endMagic), let length = le(bytes, at + 12, 4), let offset = le(bytes, at + 16, 4) else { continue }
            sawRecord = true
            let recordAt = base + Int64(at)
            // zip64 writes its own end record before the locator that names it (and before this one).
            var trailer = recordAt
            var directoryLength = length
            var directoryOffset = offset
            if has(bytes, at - 20, locatorMagic), let record64 = le(bytes, at - 12, 8), record64 <= recordAt,
               let head = read(h, at: record64, count: 56), has([UInt8](head), 0, zip64Magic),
               let zLength = le([UInt8](head), 40, 8), let zOffset = le([UInt8](head), 48, 8) {
                trailer = record64
                directoryLength = zLength
                directoryOffset = zOffset
            }
            guard directoryOffset + directoryLength == trailer else { continue }
            guard let head = read(h, at: directoryOffset, count: 4), [UInt8](head) == centralMagic else {
                return "its directory is not at byte \(directoryOffset), where its end record says it is"
            }
            guard let first = read(h, at: 0, count: 4), [UInt8](first) == localMagic else {
                return "it does not begin with a zip's first file"
            }
            // A zip of something else is the other way a pick fails: a restore image has
            // BuildManifest.plist at its root. The names are read from the directory just walked.
            if let names = zipNames(h, at: directoryOffset, length: directoryLength),
               !names.contains("BuildManifest.plist") && !names.contains("Restore.plist") {
                return "it is a zip, but not a restore image: it has no BuildManifest.plist"
            }
            return nil
        }
        return sawRecord
            ? "its end record names a directory that does not end where the record starts, so the file did not arrive whole"
            : "no zip end record is in its last 66,000 bytes, so the file is short or is not a zip"
    }

    /// The names in a central directory, when the whole of it parses; nil when it does not, so a
    /// directory this does not understand is not mistaken for a zip without a manifest.
    private static func zipNames(_ h: FileHandle, at: Int64, length: Int64) -> Set<String>? {
        guard length > 0, length <= 8 << 20, let data = read(h, at: at, count: Int(length)) else { return nil }
        let dir = [UInt8](data)
        var names: Set<String> = []
        var p = 0
        while p + 46 <= dir.count {
            guard has(dir, p, centralMagic),
                  let nameLength = le(dir, p + 28, 2), let extraLength = le(dir, p + 30, 2),
                  let commentLength = le(dir, p + 32, 2), p + 46 + Int(nameLength) <= dir.count else { return nil }
            let name = String(decoding: dir[(p + 46)..<(p + 46 + Int(nameLength))], as: UTF8.self)
            names.insert(name)
            p += 46 + Int(nameLength) + Int(extraLength) + Int(commentLength)
            if p > dir.count { return nil }
        }
        return p == dir.count && !names.isEmpty ? names : nil
    }

    private static let endMagic: [UInt8] = [0x50, 0x4b, 0x05, 0x06]      // end of central directory
    private static let zip64Magic: [UInt8] = [0x50, 0x4b, 0x06, 0x06]   // zip64 end of central directory
    private static let locatorMagic: [UInt8] = [0x50, 0x4b, 0x06, 0x07] // ... and its locator
    private static let centralMagic: [UInt8] = [0x50, 0x4b, 0x01, 0x02] // a central directory entry
    private static let localMagic: [UInt8] = [0x50, 0x4b, 0x03, 0x04]   // a file's own header

    /// Four bytes at `at`, or false when they are not there.
    private static func has(_ b: [UInt8], _ at: Int, _ magic: [UInt8]) -> Bool {
        at >= 0 && at + magic.count <= b.count && b[at..<at + magic.count].elementsEqual(magic)
    }

    /// A little-endian unsigned field, or nil when it is not there or does not fit a file offset.
    private static func le(_ b: [UInt8], _ at: Int, _ count: Int) -> Int64? {
        guard at >= 0, at + count <= b.count else { return nil }
        var v: UInt64 = 0
        for i in 0..<count { v |= UInt64(b[at + i]) << (8 * UInt64(i)) }
        return v <= UInt64(Int64.max) ? Int64(v) : nil
    }

    /// `count` bytes at a file offset, or nil when the file ends first.
    private static func read(_ h: FileHandle, at: Int64, count: Int) -> Data? {
        guard at >= 0, (try? h.seek(toOffset: UInt64(at))) != nil else { return nil }
        return try? h.read(upToCount: count)
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 3, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
