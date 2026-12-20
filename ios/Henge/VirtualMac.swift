import Foundation

enum MacHardwareIdentity {
    struct Preset: Identifiable, Hashable {
        let id: String
        let title: String
        let productName: String
        let modelID: String
        let boardID: String
        let chipName: String
    }

    static let defaultProductName = "MacBook Pro 14-inch"
    static let defaultModelID = "Mac17,13"
    static let defaultBoardID = "J714AP"
    static let defaultChipName = "Apple M5 Pro"

    static let presets: [Preset] = [
        Preset(id: "pro14m5p", title: "Pro 14\" M5 Pro", productName: "MacBook Pro 14-inch", modelID: "Mac17,13", boardID: "J714AP", chipName: "Apple M5 Pro"),
        Preset(id: "studio", title: "Mac Studio", productName: "Mac Studio", modelID: "Mac13,1", boardID: "J375cAP", chipName: "Apple M1 Max"),
        Preset(id: "mini", title: "Mac mini", productName: "Mac mini", modelID: "Macmini9,1", boardID: "J274AP", chipName: "Apple M1"),
        Preset(id: "imac24", title: "iMac 24\"", productName: "iMac", modelID: "iMac21,1", boardID: "J456AP", chipName: "Apple M1")
    ]

    private static let appleChars = Array("0123456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    private static let serialPrefixes = ["C02", "FVF", "G8W", "H0Y", "W80", "Y02"]
    private static let appleOUIs: [[UInt8]] = [
        [0x3C, 0x22, 0xFB],
        [0xA4, 0x83, 0xE7],
        [0xF0, 0x18, 0x98],
        [0x88, 0x66, 0x5A],
        [0x14, 0x7D, 0xDA],
        [0xAC, 0xBC, 0x32]
    ]

    static func generateSerial() -> String {
        let prefix = serialPrefixes.randomElement() ?? "C02"
        var result = prefix
        for _ in 0..<7 {
            result.append(appleChars.randomElement() ?? "X")
        }
        return result
    }

    private static func appleValue(_ character: Character) -> Int? {
        appleChars.firstIndex(of: character)
    }

    static func isValidMLB(_ value: String, serial: String? = nil) -> Bool {
        let mlb = value.uppercased()
        guard mlb.count == 17,
              mlb.allSatisfy({ appleValue($0) != nil }) else { return false }
        if let serial {
            let cleanSerial = serial.uppercased().filter { appleValue($0) != nil }
            if cleanSerial.count >= 5 && !mlb.hasPrefix(String(cleanSerial.prefix(5))) {
                return false
            }
        }
        var sum = 0
        for (index, character) in mlb.enumerated() {
            guard let value = appleValue(character) else { return false }
            sum += ((index & 1) == (mlb.count & 1) ? 3 : 1) * value
        }
        return sum % 34 == 0
    }

    private static func mlbCheckCharacter(_ prefix16: String) -> Character {
        var sum = 0
        for (index, character) in prefix16.enumerated() {
            sum += ((index & 1) == 1 ? 3 : 1) * (appleValue(character) ?? 0)
        }
        return appleChars[(34 - sum % 34) % 34]
    }

    static func generateMLB(serial: String = "", boardID: String = defaultBoardID) -> String {
        let cleanSerial = serial.uppercased().filter { appleValue($0) != nil }
        let head5 = cleanSerial.count >= 5
            ? String(cleanSerial.prefix(5))
            : ((serialPrefixes.randomElement() ?? "C02") + "FE")
        let cleanBoard = boardID.uppercased().filter { appleValue($0) != nil }
        let boardTag = String((cleanBoard + "J714").prefix(4))
        var mid = ""
        for _ in 0..<7 {
            mid.append(appleChars.randomElement() ?? "M")
        }
        let base16 = head5 + String(mid.prefix(2)) + boardTag + String(mid.suffix(5))
        return base16 + String(mlbCheckCharacter(base16))
    }

    static func generateMacAddress() -> String {
        let oui = appleOUIs.randomElement() ?? [0x3C, 0x22, 0xFB]
        let b3 = UInt8.random(in: 0x01...0xFE)
        let b4 = UInt8.random(in: 0x01...0xFE)
        let b5 = UInt8.random(in: 0x01...0xF8)
        return String(format: "%02X:%02X:%02X:%02X:%02X:%02X", oui[0], oui[1], oui[2], b3, b4, b5)
    }

    static func generateECID() -> UInt64 {
        UInt64.random(in: 0x0001_0000_0000_0001...0x001F_FFFF_FFFF_FFFE)
    }

    static func normalizeMacAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let hex = raw.uppercased().filter { ("0"..."9").contains($0) || ("A"..."F").contains($0) }
        guard hex.count == 12 else { return nil }
        var pairs: [String] = []
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            pairs.append(String(hex[idx..<next]))
            idx = next
        }
        return pairs.joined(separator: ":")
    }
}

/// A Mac's portable identity and saved hardware configuration.
struct VirtualMac: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var ecid: UInt64
    var seed: UInt64
    var ramMB: Int
    var diskBytes: Int64
    var added = Date()
    var osName: String?
    var lastUsed: Date?
    var screenWidth: Int?
    var screenHeight: Int?
    var retina: Bool?
    var reportHostIdentity: Bool?
    var reportHostModelID: Bool?
    var externalFolderBookmark: Data?
    var externalDriveName: String?
    var autoAdaptToHost: Bool?
    var externalRelativePath: String?
    var cpuCount: Int?

    // Persistent Mac hardware identity for Apple ID / Apple Music / iCloud
    var hardwareProductName: String?
    var hardwareModelID: String?
    var hardwareBoardID: String?
    var hardwareChipName: String?
    var hardwareSerial: String?
    var hardwareMLB: String?
    var hardwareMacAddress: String?
    /// Apple Account compatibility (software identity, from Vegetalian67/Henge): a synthetic
    /// Macmini8,1 serial/board-serial/MAC for one new Mac. Takes precedence over the hardware
    /// identity fields above when present; see SoftwareIdentity.
    var softwareIdentity: SoftwareIdentity?

    var isExternal: Bool { externalFolderBookmark != nil }
    var adaptsToHost: Bool { autoAdaptToHost ?? isExternal }
    var effectiveRAMMB: Int { adaptsToHost ? Device.adaptiveGuestRAMMB : ramMB }
    var diskGB: Int { max(1, Int(diskBytes >> 30)) }
    var configuredCPUs: Int {
        if let cpuCount { return max(1, min(Device.maxEngineCPUs, cpuCount)) }
        let legacy = UserDefaults.standard.integer(forKey: "henge.cpus")
        let fallback = legacy > 0 ? legacy : min(4, Device.maxCPUCount)
        return max(1, min(Device.maxEngineCPUs, fallback))
    }
    var effectiveCPUs: Int {
        let cap = adaptsToHost ? Device.maxSafeCPUs : Device.maxCPUCount
        return max(1, min(configuredCPUs, cap))
    }

    var resolvedProductName: String {
        let trimmed = hardwareProductName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return String(trimmed.prefix(23)) }
        if reportHostIdentity == true { return String(Device.marketingName.prefix(23)) }
        return MacHardwareIdentity.defaultProductName
    }

    var resolvedModelID: String {
        let trimmed = hardwareModelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return String(trimmed.prefix(13)) }
        if reportHostIdentity == true, reportHostModelID == true {
            return String(Device.snappedModelIdentifier(forOS: osName).prefix(13))
        }
        return MacHardwareIdentity.defaultModelID
    }

    var resolvedBoardID: String {
        let trimmed = hardwareBoardID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? MacHardwareIdentity.defaultBoardID : String(trimmed.prefix(16))
    }

    var resolvedChipName: String {
        let trimmed = hardwareChipName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return String(trimmed.prefix(31)) }
        if reportHostIdentity == true, let hostChip = Device.chipName, !hostChip.isEmpty {
            return String(hostChip.prefix(31))
        }
        return MacHardwareIdentity.defaultChipName
    }

    var resolvedSerial: String {
        let trimmed = hardwareSerial?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        return trimmed.isEmpty ? MacHardwareIdentity.generateSerial() : String(trimmed.prefix(20))
    }

    var resolvedMLB: String {
        let trimmed = hardwareMLB?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        return MacHardwareIdentity.isValidMLB(trimmed, serial: resolvedSerial)
            ? trimmed
            : MacHardwareIdentity.generateMLB(serial: resolvedSerial, boardID: resolvedBoardID)
    }

    var resolvedMacAddress: String {
        MacHardwareIdentity.normalizeMacAddress(hardwareMacAddress) ?? MacHardwareIdentity.generateMacAddress()
    }

    var formattedECID: String {
        String(format: "0x%016llX", ecid)
    }

    @discardableResult
    mutating func ensureHardwareIdentity() -> Bool {
        var changed = false
        if hardwareProductName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            hardwareProductName = (reportHostIdentity == true)
                ? String(Device.marketingName.prefix(23))
                : MacHardwareIdentity.defaultProductName
            changed = true
        }
        if hardwareModelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            hardwareModelID = (reportHostIdentity == true && reportHostModelID == true)
                ? String(Device.snappedModelIdentifier(forOS: osName).prefix(13))
                : MacHardwareIdentity.defaultModelID
            changed = true
        }
        if hardwareBoardID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            hardwareBoardID = MacHardwareIdentity.defaultBoardID
            changed = true
        }
        if hardwareChipName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            hardwareChipName = (reportHostIdentity == true ? Device.chipName : nil) ?? MacHardwareIdentity.defaultChipName
            changed = true
        }
        if hardwareSerial?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            hardwareSerial = MacHardwareIdentity.generateSerial()
            changed = true
        }
        if !MacHardwareIdentity.isValidMLB(hardwareMLB ?? "", serial: resolvedSerial) {
            hardwareMLB = MacHardwareIdentity.generateMLB(serial: resolvedSerial, boardID: resolvedBoardID)
            changed = true
        }
        if MacHardwareIdentity.normalizeMacAddress(hardwareMacAddress) == nil {
            hardwareMacAddress = MacHardwareIdentity.generateMacAddress()
            changed = true
        }
        return changed
    }

    mutating func regenerateHardwareIdentity(resetECID: Bool = false) {
        if (hardwareProductName ?? "").isEmpty { hardwareProductName = MacHardwareIdentity.defaultProductName }
        if (hardwareModelID ?? "").isEmpty { hardwareModelID = MacHardwareIdentity.defaultModelID }
        if (hardwareBoardID ?? "").isEmpty { hardwareBoardID = MacHardwareIdentity.defaultBoardID }
        if (hardwareChipName ?? "").isEmpty { hardwareChipName = MacHardwareIdentity.defaultChipName }
        let newSerial = MacHardwareIdentity.generateSerial()
        hardwareSerial = newSerial
        hardwareMLB = MacHardwareIdentity.generateMLB(serial: newSerial, boardID: resolvedBoardID)
        hardwareMacAddress = MacHardwareIdentity.generateMacAddress()
        if resetECID {
            ecid = MacHardwareIdentity.generateECID()
        }
    }

    mutating func overrideRAMMB(_ value: Int) {
        guard GuestRAMBudget.isValidPortableRAMMB(value) else { return }
        freezeEffectiveHardware()
        ramMB = value
    }
    mutating func overrideCPUCount(_ value: Int) {
        guard value > 0 else { return }
        freezeEffectiveHardware()
        cpuCount = max(1, min(Device.maxCPUCount, value))
    }
    mutating func overrideDiskBytes(_ value: Int64) {
        guard value > diskBytes, value <= (512 << 30) else { return }
        diskBytes = value
    }
    private mutating func freezeEffectiveHardware() {
        if adaptsToHost {
            let currentRAM = effectiveRAMMB
            let currentCPUs = effectiveCPUs
            ramMB = currentRAM
            cpuCount = currentCPUs
        }
        autoAdaptToHost = false
    }
    var isAvailable: Bool { Machines.isAvailable(self) }
    var locationLabel: String { isExternal ? (externalDriveName ?? "External Drive") : "This \(Device.name)" }
    var isRetina: Bool { Device.isPad && (retina ?? false) }
    var screen: (width: Int, height: Int) {
        if isRetina { return Device.retinaScreen }
        if adaptsToHost { return Device.fittingScreen }
        return (screenWidth ?? 1920, screenHeight ?? 1080)
    }
    var aspect: CGFloat { CGFloat(screen.width) / CGFloat(screen.height) }

    var directory: URL { Machines.directory(for: self) }
    var rom: URL { directory.appendingPathComponent("AVPBooter.vmapple2.bin") }
    var disk: URL { directory.appendingPathComponent("disk.img") }
    var aux: URL { directory.appendingPathComponent("auxiliary.bin") }
}
