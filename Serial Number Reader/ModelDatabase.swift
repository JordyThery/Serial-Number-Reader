import Foundation
import os

/// A resolved hardware model.
nonisolated struct ModelInfo: Equatable, Sendable {
    /// Apple model identifier, e.g. "iPhone14,5".
    let identifier: String
    /// Marketing name, e.g. "iPhone 13". Nil when the identifier has no known name.
    let marketingName: String?

    var displayName: String { marketingName ?? identifier }

    /// A Mac: "Mac14,2", "MacBookAir10,1", "Macmini9,1", and the M1 iMac's
    /// "iMac21,1".
    var isMac: Bool { identifier.hasPrefix("Mac") || identifier.hasPrefix("iMac") }
}

/// Loads the bundled `AppleDeviceModels.json` resource, which maps
/// `CPID:BDID` (uppercase hex) pairs to model identifiers and model
/// identifiers to marketing names. The file is a plain resource so it can be
/// updated without code changes.
nonisolated final class ModelDatabase: Sendable {
    static let shared = ModelDatabase()

    private let boards: [String: String]
    private let models: [String: String]

    private struct Resource: Decodable {
        let boards: [String: String]
        let models: [String: String]
    }

    init() {
        let logger = Logger(subsystem: "be.jordythery.SerialNumberReader", category: "ModelDatabase")
        guard let url = Bundle.main.url(forResource: "AppleDeviceModels", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let resource = try? JSONDecoder().decode(Resource.self, from: data)
        else {
            logger.error("AppleDeviceModels.json missing or unreadable; all models will show as Unknown")
            boards = [:]
            models = [:]
            return
        }
        boards = resource.boards
        models = resource.models
        logger.debug("Loaded \(resource.boards.count) board mappings, \(resource.models.count) model names")
    }

    /// Resolves a model from the CPID and BDID hex strings found in a
    /// Recovery/DFU descriptor. Returns nil when the pair is unknown.
    func model(cpidHex: String?, bdidHex: String?) -> ModelInfo? {
        guard let cpidHex, let bdidHex,
              let cpid = UInt32(cpidHex, radix: 16),
              let bdid = UInt32(bdidHex, radix: 16)
        else { return nil }
        let key = String(format: "%04X:%02X", cpid, bdid)
        guard let identifier = boards[key] else { return nil }
        return ModelInfo(identifier: identifier, marketingName: models[identifier])
    }

    /// Resolves a model identifier reported by a booted device (e.g.
    /// "iPad16,1"). The marketing name is nil when the identifier is newer
    /// than the bundled data; the identifier is still shown in that case.
    func model(identifier: String) -> ModelInfo {
        ModelInfo(identifier: identifier, marketingName: models[identifier])
    }

    /// A running (or restoring) Mac's model from its USB device version,
    /// which reads as the model identifier's numbers in BCD: 0x1512 is
    /// "Mac15,12", 0x1703 "Mac17,3" (seen on both, 2026-12-14). Only when the
    /// model list has exactly that identifier; nil otherwise, so an older
    /// naming scheme ("MacBookAir10,1") or a guess never shows as a model.
    func mac(usbDeviceVersion version: Int) -> ModelInfo? {
        guard (0...0xFFFF).contains(version) else { return nil }
        /// One byte as two decimal digits, or nil when a nibble isn't 0–9.
        func decimal(_ byte: Int) -> Int? {
            let high = byte >> 4, low = byte & 0xF
            guard high < 10, low < 10 else { return nil }
            return high * 10 + low
        }
        guard let major = decimal(version >> 8), let minor = decimal(version & 0xFF),
              major > 0, minor > 0
        else { return nil }
        let identifier = "Mac\(major),\(minor)"
        guard let name = models[identifier] else { return nil }
        return ModelInfo(identifier: identifier, marketingName: name)
    }

    /// The chip ID (CPID) of a model identifier, from the board mapping.
    func chipID(forIdentifier identifier: String) -> UInt32? {
        boards.first { $0.value == identifier }
            .flatMap { UInt32($0.key.prefix { $0 != ":" }, radix: 16) }
    }
}
