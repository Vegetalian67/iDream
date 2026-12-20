import Foundation
import UIKit
import zlib

/// machine.json in a machine or exported folder. Optional portable fields stay backward compatible with older manifests.
private typealias MachineFile = PortableMachineManifest

@MainActor
final class Machines: ObservableObject {
    static let shared = Machines()

    @Published private(set) var all: [VirtualMac] = []
    @Published private(set) var importing: String?
    @Published var lastError: String?
    @Published var statusNotice: String?

    /// The files an exported machine folder holds; its disk is disk.img, or disk.img.hvsparse (tools/export_ios.sh packs it).
    nonisolated static let required = MachineStorageSafety.requiredFiles
    nonisolated static let packedDisk = "disk.img.hvsparse"
    nonisolated static let knownMachineEntries = MachineStorageSafety.knownMachineEntries

    nonisolated static var isVMRunning: Bool {
        let s = henge_vm_state()
        return s == 1 || s == 3 || s == 4
    }

    nonisolated static func hasDisk(_ folder: URL) -> Bool {
        MachineStorageSafety.isRegularFile(folder.appendingPathComponent("disk.img"), within: folder)
            || MachineStorageSafety.isRegularFile(folder.appendingPathComponent(packedDisk), within: folder)
    }

    @Published private(set) var unpacked: Double = 0
    /// While a Mac is being exported: its name and how far along.
    @Published private(set) var exporting: String?
    @Published private(set) var exported: Double = 0
    /// While a Mac is being moved between this iPad and an external drive.
    @Published private(set) var moving: String?
    @Published private(set) var moved: Double = 0
    /// While a Mac's virtual disk is being expanded.
    @Published private(set) var resizing: String?
    /// While a Mac's files are being safely deleted.
    @Published private(set) var deleting: String?
    /// The last finished export, ready to be moved out of Henge.
    @Published var lastExport: URL?

    var isBusy: Bool {
        moving != nil || exporting != nil || importing != nil || deleting != nil || resizing != nil || Installer.shared.busy
    }

    private static let ejectedIDsKey = "henge.ejectedExternalIDs"

    private var explicitlyEjectedIDs: Set<UUID> {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: Self.ejectedIDsKey) ?? []
            return Set(raw.compactMap(UUID.init(uuidString:)))
        }
        set {
            UserDefaults.standard.set(newValue.map(\.uuidString), forKey: Self.ejectedIDsKey)
        }
    }

    func clearEjectedFlag(for id: UUID) {
        var ids = explicitlyEjectedIDs
        if ids.remove(id) != nil {
            explicitlyEjectedIDs = ids
        }
    }

    func clearAllEjectedFlags() {
        UserDefaults.standard.removeObject(forKey: Self.ejectedIDsKey)
    }

    private init() {
        load()
        removeLeftovers()
    }

    /// The file the installer puts in a machine's folder once macOS is on its disk (it holds the release's name).
    nonisolated static let installedMarker = "installed"
    /// Marker present only while an install is actively in progress, so unfinished installs can be cleaned safely without touching unknown SSD folders.
    nonisolated static let installingMarker = ".installing"

    nonisolated static func isValidPortableFolder(_ folder: URL) -> Bool {
        MachineStorageSafety.isPortableMachineDirectory(folder)
    }

    nonisolated static func knownMachineBytes(in dir: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for name in knownMachineEntries {
            let item = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: item.path) else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                total += ExternalInstallStorage.directoryBytes(item)
            } else {
                let vals = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                if let allocated = vals?.totalFileAllocatedSize, allocated > 0 {
                    total += Int64(allocated)
                } else if let size = vals?.fileSize, size > 0 {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// Removes only known Henge files in `dir`, never deleting unrelated user files or an external volume root.
    nonisolated static func safelyDeleteMachineFiles(
        in dir: URL,
        allowRemovingDirectory: Bool,
        approvedRoot: URL? = nil,
        validating target: ExternalDriveTarget? = nil
    ) throws -> Int64 {
        try MachineStorageSafety.deleteMachineFiles(
            in: dir,
            approvedRoot: approvedRoot ?? Self.root,
            allowRemovingDirectory: allowRemovingDirectory,
            validating: target
        )
    }

    nonisolated static func writePortableManifest(for mac: VirtualMac, in dir: URL) {
        let fm = FileManager.default
        let info = MachineFile(
            id: mac.id,
            name: mac.name,
            ecid: mac.ecid,
            seed: mac.seed,
            ramMB: mac.ramMB,
            cpuCount: mac.cpuCount,
            diskBytes: mac.diskBytes,
            osName: mac.osName,
            lastUsed: mac.lastUsed,
            reportHostIdentity: mac.reportHostIdentity,
            portableAutoAdapt: mac.autoAdaptToHost,
            hardwareProductName: mac.hardwareProductName,
            hardwareModelID: mac.hardwareModelID,
            hardwareBoardID: mac.hardwareBoardID,
            hardwareChipName: mac.hardwareChipName,
            hardwareSerial: mac.hardwareSerial,
            hardwareMLB: mac.hardwareMLB,
            hardwareMacAddress: mac.hardwareMacAddress,
            softwareIdentity: mac.softwareIdentity
        )
        if let data = try? JSONEncoder().encode(info) {
            try? data.write(to: dir.appendingPathComponent("machine.json"), options: .atomic)
        }
        let markerURL = dir.appendingPathComponent(installedMarker)
        let installingURL = dir.appendingPathComponent(installingMarker)
        if !fm.fileExists(atPath: markerURL.path) && !fm.fileExists(atPath: installingURL.path) {
            try? (mac.osName ?? "").write(to: markerURL, atomically: true, encoding: .utf8)
        }
    }

    private func removeOldTemporaryDownloads() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) else { return }
        for name in names where name.hasPrefix("CFNetworkDownload_") && name.hasSuffix(".tmp") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    private func removeLeftovers() {
        removeOldTemporaryDownloads()
        if listUnreadable {
            HengeLog.log("machines", "the list of Macs could not be read: no machine folder is removed")
            return
        }
        let known = Set(all.map(\.id))
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            guard let id = UUID(uuidString: item.lastPathComponent), !known.contains(id),
                  MachineStorageSafety.isSafeDirectory(item, within: Self.root) else { continue }
            let marker = item.appendingPathComponent(Self.installedMarker)
            if MachineStorageSafety.isRegularFile(marker, within: Self.root) {
                guard Self.isValidPortableFolder(item),
                      let data = try? Data(contentsOf: item.appendingPathComponent("machine.json")),
                      let info = try? JSONDecoder().decode(MachineFile.self, from: data),
                      info.hasValidRAM, info.softwareIdentity?.isValid != false else {
                    HengeLog.log("machines", "preserving installed machine \(id): its files or RAM configuration could not be validated")
                    continue
                }
                let actualDisk = (try? fm.attributesOfItem(atPath: item.appendingPathComponent("disk.img").path)[.size] as? Int64)
                    ?? info.diskBytes.flatMap { $0 > 0 ? $0 : nil }
                    ?? (64 << 30)
                var mac = VirtualMac(id: id, name: info.name ?? "Mac", ecid: info.ecid, seed: info.seed ?? 0,
                                     ramMB: info.ramMB ?? Device.adaptiveGuestRAMMB, diskBytes: actualDisk,
                                     cpuCount: info.cpuCount,
                                     hardwareProductName: info.hardwareProductName,
                                     hardwareModelID: info.hardwareModelID,
                                     hardwareBoardID: info.hardwareBoardID,
                                     hardwareChipName: info.hardwareChipName,
                                     hardwareSerial: info.hardwareSerial,
                                     hardwareMLB: info.hardwareMLB,
                                     hardwareMacAddress: info.hardwareMacAddress,
                                     softwareIdentity: info.softwareIdentity)
                _ = mac.ensureHardwareIdentity()
                let os = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                mac.osName = os.isEmpty ? nil : os
                (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
                all.append(mac)
                save()
                _ = try? MachineStorageSafety.removeManagedDirectory(item.appendingPathComponent("restore"), approvedRoot: Self.root)
                HengeLog.log("machines", "\(mac.name) finished installing but was not listed: listed again")
                continue
            }
            if MachineStorageSafety.isRegularFile(item.appendingPathComponent(Self.installingMarker), within: Self.root) {
                HengeLog.log("machines", "removing the unfinished machine \(id)")
                _ = try? Self.safelyDeleteMachineFiles(in: item, allowRemovingDirectory: true, approvedRoot: Self.root)
            }
        }
    }

    nonisolated static let root: URL = {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let visibleRoot = docs.appendingPathComponent("Machines", isDirectory: true)
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let legacyRoot = appSupport.appendingPathComponent("Machines", isDirectory: true)

        if fm.fileExists(atPath: legacyRoot.path) {
            if !fm.fileExists(atPath: visibleRoot.path) {
                try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
                try? fm.moveItem(at: legacyRoot, to: visibleRoot)
            } else if let entries = try? fm.contentsOfDirectory(at: legacyRoot, includingPropertiesForKeys: nil) {
                for src in entries {
                    let dst = visibleRoot.appendingPathComponent(src.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.moveItem(at: src, to: dst)
                    } else if src.lastPathComponent == "Restore images",
                              let images = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) {
                        for img in images {
                            let imgDst = dst.appendingPathComponent(img.lastPathComponent)
                            if !fm.fileExists(atPath: imgDst.path) {
                                try? fm.moveItem(at: img, to: imgDst)
                            }
                        }
                        try? fm.removeItem(at: src)
                    }
                }
                if (try? fm.contentsOfDirectory(atPath: legacyRoot.path))?.isEmpty == true {
                    try? fm.removeItem(at: legacyRoot)
                }
            }
        }
        return visibleRoot
    }()
    nonisolated static func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    nonisolated static func unmountedDirectory(for id: UUID) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("henge-unmounted", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
    nonisolated static func directory(for mac: VirtualMac) -> URL {
        if mac.isExternal {
            return ExternalDriveRegistry.shared.machineDirectory(for: mac.id) ?? unmountedDirectory(for: mac.id)
        }
        return directory(for: mac.id)
    }
    nonisolated static func isAvailable(_ mac: VirtualMac) -> Bool {
        if mac.isExternal {
            guard let dir = ExternalDriveRegistry.shared.machineDirectory(for: mac.id),
                  let approvedRoot = ExternalDriveRegistry.shared.rootFolder(for: mac.id) else { return false }
            return MachineStorageSafety.isRegularFile(dir.appendingPathComponent("disk.img"), within: approvedRoot)
        }
        return MachineStorageSafety.isRegularFile(directory(for: mac.id).appendingPathComponent("disk.img"), within: Self.root)
    }
    /// Where Finder file sharing puts what the user drops on Henge.
    nonisolated static var inbox: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func collectImports() {
        Task { await collect() }
    }

    private func collect() async {
        guard importing == nil, let items = try? FileManager.default.contentsOfDirectory(at: Self.inbox, includingPropertiesForKeys: nil) else { return }
        for folder in items where Self.hasDisk(folder) && Self.required.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
            await adopt(folder, move: true)
        }
    }

    /// A folder chosen in the Files picker: copied (it may be on another volume).
    func importFolder(_ folder: URL) {
        Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            await adopt(folder, move: false)
        }
    }

    private func adopt(_ folder: URL, move: Bool) async {
        var createdDirectory: URL?
        do {
            let approvedSource = move ? Self.inbox : folder
            guard MachineStorageSafety.isSafeDirectory(folder, within: approvedSource) else {
                throw message("Folder contains an unsafe symbolic link and cannot be imported.")
            }
            let missing = Self.required.filter {
                !MachineStorageSafety.isRegularFile(folder.appendingPathComponent($0), within: approvedSource)
            }
            let rawDisk = folder.appendingPathComponent("disk.img")
            let packedDisk = folder.appendingPathComponent(Self.packedDisk)
            let hasRawDisk = MachineStorageSafety.isRegularFile(rawDisk, within: approvedSource)
            let hasPackedDisk = MachineStorageSafety.isRegularFile(packedDisk, within: approvedSource)
            guard missing.isEmpty, hasRawDisk || hasPackedDisk else {
                throw message("Folder is missing required regular files: \((missing + ((hasRawDisk || hasPackedDisk) ? [] : ["disk.img"])).joined(separator: ", ")).")
            }
            let data = try Data(contentsOf: folder.appendingPathComponent("machine.json"))
            let info = try JSONDecoder().decode(MachineFile.self, from: data)
            guard info.hasValidRAM else { throw message("Invalid RAM configuration in machine.json; must be between 1024 and 16384 MB.") }
            guard info.softwareIdentity?.isValid != false else { throw message("This Mac's software identity is invalid.") }
            var mac = VirtualMac(name: info.name ?? folder.lastPathComponent, ecid: info.ecid, seed: info.seed ?? 0,
                                 ramMB: info.ramMB ?? 2048, diskBytes: 0, cpuCount: info.cpuCount,
                                 hardwareProductName: info.hardwareProductName,
                                 hardwareModelID: info.hardwareModelID,
                                 hardwareBoardID: info.hardwareBoardID,
                                 hardwareChipName: info.hardwareChipName,
                                 hardwareSerial: info.hardwareSerial,
                                 hardwareMLB: info.hardwareMLB,
                                 hardwareMacAddress: info.hardwareMacAddress,
                                 softwareIdentity: info.softwareIdentity)
            _ = mac.ensureHardwareIdentity()
            importing = mac.name
            unpacked = 0
            let dest = mac.directory
            let fm = FileManager.default
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            createdDirectory = dest
            try Data().write(to: dest.appendingPathComponent(Self.installingMarker))
            excludeFromBackup()
            for name in Self.required {
                let from = folder.appendingPathComponent(name)
                try fm.copyItem(at: from, to: dest.appendingPathComponent(name))
            }
            if hasRawDisk {
                if move { try fm.moveItem(at: rawDisk, to: mac.disk) }
                else { try fm.copyItem(at: rawDisk, to: mac.disk) }
            } else {
                let target = mac.disk.path, source = packedDisk.path
                let ok = await Task.detached { () -> Bool in
                    hv_sparse_unpack(source, target, { done, total, _ in
                        let fraction = Double(done) / Double(max(total, 1))
                        Task { @MainActor in Machines.shared.unpacked = fraction }
                    }, nil) == 0
                }.value
                guard ok else { throw message("Could not unpack compressed disk image (possibly insufficient free space).") }
            }
            _ = try? MachineStorageSafety.removeRegularFile(dest.appendingPathComponent(Self.installingMarker), approvedRoot: Self.root)
            Self.writePortableManifest(for: mac, in: dest)
            if move {
                for name in Self.required {
                    _ = try? MachineStorageSafety.removeRegularFile(folder.appendingPathComponent(name), approvedRoot: approvedSource)
                }
                if !hasRawDisk {
                    _ = try? MachineStorageSafety.removeRegularFile(packedDisk, approvedRoot: approvedSource)
                }
                MachineStorageSafety.removeEmptyDirectory(folder, within: approvedSource)
            }
            mac.diskBytes = (try? fm.attributesOfItem(atPath: mac.disk.path)[.size] as? Int64) ?? 0
            all.append(mac)
            save()
            HengeLog.log("machines", "imported \(mac.name) (ECID \(mac.ecid), \(mac.diskBytes >> 30) GB disk)")
        } catch {
            if let createdDirectory {
                _ = try? Self.safelyDeleteMachineFiles(in: createdDirectory, allowRemovingDirectory: true, approvedRoot: Self.root)
            }
            lastError = error.localizedDescription
            HengeLog.log("machines", "import of \(folder.lastPathComponent) failed: \(error.localizedDescription)")
        }
        importing = nil
    }

    func export(_ mac: VirtualMac) {
        guard exporting == nil, importing == nil else { return }
        exporting = mac.name
        exported = 0
        lastExport = nil
        lastError = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                exporting = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do { lastExport = try await writeExport(mac) } catch {
                lastError = error.localizedDescription
                HengeLog.log("machines", "export of \(mac.name) failed: \(error.localizedDescription)")
            }
        }
    }

    private func writeExport(_ mac: VirtualMac) async throws -> URL {
        if mac.isExternal && !ensureExternalAccess(for: mac) {
            throw message("Connect \"\(mac.externalDriveName ?? "External Drive")\" before exporting \"\(mac.name)\".")
        }
        let fm = FileManager.default
        let exports = Self.inbox.appendingPathComponent("Exports", isDirectory: true)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        guard MachineStorageSafety.isSafeDirectory(exports, within: Self.inbox) else {
            throw message("Export folder contains an unsafe symbolic link; export aborted.")
        }
        let safeName = MachineStorageSafety.exportFolderName(mac.name, fallbackID: mac.id)
        let final = exports.appendingPathComponent(safeName, isDirectory: true)
        let partial = exports.appendingPathComponent(UUID().uuidString + ".moving", isDirectory: true)
        if fm.fileExists(atPath: final.path) {
            guard MachineStorageSafety.isOwnedMachineDirectory(
                final, within: Self.inbox, matchingECID: mac.ecid
            ),
                  MachineStorageSafety.containsOnlyMachineEntries(final, within: Self.inbox) else {
                throw message("Export destination folder contains unknown files; existing data was not overwritten or deleted.")
            }
        }
        let used = Int(mac.bytesUsed)
        let free = ExternalInstallStorage.volumeFreeBytes(at: Self.inbox)
        let needed = Int64(used) + (256 << 20)
        if free > 0 && free < needed {
            throw message("Exporting \"\(mac.name)\" requires about \(ByteText.string(UInt64(needed))) of free space, but this \(Device.name) currently has \(ByteText.string(UInt64(free))) available. Deleting downloaded macOS restore images can free about 16 GB.")
        }
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        var packed = false
        var backupIdentity: MachineStorageSafety.DirectoryIdentity?
        do {
            let marker = try MachineStorageSafety.openRegularFile(
                partial.appendingPathComponent(Self.installingMarker), approvedRoot: Self.inbox,
                flags: O_WRONLY | O_CREAT | O_EXCL
            )
            close(marker)
            Self.writePortableManifest(for: mac, in: partial)
            try fm.copyItem(at: mac.rom, to: partial.appendingPathComponent("AVPBooter.vmapple2.bin"))
            try fm.copyItem(at: mac.aux, to: partial.appendingPathComponent("auxiliary.bin"))
            let source = mac.disk.path, target = partial.appendingPathComponent(Self.packedDisk).path
            let ok = await Task.detached { () -> Bool in
                hv_sparse_pack_progress(source, target, { done, total, _ in
                    let fraction = Double(done) / Double(max(total, 1))
                    Task { @MainActor in Machines.shared.exported = fraction }
                }, nil) == 0
            }.value
            guard ok else { throw message("Could not write disk image (possibly insufficient free space).") }
            packed = true
            _ = try MachineStorageSafety.removeRegularFile(partial.appendingPathComponent(Self.installingMarker), approvedRoot: Self.inbox)
            Self.writePortableManifest(for: mac, in: partial)
            backupIdentity = try MachineStorageSafety.commitMachineExport(
                from: partial, to: final, approvedRoot: Self.inbox, matchingECID: mac.ecid
            )
        } catch {
            if !packed {
                _ = try? Self.safelyDeleteMachineFiles(in: partial, allowRemovingDirectory: true, approvedRoot: Self.inbox)
            }
            throw error
        }
        if let backupIdentity {
            do {
                _ = try MachineStorageSafety.deleteMachineFiles(
                    in: partial, approvedRoot: Self.inbox, allowRemovingDirectory: true,
                    matchingIdentity: backupIdentity
                )
            } catch {
                HengeLog.log("machines", "export committed; preserving previous backup at \(partial.path): \(error.localizedDescription)")
            }
        }
        HengeLog.log("machines", "exported \(mac.name) to \(final.path)")
        return final
    }

    func add(_ mac: VirtualMac) {
        var prepared = mac
        _ = prepared.ensureHardwareIdentity()
        clearEjectedFlag(for: prepared.id)
        all.removeAll { $0.id == prepared.id }
        all.append(prepared)
        save()
    }

    func update(_ mac: VirtualMac) {
        guard let i = all.firstIndex(where: { $0.id == mac.id }) else { return }
        all[i] = mac
        save()
        if mac.isAvailable {
            Self.writePortableManifest(for: mac, in: mac.directory)
        }
    }

    /// Expands an existing Mac's virtual disk (`disk.img`) up to 512 GB, relocates any trailing
    /// `Apple_APFS_Recovery` partition to the new end of the disk, and updates both GPT tables.
    func expandDisk(_ mac: VirtualMac, toGB targetGB: Int, onComplete: @escaping (VirtualMac) -> Void = { _ in }) {
        guard !Self.isVMRunning && !isBusy else {
            lastError = "Shut down the running macOS and wait for current operations to finish before resizing the disk."
            return
        }
        let safeGB = min(max(64, targetGB), 512)
        let newBytes = Int64(safeGB) << 30
        if mac.isExternal && !ensureExternalAccess(for: mac) {
            lastError = "Connect \"\(mac.externalDriveName ?? "External Drive")\" before resizing the disk."
            return
        }
        let diskURL = mac.disk
        let approvedRoot = mac.isExternal ? ExternalDriveRegistry.shared.rootFolder(for: mac.id) : Self.root
        let driveTarget = mac.isExternal ? ExternalDriveRegistry.shared.driveTarget(for: mac.id) : nil
        guard let approvedRoot, !mac.isExternal || driveTarget != nil else {
            lastError = "Could not verify storage permissions for \"\(mac.name)\"."
            return
        }

        resizing = mac.name
        lastError = nil
        statusNotice = nil

        Task {
            defer { resizing = nil }
            do {
                try await Self.performDiskExpansion(
                    diskURL: diskURL,
                    newBytes: newBytes,
                    approvedRoot: approvedRoot,
                    validating: driveTarget
                )
                var updated = mac
                updated.diskBytes = newBytes
                update(updated)
                statusNotice = "Expanded \"\(mac.name)\" disk to \(safeGB) GB. Start macOS and run in Terminal: sudo diskutil apfs resizeContainer disk0s2 0"
                HengeLog.log("machines", "expanded \(mac.name) disk to \(safeGB) GB")
                onComplete(updated)
            } catch {
                lastError = error.localizedDescription
                HengeLog.log("machines", "disk resize for \(mac.name) failed: \(error.localizedDescription)")
            }
        }
    }

    nonisolated private static func performDiskExpansion(
        diskURL: URL,
        newBytes: Int64,
        approvedRoot: URL,
        validating driveTarget: ExternalDriveTarget?
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fd = try MachineStorageSafety.openRegularFile(
                diskURL, approvedRoot: approvedRoot, flags: O_RDWR, validating: driveTarget
            )
            defer { close(fd) }

            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size > 0 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not read current disk size."])
            }
            let oldBytes = Int64(st.st_size)
            guard newBytes > oldBytes else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "New disk size must be larger than the current disk (\(oldBytes >> 30) GB). Shrinking an existing macOS volume is not supported."])
            }
            guard newBytes % 512 == 0 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Target disk size must be 512-byte sector aligned."])
            }

            let deltaBytes = newBytes - oldBytes
            let freeBytes = ExternalInstallStorage.volumeFreeBytes(at: diskURL.deletingLastPathComponent())
            let supportsSparse = (try? diskURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsSparseFilesKey]))?.volumeSupportsSparseFiles ?? true
            let requiredFree = supportsSparse ? (256 << 20) : (deltaBytes + (512 << 20))
            if freeBytes > 0 && freeBytes < requiredFree {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Insufficient free storage to expand disk (need about \(ByteText.string(UInt64(requiredFree))), \(ByteText.string(UInt64(freeBytes))) available)."])
            }

            var mbr = Data(count: 512)
            let mbrRead = mbr.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 512, 0) }
            guard mbrRead == 512 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to read Protective MBR."])
            }

            var primaryGPT = Data(count: 512)
            let gptRead = primaryGPT.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 512, 512) }
            guard gptRead == 512, String(bytes: primaryGPT.prefix(8), encoding: .ascii) == "EFI PART" else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid or missing GPT partition header in disk.img."])
            }

            let headerSize = Int(readUInt32LE(primaryGPT, at: 12))
            guard headerSize >= 92, headerSize <= 512 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported GPT header size (\(headerSize))."])
            }
            let oldAltLBA = readUInt64LE(primaryGPT, at: 32)
            let partEntryLBA = readUInt64LE(primaryGPT, at: 72)
            let numEntries = Int(readUInt32LE(primaryGPT, at: 80))
            let entrySize = Int(readUInt32LE(primaryGPT, at: 84))
            let partArrayBytes = numEntries * entrySize
            guard partArrayBytes > 0, partArrayBytes <= 1024 * 1024 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid GPT partition entry table size."])
            }

            var partEntries = Data(count: partArrayBytes)
            let entriesRead = partEntries.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress, partArrayBytes, off_t(partEntryLBA) * 512)
            }
            guard entriesRead == partArrayBytes else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to read GPT partition entries."])
            }

            guard ftruncate(fd, off_t(newBytes)) == 0 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to extend disk.img (check free storage space)."])
            }

            let newTotalSectors = UInt64(newBytes) / 512
            let partArraySectors = UInt64((partArrayBytes + 511) / 512)
            let newAltLBA = newTotalSectors - 1
            let newBackupPartEntryLBA = newAltLBA - partArraySectors
            let newLastUsableLBA = newBackupPartEntryLBA - 1

            // Relocate trailing Apple_APFS_Recovery partition (e.g. disk0s3) to the new end of the disk
            // so macOS can grow disk0s2 directly into the unallocated gap without disabling SIP.
            let apfsRecoveryGUID = Data([
                0x72, 0x76, 0x63, 0x52, // 52637672-7900-11AA-AA11-00306543ECAC
                0x00, 0x79,
                0xAA, 0x11,
                0xAA, 0x11,
                0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC
            ])
            var highestEntryIndex: Int?
            var highestEndLBA: UInt64 = 0
            for idx in 0..<numEntries {
                let base = idx * entrySize
                let typeGUID = partEntries.subdata(in: base..<(base + 16))
                if typeGUID.allSatisfy({ $0 == 0 }) { continue }
                let endLBA = readUInt64LE(partEntries, at: base + 40)
                if endLBA > highestEndLBA {
                    highestEndLBA = endLBA
                    highestEntryIndex = idx
                }
            }

            if let lastIdx = highestEntryIndex {
                let base = lastIdx * entrySize
                let typeGUID = partEntries.subdata(in: base..<(base + 16))
                let oldStartLBA = readUInt64LE(partEntries, at: base + 32)
                let oldEndLBA = readUInt64LE(partEntries, at: base + 40)
                if typeGUID == apfsRecoveryGUID, oldEndLBA >= oldStartLBA {
                    let partSectors = oldEndLBA - oldStartLBA + 1
                    let maxRelocatableSectors = UInt64(16 << 30) / 512
                    if partSectors <= maxRelocatableSectors, newLastUsableLBA > oldEndLBA {
                        let rawNewStartLBA = newLastUsableLBA + 1 - partSectors
                        let newStartLBA = (rawNewStartLBA / 8) * 8
                        let newEndLBA = newStartLBA + partSectors - 1
                        if newStartLBA > oldEndLBA, newEndLBA <= newLastUsableLBA {
                            let totalCopyBytes = Int64(partSectors) * 512
                            let oldByteOffset = off_t(oldStartLBA) * 512
                            let newByteOffset = off_t(newStartLBA) * 512
                            let chunkSize = 4 << 20
                            let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
                            defer { buf.deallocate() }
                            var copied: Int64 = 0
                            while copied < totalCopyBytes {
                                let toRead = Int(min(Int64(chunkSize), totalCopyBytes - copied))
                                let r = pread(fd, buf, toRead, oldByteOffset + off_t(copied))
                                if r < 0 && errno == EINTR { continue }
                                guard r > 0 else {
                                    throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to read recovery partition during disk expansion."])
                                }
                                var written = 0
                                while written < r {
                                    let w = pwrite(fd, buf.advanced(by: written), r - written, newByteOffset + off_t(copied) + off_t(written))
                                    if w < 0 && errno == EINTR { continue }
                                    guard w > 0 else {
                                        throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to relocate recovery partition to new disk end."])
                                    }
                                    written += w
                                }
                                copied += Int64(r)
                            }
                            // Clear stale APFS superblocks at the old recovery offset
                            let wipeBytes = Int(min(totalCopyBytes, 64 << 20))
                            memset(buf, 0, min(wipeBytes, chunkSize))
                            var wiped = 0
                            while wiped < wipeBytes {
                                let toWipe = min(chunkSize, wipeBytes - wiped)
                                let w = pwrite(fd, buf, toWipe, oldByteOffset + off_t(wiped))
                                if w < 0 && errno == EINTR { continue }
                                guard w > 0 else { break }
                                wiped += w
                            }
                            writeUInt64LE(newStartLBA, into: &partEntries, at: base + 32)
                            writeUInt64LE(newEndLBA, into: &partEntries, at: base + 40)
                        }
                    }
                }
            }

            // Update Protective MBR partition size if entry 0 is GPT protective (0xEE)
            if mbr[446 + 4] == 0xEE {
                let mbrSectors = UInt32(min(newTotalSectors - 1, 0xFFFF_FFFF))
                writeUInt32LE(mbrSectors, into: &mbr, at: 446 + 12)
                let mbrWritten = mbr.withUnsafeBytes { pwrite(fd, $0.baseAddress, 512, 0) }
                guard mbrWritten == 512 else {
                    throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write updated Protective MBR."])
                }
            }

            // Write updated Primary GPT Partition Entry Array at partEntryLBA (usually LBA 2)
            let primaryEntriesWritten = partEntries.withUnsafeBytes {
                pwrite(fd, $0.baseAddress, partArrayBytes, off_t(partEntryLBA) * 512)
            }
            guard primaryEntriesWritten == partArrayBytes else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write primary GPT partition entries."])
            }

            // Write Backup Partition Entry Array near the new end of the disk
            let backupEntriesWritten = partEntries.withUnsafeBytes {
                pwrite(fd, $0.baseAddress, partArrayBytes, off_t(newBackupPartEntryLBA) * 512)
            }
            guard backupEntriesWritten == partArrayBytes else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write backup GPT partition entries."])
            }

            let partArrayCRC = gptCRC32(partEntries, length: partArrayBytes)

            // Update and checksum Primary GPT Header at LBA 1
            writeUInt64LE(1, into: &primaryGPT, at: 24)
            writeUInt64LE(newAltLBA, into: &primaryGPT, at: 32)
            writeUInt64LE(newLastUsableLBA, into: &primaryGPT, at: 48)
            writeUInt32LE(partArrayCRC, into: &primaryGPT, at: 88)
            writeUInt32LE(0, into: &primaryGPT, at: 16)
            let primaryCRC = gptCRC32(primaryGPT, length: headerSize)
            writeUInt32LE(primaryCRC, into: &primaryGPT, at: 16)
            let primaryWritten = primaryGPT.withUnsafeBytes { pwrite(fd, $0.baseAddress, 512, 512) }
            guard primaryWritten == 512 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write updated primary GPT header."])
            }

            // Build, checksum, and write Backup GPT Header at newAltLBA
            var backupGPT = primaryGPT
            writeUInt64LE(newAltLBA, into: &backupGPT, at: 24)
            writeUInt64LE(1, into: &backupGPT, at: 32)
            writeUInt64LE(newLastUsableLBA, into: &backupGPT, at: 48)
            writeUInt64LE(newBackupPartEntryLBA, into: &backupGPT, at: 72)
            writeUInt32LE(partArrayCRC, into: &backupGPT, at: 88)
            writeUInt32LE(0, into: &backupGPT, at: 16)
            let backupCRC = gptCRC32(backupGPT, length: headerSize)
            writeUInt32LE(backupCRC, into: &backupGPT, at: 16)
            let backupWritten = backupGPT.withUnsafeBytes {
                pwrite(fd, $0.baseAddress, 512, off_t(newAltLBA) * 512)
            }
            guard backupWritten == 512 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write updated backup GPT header."])
            }

            // Clear old backup GPT header signature so stale headers do not remain mid-disk
            if oldAltLBA > 1 && oldAltLBA < newBackupPartEntryLBA {
                let zeros = Data(count: 512)
                _ = zeros.withUnsafeBytes { pwrite(fd, $0.baseAddress, 512, off_t(oldAltLBA) * 512) }
            }

            guard fsync(fd) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }.value
    }

    private nonisolated static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        }
    }

    private nonisolated static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        data.subdata(in: offset..<(offset + 8)).withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))
        }
    }

    private nonisolated static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    private nonisolated static func writeUInt64LE(_ value: UInt64, into data: inout Data, at offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 8), with: $0) }
    }

    private nonisolated static func gptCRC32(_ data: Data, length: Int) -> UInt32 {
        data.prefix(length).withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(length)))
        }
    }

    @discardableResult
    func ejectExternalMac(_ id: UUID, markAsExplicitlyEjected: Bool = true) -> Bool {
        guard !Self.isVMRunning && !isBusy else {
            lastError = "Shut down the running macOS and wait for current operations to finish before safely ejecting."
            return false
        }
        guard let mac = all.first(where: { $0.id == id }), mac.isExternal else {
            return false
        }
        let macRoot = ExternalDriveRegistry.shared.rootFolder(for: id)
        all.removeAll { $0.id == id }
        let otherOnSameDrive: Bool = {
            guard let macRoot else { return false }
            return all.contains { other in
                other.isExternal && ExternalDriveRegistry.shared.rootFolder(for: other.id).map {
                    ExternalDriveRegistry.isSameVolumeOrPath($0, macRoot)
                } == true
            }
        }()
        if otherOnSameDrive {
            ExternalDriveRegistry.shared.unregister(
                id: id,
                releaseEvenIfMounted: true,
                keepURL: ExternalInstallStorage.shared.folderURL
            )
            if markAsExplicitlyEjected {
                var ejected = explicitlyEjectedIDs
                ejected.insert(id)
                explicitlyEjectedIDs = ejected
            }
            statusNotice = "Unmounted \"\(mac.name)\" from this \(Device.name) (SSD data remains intact). Because other Macs on the same drive are still mounted, go to Settings → Safely Eject SSD before unplugging the USB-C drive."
        } else {
            ExternalDriveRegistry.shared.unregister(
                id: id,
                releaseEvenIfMounted: true,
                keepURL: nil
            )
            ExternalInstallStorage.shared.unbindDriveIfMatching(macRoot, fallbackName: mac.externalDriveName)
            if let macRoot {
                ExternalDriveRegistry.shared.forceReleaseAllScopes(matching: macRoot)
            }
            if ExternalInstallStorage.shared.isConfigured && markAsExplicitlyEjected {
                var ejected = explicitlyEjectedIDs
                ejected.insert(id)
                explicitlyEjectedIDs = ejected
            } else {
                clearEjectedFlag(for: id)
            }
            statusNotice = "Safely ejected \"\(mac.name)\". All system and user data on the external SSD remains intact; you can now safely unplug the drive."
        }
        save()
        lastError = nil
        HengeLog.log("machines", "safely ejected external Mac \(mac.name) (\(id))")
        return true
    }

    @discardableResult
    func ejectAllExternalMacs(
        on driveURL: URL?,
        markAsExplicitlyEjected: Bool = true,
        keepURL: URL? = nil,
        onlyDirectories: Set<String>? = nil
    ) -> Int {
        var matchedIDs: [UUID] = []
        for mac in all where mac.isExternal {
            if let onlyDirectories, !onlyDirectories.contains(ExternalDriveRegistry.canonicalPath(mac.directory)) {
                continue
            }
            if let driveURL {
                if let root = ExternalDriveRegistry.shared.rootFolder(for: mac.id),
                   ExternalDriveRegistry.isSameVolumeOrPath(root, driveURL) {
                    matchedIDs.append(mac.id)
                }
            } else {
                matchedIDs.append(mac.id)
            }
        }
        guard !matchedIDs.isEmpty else { return 0 }
        var ejected = explicitlyEjectedIDs
        for id in matchedIDs {
            ExternalDriveRegistry.shared.unregister(id: id, releaseEvenIfMounted: true, keepURL: keepURL)
            if markAsExplicitlyEjected { ejected.insert(id) } else { ejected.remove(id) }
        }
        explicitlyEjectedIDs = ejected
        let idSet = Set(matchedIDs)
        all.removeAll { idSet.contains($0.id) }
        save()
        return matchedIDs.count
    }

    func deleteMacAsync(_ id: UUID, deleteExternalFiles: Bool, onComplete: @escaping (Bool) -> Void = { _ in }) {
        guard !Self.isVMRunning && !isBusy else {
            lastError = "Shut down the running macOS and wait for current operations to finish before deleting."
            onComplete(false)
            return
        }
        guard let mac = all.first(where: { $0.id == id }) else {
            onComplete(false)
            return
        }
        if mac.isExternal && !deleteExternalFiles {
            let ok = ejectExternalMac(id)
            onComplete(ok)
            return
        }

        deleting = mac.name
        lastError = nil
        statusNotice = nil
        let isExternal = mac.isExternal
        let dir = isExternal ? mac.directory : Self.directory(for: id)
        let allowRemoveDir = !isExternal || (mac.externalRelativePath != ".")
        let available = !isExternal || mac.isAvailable
        let approvedRoot = isExternal ? ExternalDriveRegistry.shared.rootFolder(for: id) : Self.root
        let target = isExternal ? ExternalDriveRegistry.shared.driveTarget(for: id) : nil

        Task.detached(priority: .userInitiated) {
            var freedBytes: Int64 = 0
            var deleteError: Error?
            if available, let approvedRoot, !isExternal || target != nil {
                do {
                    freedBytes = try Self.safelyDeleteMachineFiles(
                        in: dir, allowRemovingDirectory: allowRemoveDir,
                        approvedRoot: approvedRoot, validating: target
                    )
                } catch {
                    deleteError = error
                }
            } else {
                deleteError = NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "External SSD is inaccessible; virtual Mac files were not deleted and the entry was kept."])
            }
            let finalFreed = freedBytes
            let finalError = deleteError
            await MainActor.run {
                self.deleting = nil
                if let finalError {
                    self.lastError = "Failed to delete \"\(mac.name)\": \(finalError.localizedDescription)"
                    HengeLog.log("machines", "delete of \(mac.name) failed: \(finalError.localizedDescription)")
                    onComplete(false)
                    return
                }
                if isExternal {
                    ExternalDriveRegistry.shared.unregister(
                        id: id,
                        releaseEvenIfMounted: true,
                        keepURL: ExternalInstallStorage.shared.folderURL
                    )
                    self.clearEjectedFlag(for: id)
                }
                self.all.removeAll { $0.id == id }
                self.save()
                if isExternal {
                    self.statusNotice = "Permanently deleted \"\(mac.name)\" from the external SSD (freed \(ByteText.string(UInt64(max(finalFreed, 0))))); other personal files on the SSD were preserved."
                } else {
                    self.statusNotice = "Deleted \"\(mac.name)\", freeing \(ByteText.string(UInt64(max(finalFreed, 0))))."
                }
                HengeLog.log("machines", "deleted Mac \(mac.name) (external=\(isExternal), freed=\(finalFreed))")
                onComplete(true)
            }
        }
    }

    func delete(_ id: UUID, deleteExternalFiles: Bool = false) {
        deleteMacAsync(id, deleteExternalFiles: deleteExternalFiles)
    }

    @discardableResult
    func ensureExternalAccess(for mac: VirtualMac) -> Bool {
        guard mac.isExternal, let bookmark = mac.externalFolderBookmark else {
            return FileManager.default.fileExists(atPath: mac.disk.path)
        }
        guard let resolved = ExternalDriveRegistry.shared.resolveAndRegister(
            id: mac.id,
            bookmark: bookmark,
            relativePath: mac.externalRelativePath
        ) else {
            objectWillChange.send()
            return false
        }
        if let refreshed = resolved.refreshedBookmark,
           let idx = all.firstIndex(where: { $0.id == mac.id }) {
            all[idx].externalFolderBookmark = refreshed
            all[idx].externalDriveName = ExternalInstallStorage.volumeName(at: resolved.folder)
            save()
        }
        let dir = mac.directory
        let ok = MachineStorageSafety.isSafeDirectory(dir, within: resolved.folder)
            && Self.isValidPortableFolder(dir)
            && ((try? Data(contentsOf: dir.appendingPathComponent("machine.json")))
                .flatMap { try? JSONDecoder().decode(MachineFile.self, from: $0) }
                .map { $0.hasValidRAM && $0.ecid == mac.ecid } ?? false)
        objectWillChange.send()
        return ok
    }

    @discardableResult
    func reconnectExternal(_ mac: VirtualMac, to pickedURL: URL) -> Bool {
        _ = ExternalDriveRegistry.shared.retainScope(for: pickedURL)
        let fm = FileManager.default
        let resolvedDir = ExternalDriveRegistry.resolveMachineDirectory(in: pickedURL, for: mac.id, relativePath: mac.externalRelativePath)
        var candidateDir: URL?
        if fm.fileExists(atPath: resolvedDir.appendingPathComponent("disk.img").path) {
            candidateDir = resolvedDir
        } else if fm.fileExists(atPath: pickedURL.appendingPathComponent("disk.img").path) {
            candidateDir = pickedURL
        } else {
            let searchDirs = [pickedURL.appendingPathComponent("HengeMachines", isDirectory: true), pickedURL]
            for root in searchDirs where candidateDir == nil {
                guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
                for child in children where Self.isValidPortableFolder(child) {
                    if let data = try? Data(contentsOf: child.appendingPathComponent("machine.json")),
                       let info = try? JSONDecoder().decode(MachineFile.self, from: data),
                       (info.id == mac.id || info.ecid == mac.ecid) {
                        candidateDir = child
                        break
                    }
                }
            }
        }
        guard let matchedDir = candidateDir else {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "Could not find disk image (disk.img) for \"\(mac.name)\" in that folder."
            return false
        }
        guard MachineStorageSafety.isSafeDirectory(matchedDir, within: pickedURL),
              Self.isValidPortableFolder(matchedDir),
              let manifestData = try? Data(contentsOf: matchedDir.appendingPathComponent("machine.json")),
              let manifest = try? JSONDecoder().decode(MachineFile.self, from: manifestData),
              manifest.hasValidRAM, manifest.ecid == mac.ecid else {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "That folder is not a complete installation of \"\(mac.name)\" or has an invalid RAM configuration; not reattached."
            return false
        }
        let bookmarkTarget = pickedURL
        let pickedCanon = ExternalDriveRegistry.canonicalPath(pickedURL)
        let matchedCanon = ExternalDriveRegistry.canonicalPath(matchedDir)
        let matchedParentCanon = ExternalDriveRegistry.canonicalPath(matchedDir.deletingLastPathComponent())
        let hmCanon = ExternalDriveRegistry.canonicalPath(pickedURL.appendingPathComponent("HengeMachines", isDirectory: true))
        let newRelativePath: String?
        if matchedCanon == pickedCanon {
            newRelativePath = "."
        } else if matchedParentCanon == hmCanon {
            newRelativePath = (matchedDir.lastPathComponent == mac.id.uuidString)
                ? nil
                : "HengeMachines/\(matchedDir.lastPathComponent)"
        } else if pickedURL.lastPathComponent == "HengeMachines",
                  matchedDir.lastPathComponent == mac.id.uuidString {
            newRelativePath = nil
        } else {
            newRelativePath = matchedDir.lastPathComponent
        }
        do {
            let bookmark = try bookmarkTarget.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let name = ExternalInstallStorage.volumeName(at: bookmarkTarget)
            ExternalDriveRegistry.shared.register(id: mac.id, folderURL: bookmarkTarget, relativePath: newRelativePath)
            clearEjectedFlag(for: mac.id)
            if let idx = all.firstIndex(where: { $0.id == mac.id }) {
                all[idx].externalFolderBookmark = bookmark
                all[idx].externalDriveName = name
                all[idx].externalRelativePath = newRelativePath
                save()
            }
            lastError = nil
            statusNotice = nil
            objectWillChange.send()
            HengeLog.log("machines", "reconnected external Mac \(mac.name) to \(name)")
            return true
        } catch {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = error.localizedDescription
            return false
        }
    }

    func moveStorage(_ mac: VirtualMac, toExternal: Bool, onComplete: @escaping (VirtualMac) -> Void = { _ in }) {
        guard !Self.isVMRunning && !isBusy else { return }
        moving = mac.name
        moved = 0
        lastError = nil
        statusNotice = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                moving = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                let updated = try await performMoveStorage(mac, toExternal: toExternal)
                onComplete(updated)
            } catch {
                lastError = error.localizedDescription
                HengeLog.log("machines", "move of \(mac.name) failed: \(error.localizedDescription)")
            }
        }
    }

    private func performMoveStorage(_ mac: VirtualMac, toExternal: Bool) async throws -> VirtualMac {
        guard mac.isExternal != toExternal else { return mac }
        let fm = FileManager.default
        if toExternal {
            ExternalInstallStorage.shared.refreshConnection()
            guard ExternalInstallStorage.shared.isConfigured,
                  ExternalInstallStorage.shared.isConnected,
                  let extFolder = ExternalInstallStorage.shared.folderURL,
                  let bookmark = ExternalInstallStorage.shared.bookmarkData else {
                throw message("Connect and select an external SSD folder in Install or Settings first.")
            }
            let driveName = ExternalInstallStorage.shared.configuredName ?? "External SSD"
            let needed = ExternalInstallStorage.shared.supportsSparseFiles ? (mac.bytesUsed + (512 << 20)) : (mac.diskBytes + (512 << 20))
            let free = ExternalInstallStorage.shared.freeBytes
            if free > 0 && free < needed {
                throw message("Moving \"\(mac.name)\" to \"\(driveName)\" requires about \(ByteText.string(UInt64(needed))) of free space, but only \(ByteText.string(UInt64(free))) is available.")
            }
            let sourceDir = Self.directory(for: mac.id)
            guard let target = ExternalInstallStorage.shared.currentDriveTarget(),
                  MachineStorageSafety.isOwnedMachineDirectory(sourceDir, within: Self.root, matchingECID: mac.ecid),
                  let machinesRoot = ExternalInstallStorage.shared.externalMachinesRoot else {
                throw message("Could not verify access scope for the source virtual Mac or external SSD; data was not moved.")
            }
            let targetDir = machinesRoot.appendingPathComponent(mac.id.uuidString, isDirectory: true)
            try fm.createDirectory(at: machinesRoot, withIntermediateDirectories: true)
            guard MachineStorageSafety.isSafeDirectory(machinesRoot, within: extFolder) else {
                throw message("Destination folder contains an unsafe symbolic link; data was not moved.")
            }
            if fm.fileExists(atPath: targetDir.path) {
                guard MachineStorageSafety.isOwnedMachineDirectory(targetDir, within: extFolder, matchingECID: mac.ecid),
                      MachineStorageSafety.containsOnlyMachineEntries(targetDir, within: extFolder) else {
                    throw message("Destination folder contains unknown files or another virtual Mac; existing data was not overwritten or deleted.")
                }
            }
            let partialDir = targetDir.deletingLastPathComponent().appendingPathComponent(mac.id.uuidString + ".moving", isDirectory: true)
            if fm.fileExists(atPath: partialDir.path) {
                guard MachineStorageSafety.containsOnlyMachineEntries(partialDir, within: extFolder) else {
                    throw message("Temporary move folder contains unknown files; existing data was not deleted.")
                }
                _ = try Self.safelyDeleteMachineFiles(in: partialDir, allowRemovingDirectory: true, approvedRoot: extFolder, validating: target)
            }
            try fm.createDirectory(at: partialDir, withIntermediateDirectories: true)
            let marker = try MachineStorageSafety.openRegularFile(
                partialDir.appendingPathComponent(Self.installingMarker), approvedRoot: extFolder,
                flags: O_WRONLY | O_CREAT | O_EXCL, validating: target
            )
            close(marker)
            do {
                try await Self.copyMachineFiles(
                    from: sourceDir, to: partialDir, sourceRoot: Self.root, targetRoot: extFolder,
                    targetAccess: target, sparseTarget: ExternalInstallStorage.shared.supportsSparseFiles
                ) { p in
                    Task { @MainActor in Machines.shared.moved = p }
                }
                if fm.fileExists(atPath: targetDir.path) {
                    guard MachineStorageSafety.containsOnlyMachineEntries(targetDir, within: extFolder) else {
                        throw message("Unknown files appeared in the destination folder; move stopped and data was preserved.")
                    }
                    _ = try Self.safelyDeleteMachineFiles(in: targetDir, allowRemovingDirectory: true, approvedRoot: extFolder, validating: target)
                }
                try MachineStorageSafety.promoteMachineDirectory(from: partialDir, to: targetDir, approvedRoot: extFolder, validating: target)
                _ = try? MachineStorageSafety.removeRegularFile(targetDir.appendingPathComponent(Self.installingMarker), approvedRoot: extFolder, validating: target)
            } catch {
                _ = try? Self.safelyDeleteMachineFiles(in: partialDir, allowRemovingDirectory: true, approvedRoot: extFolder, validating: target)
                throw error
            }
            let relativePath = extFolder.lastPathComponent == "HengeMachines" ? mac.id.uuidString : "HengeMachines/\(mac.id.uuidString)"
            ExternalDriveRegistry.shared.register(id: mac.id, folderURL: extFolder, relativePath: relativePath)
            clearEjectedFlag(for: mac.id)
            var updated = mac
            updated.externalFolderBookmark = bookmark
            updated.externalDriveName = driveName
            updated.externalRelativePath = relativePath
            updated.autoAdaptToHost = updated.autoAdaptToHost ?? true
            Self.writePortableManifest(for: updated, in: targetDir)
            update(updated)
            if fm.fileExists(atPath: targetDir.appendingPathComponent("disk.img").path) {
                _ = try? Self.safelyDeleteMachineFiles(in: sourceDir, allowRemovingDirectory: true, approvedRoot: Self.root)
            }
            statusNotice = "Moved \"\(mac.name)\" to external SSD \"\(driveName)\"."
            HengeLog.log("machines", "moved \(mac.name) to external drive \(driveName)")
            return updated
        } else {
            guard ensureExternalAccess(for: mac) else {
                throw message("Connect \"\(mac.externalDriveName ?? "External SSD")\" first.")
            }
            let needed = mac.bytesUsed + (1 << 30)
            let free = ExternalInstallStorage.volumeFreeBytes(at: Self.root)
            if free > 0 && free < needed {
                throw message("Moving \"\(mac.name)\" back to this \(Device.name) requires about \(ByteText.string(UInt64(needed))) of free space, but only \(ByteText.string(UInt64(free))) is available.")
            }
            let sourceDir = mac.directory
            guard let sourceRoot = ExternalDriveRegistry.shared.rootFolder(for: mac.id),
                  let sourceAccess = ExternalDriveRegistry.shared.driveTarget(for: mac.id) else {
                throw message("External SSD disconnected; data was not moved.")
            }
            let targetDir = Self.directory(for: mac.id)
            if fm.fileExists(atPath: targetDir.path) {
                guard MachineStorageSafety.isOwnedMachineDirectory(targetDir, within: Self.root, matchingECID: mac.ecid),
                      MachineStorageSafety.containsOnlyMachineEntries(targetDir, within: Self.root) else {
                    throw message("Local destination folder contains unknown files or another virtual Mac; existing data was not overwritten.")
                }
            }
            let partialDir = Self.root.appendingPathComponent(mac.id.uuidString + ".moving", isDirectory: true)
            if fm.fileExists(atPath: partialDir.path) {
                guard MachineStorageSafety.containsOnlyMachineEntries(partialDir, within: Self.root) else {
                    throw message("Local temporary move folder contains unknown files; existing data was not deleted.")
                }
                _ = try Self.safelyDeleteMachineFiles(in: partialDir, allowRemovingDirectory: true, approvedRoot: Self.root)
            }
            try fm.createDirectory(at: partialDir, withIntermediateDirectories: true)
            let marker = try MachineStorageSafety.openRegularFile(
                partialDir.appendingPathComponent(Self.installingMarker), approvedRoot: Self.root,
                flags: O_WRONLY | O_CREAT | O_EXCL
            )
            close(marker)
            excludeFromBackup()
            do {
                try await Self.copyMachineFiles(
                    from: sourceDir, to: partialDir, sourceRoot: sourceRoot, targetRoot: Self.root,
                    sourceAccess: sourceAccess, sparseTarget: true
                ) { p in
                    Task { @MainActor in Machines.shared.moved = p }
                }
                if fm.fileExists(atPath: targetDir.path) {
                    guard MachineStorageSafety.containsOnlyMachineEntries(targetDir, within: Self.root) else {
                        throw message("Unknown files appeared in the local destination folder; move stopped and data was preserved.")
                    }
                    _ = try Self.safelyDeleteMachineFiles(in: targetDir, allowRemovingDirectory: true, approvedRoot: Self.root)
                }
                try MachineStorageSafety.promoteMachineDirectory(from: partialDir, to: targetDir, approvedRoot: Self.root)
                _ = try? MachineStorageSafety.removeRegularFile(targetDir.appendingPathComponent(Self.installingMarker), approvedRoot: Self.root)
            } catch {
                _ = try? Self.safelyDeleteMachineFiles(in: partialDir, allowRemovingDirectory: true, approvedRoot: Self.root)
                throw error
            }
            var updated = mac
            updated.overrideRAMMB(updated.effectiveRAMMB)
            updated.externalFolderBookmark = nil
            updated.externalDriveName = nil
            updated.externalRelativePath = nil
            updated.autoAdaptToHost = false
            if updated.screenWidth == nil || updated.screenHeight == nil {
                (updated.screenWidth, updated.screenHeight) = Device.fittingScreen
            }
            update(updated)
            if fm.fileExists(atPath: targetDir.appendingPathComponent("disk.img").path) {
                _ = try? Self.safelyDeleteMachineFiles(
                    in: sourceDir, allowRemovingDirectory: mac.externalRelativePath != ".",
                    approvedRoot: sourceRoot, validating: sourceAccess
                )
            }
            ExternalDriveRegistry.shared.unregister(
                id: mac.id,
                releaseEvenIfMounted: true,
                keepURL: ExternalInstallStorage.shared.folderURL
            )
            statusNotice = "Moved \"\(mac.name)\" back to internal storage on this \(Device.name)."
            HengeLog.log("machines", "moved \(mac.name) to internal storage on this \(Device.name)")
            return updated
        }
    }

    nonisolated private static func copyMachineFiles(
        from sourceDir: URL,
        to targetDir: URL,
        sourceRoot: URL,
        targetRoot: URL,
        sourceAccess: ExternalDriveTarget? = nil,
        targetAccess: ExternalDriveTarget? = nil,
        sparseTarget: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            for name in ["AVPBooter.vmapple2.bin", "auxiliary.bin", "machine.json", installedMarker, "preview.jpg"] {
                let src = sourceDir.appendingPathComponent(name)
                if fm.fileExists(atPath: src.path) {
                    let input = try MachineStorageSafety.openRegularFile(src, approvedRoot: sourceRoot, validating: sourceAccess)
                    defer { close(input) }
                    let output = try MachineStorageSafety.openRegularFile(
                        targetDir.appendingPathComponent(name), approvedRoot: targetRoot,
                        flags: O_WRONLY | O_CREAT | O_EXCL, validating: targetAccess
                    )
                    defer { close(output) }
                    guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
            }
            let srcDisk = sourceDir.appendingPathComponent("disk.img").path
            let dstDisk = targetDir.appendingPathComponent("disk.img").path
            let inFD = try MachineStorageSafety.openRegularFile(URL(fileURLWithPath: srcDisk), approvedRoot: sourceRoot, validating: sourceAccess)
            defer { close(inFD) }
            var st = stat()
            guard fstat(inFD, &st) == 0, st.st_size > 0 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not read disk size."])
            }
            let total = st.st_size
            let outFD = try MachineStorageSafety.openRegularFile(
                URL(fileURLWithPath: dstDisk), approvedRoot: targetRoot,
                flags: O_CREAT | O_EXCL | O_RDWR, validating: targetAccess
            )
            defer { close(outFD) }
            guard ftruncate(outFD, total) == 0 else {
                throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Insufficient free space to allocate disk.img."])
            }
            let chunkSize = 4 << 20
            let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
            defer { buf.deallocate() }
            var offset: off_t = 0
            var lastReported = -1
            while offset < total {
                let toRead = min(Int(total - offset), chunkSize)
                let r = pread(inFD, buf, toRead, offset)
                if r < 0 && errno == EINTR { continue }
                guard r > 0 else {
                    throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to read disk during move."])
                }
                var allZero = false
                if sparseTarget && r % 8 == 0 {
                    allZero = true
                    let words = buf.bindMemory(to: UInt64.self, capacity: r / 8)
                    for i in 0..<(r / 8) where words[i] != 0 {
                        allZero = false
                        break
                    }
                }
                if !allZero {
                    var written = 0
                    while written < r {
                        let w = pwrite(outFD, buf.advanced(by: written), r - written, offset + off_t(written))
                        if w < 0 && errno == EINTR { continue }
                        guard w > 0 else {
                            throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to write disk (verify that sufficient free space is available)."])
                        }
                        written += w
                    }
                }
                offset += off_t(r)
                let pct = Int((Double(offset) / Double(total)) * 100)
                if pct != lastReported {
                    lastReported = pct
                    progress(Double(offset) / Double(total))
                }
            }
            guard fsync(outFD) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }.value
    }

    @discardableResult
    private func upsertExternalMac(
        folder: URL,
        baseURL: URL,
        relativePath: String?,
        bookmark: Data,
        driveName: String,
        allowUpdateExisting: Bool
    ) -> VirtualMac? {
        guard MachineStorageSafety.isSafeDirectory(folder, within: baseURL),
              Self.isValidPortableFolder(folder),
              let data = try? Data(contentsOf: folder.appendingPathComponent("machine.json")),
              let info = try? JSONDecoder().decode(MachineFile.self, from: data),
              info.hasValidRAM else {
            return nil
        }
        let macID = info.id ?? UUID(uuidString: folder.lastPathComponent) ?? UUID()
        if !allowUpdateExisting && explicitlyEjectedIDs.contains(macID) {
            return nil
        }
        clearEjectedFlag(for: macID)
        let marker = folder.appendingPathComponent(Self.installedMarker)
        let markerOS = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedOS = (info.osName?.isEmpty == false) ? info.osName : (markerOS.isEmpty ? nil : markerOS)
        let diskSize = (try? folder.appendingPathComponent("disk.img").resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
            ?? info.diskBytes.flatMap { $0 > 0 ? $0 : nil }
            ?? (64 << 30)

        let storedRelPath: String?
        if let rel = relativePath,
           rel.lowercased() == "hengemachines/\(macID.uuidString.lowercased())" && folder.lastPathComponent == macID.uuidString {
            storedRelPath = nil
        } else {
            storedRelPath = relativePath
        }

        if let idx = all.firstIndex(where: { $0.id == macID || ($0.isExternal && $0.ecid == info.ecid) }) {
            guard allowUpdateExisting || !all[idx].isAvailable else { return nil }
            let resolvedID = all[idx].id
            let effectiveRel: String? = (resolvedID == macID) ? storedRelPath : (relativePath ?? ".")
            all[idx].externalFolderBookmark = bookmark
            all[idx].externalDriveName = driveName
            all[idx].externalRelativePath = effectiveRel
            if let name = info.name, !name.isEmpty { all[idx].name = name }
            if let resolvedOS { all[idx].osName = resolvedOS }
            all[idx].diskBytes = diskSize
            if let v = info.hardwareProductName { all[idx].hardwareProductName = v }
            if let v = info.hardwareModelID { all[idx].hardwareModelID = v }
            if let v = info.hardwareBoardID { all[idx].hardwareBoardID = v }
            if let v = info.hardwareChipName { all[idx].hardwareChipName = v }
            if let v = info.hardwareSerial { all[idx].hardwareSerial = v }
            if let v = info.hardwareMLB { all[idx].hardwareMLB = v }
            if let v = info.hardwareMacAddress { all[idx].hardwareMacAddress = v }
            if let v = info.softwareIdentity, v.isValid { all[idx].softwareIdentity = v }
            _ = all[idx].ensureHardwareIdentity()
            if let remoteUsed = info.lastUsed {
                if let localUsed = all[idx].lastUsed {
                    all[idx].lastUsed = max(localUsed, remoteUsed)
                } else {
                    all[idx].lastUsed = remoteUsed
                }
            }
            ExternalDriveRegistry.shared.register(id: resolvedID, folderURL: baseURL, relativePath: effectiveRel)
            return all[idx]
        }

        var mac = VirtualMac(
            id: macID,
            name: info.name ?? folder.lastPathComponent,
            ecid: info.ecid,
            seed: info.seed ?? 0,
            ramMB: info.ramMB ?? Device.adaptiveGuestRAMMB,
            diskBytes: diskSize,
            osName: resolvedOS,
            lastUsed: info.lastUsed,
            reportHostIdentity: info.reportHostIdentity ?? true,
            externalFolderBookmark: bookmark,
            externalDriveName: driveName,
            autoAdaptToHost: info.portableAutoAdapt ?? true,
            externalRelativePath: storedRelPath,
            cpuCount: info.cpuCount,
            hardwareProductName: info.hardwareProductName,
            hardwareModelID: info.hardwareModelID,
            hardwareBoardID: info.hardwareBoardID,
            hardwareChipName: info.hardwareChipName,
            hardwareSerial: info.hardwareSerial,
            hardwareMLB: info.hardwareMLB,
            hardwareMacAddress: info.hardwareMacAddress,
            softwareIdentity: info.softwareIdentity
        )
        _ = mac.ensureHardwareIdentity()
        (mac.screenWidth, mac.screenHeight) = Device.fittingScreen
        ExternalDriveRegistry.shared.register(id: mac.id, folderURL: baseURL, relativePath: storedRelPath)
        all.append(mac)
        _ = try? MachineStorageSafety.removeManagedDirectory(
            folder.appendingPathComponent("restore"), approvedRoot: baseURL,
            validating: ExternalDriveRegistry.shared.driveTarget(for: mac.id)
        )
        Self.writePortableManifest(for: mac, in: folder)
        return mac
    }

    @discardableResult
    func attachExternalDrive(_ pickedURL: URL) -> Int {
        _ = ExternalDriveRegistry.shared.retainScope(for: pickedURL)
        let fm = FileManager.default
        let probe = pickedURL.appendingPathComponent(".henge_probe_\(UUID().uuidString)")
        do {
            try Data().write(to: probe)
            try? fm.removeItem(at: probe)
        } catch {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "This external drive is not writable (for example, read-only NTFS). Format it as APFS or exFAT before use."
            HengeLog.log("machines", "external drive not writable (\(pickedURL.path)): \(error.localizedDescription)")
            return 0
        }

        var candidates: [(folder: URL, relativePath: String)] = []
        if Self.isValidPortableFolder(pickedURL) {
            candidates.append((pickedURL, "."))
        } else {
            let hmDir = pickedURL.appendingPathComponent("HengeMachines", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: hmDir.path, isDirectory: &isDir), isDir.boolValue,
               let children = try? fm.contentsOfDirectory(at: hmDir, includingPropertiesForKeys: nil) {
                for child in children where Self.isValidPortableFolder(child) {
                    candidates.append((child, "HengeMachines/\(child.lastPathComponent)"))
                }
            }
            if candidates.isEmpty,
               let children = try? fm.contentsOfDirectory(at: pickedURL, includingPropertiesForKeys: nil) {
                for child in children where Self.isValidPortableFolder(child) {
                    candidates.append((child, child.lastPathComponent))
                }
            }
        }

        guard !candidates.isEmpty else {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "No portable Mac found in that folder. Select the external SSD root, the HengeMachines folder, or a Mac folder containing disk.img, auxiliary.bin, AVPBooter.vmapple2.bin, and machine.json."
            return 0
        }

        guard let bookmark = try? pickedURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "Could not save access permissions for this external drive folder."
            return 0
        }
        let driveName = ExternalInstallStorage.volumeName(at: pickedURL)
        var attachedCount = 0
        for candidate in candidates {
            if upsertExternalMac(
                folder: candidate.folder,
                baseURL: pickedURL,
                relativePath: candidate.relativePath,
                bookmark: bookmark,
                driveName: driveName,
                allowUpdateExisting: true
            ) != nil {
                attachedCount += 1
            }
        }
        guard attachedCount > 0 else {
            ExternalDriveRegistry.shared.releaseScopeIfUnused(for: pickedURL, keepURL: ExternalInstallStorage.shared.folderURL)
            lastError = "Found Mac files, but could not read machine.json."
            return 0
        }
        lastError = nil
        statusNotice = "Attached \(attachedCount) portable Mac(s) from \"\(driveName)\" (data stays on the external SSD without using internal storage)."
        save()
        objectWillChange.send()
        HengeLog.log("machines", "attached \(attachedCount) portable Mac(s) from \(driveName)")
        return attachedCount
    }

    func refreshExternalMachines(clearEjectedOnConfiguredDrive: Bool = false) {
        var changed = false
        for i in all.indices where all[i].isExternal {
            let wasAvailable = all[i].isAvailable
            if let bookmark = all[i].externalFolderBookmark,
               let resolved = ExternalDriveRegistry.shared.resolveAndRegister(
                   id: all[i].id,
                   bookmark: bookmark,
                   relativePath: all[i].externalRelativePath
               ) {
                let name = ExternalInstallStorage.volumeName(at: resolved.folder)
                if all[i].externalDriveName != name {
                    all[i].externalDriveName = name
                    changed = true
                }
                if let refreshed = resolved.refreshedBookmark {
                    all[i].externalFolderBookmark = refreshed
                    changed = true
                }
            }
            if all[i].isAvailable != wasAvailable {
                changed = true
            }
        }

        if let baseURL = ExternalInstallStorage.shared.folderURL,
           let extRoot = ExternalInstallStorage.shared.externalMachinesRoot,
           let bookmark = ExternalInstallStorage.shared.bookmarkData {
            if clearEjectedOnConfiguredDrive {
                clearAllEjectedFlags()
            }
            let driveName = ExternalInstallStorage.shared.configuredName ?? "External Drive"
            let fm = FileManager.default
            let items = (try? fm.contentsOfDirectory(at: extRoot, includingPropertiesForKeys: nil)) ?? []
            for item in items {
                let relPath = (baseURL.lastPathComponent == "HengeMachines") ? item.lastPathComponent : "HengeMachines/\(item.lastPathComponent)"
                if Self.isValidPortableFolder(item) {
                    if let added = upsertExternalMac(
                        folder: item,
                        baseURL: baseURL,
                        relativePath: relPath,
                        bookmark: bookmark,
                        driveName: driveName,
                        allowUpdateExisting: false
                    ) {
                        changed = true
                        HengeLog.log("machines", "re-listed external Mac \(added.name) on \(driveName)")
                    }
                } else if !Installer.shared.busy,
                          MachineStorageSafety.isRegularFile(item.appendingPathComponent(Self.installingMarker), within: baseURL),
                          !MachineStorageSafety.isRegularFile(item.appendingPathComponent(Self.installedMarker), within: baseURL) {
                    HengeLog.log("machines", "removing unfinished external machine \(item.lastPathComponent)")
                    _ = try? Self.safelyDeleteMachineFiles(
                        in: item, allowRemovingDirectory: true, approvedRoot: baseURL,
                        validating: ExternalInstallStorage.shared.currentDriveTarget()
                    )
                }
            }
        }

        if changed {
            save()
            objectWillChange.send()
        }
    }

    private var listURL: URL { Self.root.appendingPathComponent("machines.json") }

    private func excludeFromBackup() { Self.excludeFromBackup(Self.root) }

    nonisolated static func excludeFromBackup(_ dir: URL) {
        var url = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private var listUnreadable = false

    private func load() {
        guard let data = try? Data(contentsOf: listURL) else { return }
        guard let list = try? JSONDecoder().decode([VirtualMac].self, from: data) else {
            listUnreadable = true
            HengeLog.log("machines", "machines.json (\(data.count) bytes) could not be read")
            return
        }
        var kept: [VirtualMac] = []
        var refreshedAny = false
        for var mac in list {
            if mac.ensureHardwareIdentity() {
                refreshedAny = true
            }
            if let bookmark = mac.externalFolderBookmark {
                if let resolved = ExternalDriveRegistry.shared.resolveAndRegister(
                    id: mac.id,
                    bookmark: bookmark,
                    relativePath: mac.externalRelativePath
                ) {
                    mac.externalDriveName = ExternalInstallStorage.volumeName(at: resolved.folder)
                    if let refreshed = resolved.refreshedBookmark {
                        mac.externalFolderBookmark = refreshed
                        refreshedAny = true
                    }
                }
                kept.append(mac)
            } else if FileManager.default.fileExists(atPath: mac.disk.path) {
                if let actualSize = (try? FileManager.default.attributesOfItem(atPath: mac.disk.path)[.size] as? Int64), actualSize > 0, actualSize != mac.diskBytes {
                    mac.diskBytes = actualSize
                    refreshedAny = true
                }
                kept.append(mac)
            }
        }
        all = kept
        if refreshedAny {
            save()
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        excludeFromBackup()
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: listURL, options: .atomic) }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
