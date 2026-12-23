import CryptoKit
import Foundation
import JTKit
import JTKitTestSupport
import Testing
@testable import Serial_Number_Reader

/// The README's Permissions tables against what the code asks for. Each Jamf
/// operation the app has runs on a fake server that refuses it, and the
/// privilege JTKit names in that refusal is the one the table must list;
/// Jamf School and Apple have no privilege in the code, so their requests are
/// mapped to the names the product shows. Both directions: nothing the code
/// needs is missing from a table, and no row is there that the code doesn't need.
@MainActor
@Suite("README permissions")
struct ReadmePermissionsTests {
    private nonisolated static let serial = "PLACEHOLDR05"
    private nonisolated static let udid = "00008130-001A2B3C4D5E6F70"

    // MARK: README

    struct Row: Equatable {
        let permission: String
        let neededFor: String
        let endpoint: String
        var isRequired: Bool { neededFor.hasPrefix("**Required.**") }
    }

    /// The tables under `## Permissions`, by their `###` heading.
    private static func tables() throws -> [String: [Row]] {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: repository.appendingPathComponent("README.md"), encoding: .utf8)
        let start = try #require(readme.range(of: "\n## Permissions\n"))
        let rest = readme[start.upperBound...]
        let section = rest.range(of: "\n## ").map { rest[..<$0.lowerBound] } ?? rest
        var tables: [String: [Row]] = [:]
        var heading = ""
        for line in section.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("### ") {
                heading = String(line.dropFirst(4))
                tables[heading] = []
            } else if line.hasPrefix("| "), !line.hasPrefix("| Permission |") {
                let cells = line.split(separator: "|", omittingEmptySubsequences: false)
                    .dropFirst().dropLast().map { $0.trimmingCharacters(in: .whitespaces) }
                try #require(cells.count == 3, "\(line)")
                tables[heading, default: []].append(Row(permission: cells[0], neededFor: cells[1], endpoint: cells[2]))
            }
        }
        return tables
    }

    private static func rows(_ heading: String) throws -> [Row] {
        try #require(try tables()[heading], "no “\(heading)” table in the README")
    }

    @Test("The README has one well-formed table per connection, required rows first")
    func wellFormed() throws {
        let tables = try Self.tables()
        #expect(Set(tables.keys) == ["Jamf Pro", "Jamf Platform API", "Jamf School", "Apple Business and Apple School Manager"])
        for (heading, rows) in tables {
            #expect(!rows.isEmpty, "\(heading)")
            for row in rows {
                #expect(row.isRequired || row.neededFor.hasPrefix("Optional. "), "\(heading): \(row.permission)")
                #expect(row.endpoint.hasPrefix("`") && row.endpoint.hasSuffix("`"), "\(heading): \(row.permission)")
            }
            let firstOptional = rows.firstIndex { !$0.isRequired } ?? rows.count
            #expect(rows[firstOptional...].allSatisfy { !$0.isRequired }, "\(heading): required rows come first")
            #expect(Set(rows.map(\.permission)).count == rows.count, "\(heading): a permission listed twice")
        }
    }

    // MARK: Jamf Pro and the Platform API

    private nonisolated static let tokenAnswer = #"{"access_token": "tok", "expires_in": 1200}"#
    private nonisolated static let versionAnswer = #"{"version": "11.30.0"}"#
    private nonisolated static let noDevices = #"{"totalCount": 0, "results": []}"#

    /// A Jamf server that signs in, then refuses everything (HTTP 403), but
    /// finds no mobile device when `mobileListAnswers` (so a lookup goes on
    /// to computers).
    private static func refusingServer(mobileListAnswers: Bool) -> MockServer {
        MockServer { request in
            if request.path.hasSuffix("/token") { return .json(200, tokenAnswer) }
            if request.path.hasSuffix("/jamf-pro-version") { return .json(200, versionAnswer) }
            if mobileListAnswers, request.path.hasSuffix("/v2/mobile-devices/detail") { return .json(200, noDevices) }
            return .json(403, #"{"httpStatus": 403, "errors": []}"#)
        }
    }

    private static func service(_ server: MockServer, platform: Bool) throws -> JamfService {
        let credentials: JamfCredentials = platform
            ? .platform(region: .eu, clientID: "id", clientSecret: "secret", environmentID: "5E0C2A6B-1C3D-4E5F-8A9B-0C1D2E3F4A5B")
            : .clientCredentials(clientID: "client", clientSecret: "secret")
        let config = try #require(JamfConfiguration.make(urlString: platform ? "" : "pro.example.com", credentials: credentials))
        return try JamfService(configuration: config,
                               recorder: RequestRecorder(session: server.session, log: ActivityLog(), service: "Jamf"))
    }

    private static func record(_ kind: JamfDeviceRecord.Kind) -> JamfDeviceRecord {
        JamfDeviceRecord(kind: kind, jamfID: "7", name: nil, assetTag: nil, serialNumber: nil, udid: nil, model: nil,
                         modelIdentifier: nil, osVersion: nil, managed: nil, username: nil, realName: nil,
                         lastInventoryDate: nil)
    }

    /// The privileges JTKit names when Jamf refuses `operation`.
    private static func privileges(_ operation: () async throws -> Void) async -> Set<String> {
        do {
            try await operation()
            Issue.record("Expected Jamf to refuse the request")
            return []
        } catch let error as JamfPlatform.APIError {
            #expect(error.status == 403)
            #expect(!error.privileges.isEmpty, "a request without its privilege")
            return Set(error.privileges.map(\.rawValue))
        } catch {
            Issue.record("Unexpected error: \(error)")
            return []
        }
    }

    /// Every operation the app sends to Jamf Pro, by the privilege it needs:
    /// `required` is what Test Connection and a lookup of an iPhone or iPad
    /// need (no connection works without it), `all` adds the rest.
    private static func neededPrivileges(platform: Bool) async throws -> (required: Set<String>, all: Set<String>) {
        let refusing = try service(refusingServer(mobileListAnswers: false), platform: platform)
        let noMobile = try service(refusingServer(mobileListAnswers: true), platform: platform)
        var required = await privileges { _ = try await refusing.lookup(.serialNumber(serial), computers: .skip) }
        required.formUnion(await privileges { _ = try await refusing.lookup(.udid(udid), computers: .skip) })
        if platform {
            // Test Connection reads through the environment only on the Platform API.
            required.formUnion(await privileges { try await refusing.testConnection() })
        }
        var all = required
        all.formUnion(await privileges { _ = try await noMobile.lookup(.serialNumber(serial), computers: .always) })
        all.formUnion(await privileges { _ = try await noMobile.lookup(.udid(udid), computers: .always) })
        all.formUnion(await privileges { try await refusing.updateAssetTag("LAB-01", record: record(.mobileDevice)) })
        all.formUnion(await privileges { try await refusing.updateAssetTag("LAB-01", record: record(.computer)) })
        return (required, all)
    }

    @Test("Jamf Pro table: the privileges the app's requests need, required as the code needs them")
    func jamfProTable() async throws {
        let rows = try Self.rows("Jamf Pro")
        let needed = try await Self.neededPrivileges(platform: false)
        #expect(Set(rows.map(\.permission)) == needed.all)
        #expect(Set(rows.filter(\.isRequired).map(\.permission)) == needed.required)
    }

    /// Jamf's permissions map (Computers + Mobile Devices became one `devices`
    /// capability): the Jamf Account permission for a Jamf Pro privilege.
    private static let platformPermission: [String: String] = [
        JamfPro.Privilege.readComputers.rawValue: "Devices — Read (`devices:read`)",
        JamfPro.Privilege.readMobileDevices.rawValue: "Devices — Read (`devices:read`)",
        JamfPro.Privilege.updateComputers.rawValue: "Devices — Update (`devices:update`)",
        JamfPro.Privilege.updateMobileDevices.rawValue: "Devices — Update (`devices:update`)",
    ]

    @Test("Platform API table: the same requests, as Jamf Account names their permissions")
    func platformTable() async throws {
        let rows = try Self.rows("Jamf Platform API")
        let needed = try await Self.neededPrivileges(platform: true)
        let all = Set(needed.all.map { Self.platformPermission[$0] ?? "unmapped: \($0)" })
        let required = Set(needed.required.map { Self.platformPermission[$0] ?? "unmapped: \($0)" })
        #expect(Set(rows.map(\.permission)) == all)
        #expect(Set(rows.filter(\.isRequired).map(\.permission)) == required)
        // The app's own 403 hint names the same scopes.
        for scope in ["devices:read", "devices:update"] {
            #expect(rows.contains { $0.permission.contains("`\(scope)`") })
        }
    }

    // MARK: Jamf School

    /// Jamf School has no privilege in the code: the API key method for each
    /// request JTKit sends, as Jamf School names it.
    private static func schoolMethod(_ request: RecordedRequest) -> String {
        switch (request.method, request.path) {
        case ("GET", "/api/devices"): "Get devices"
        case ("GET", "/api/devices/\(udid)"): "Get device details"
        case ("POST", "/api/devices/\(udid)/details"): "Update details"
        default: "unmapped: \(request.method) \(request.path)"
        }
    }

    @Test("Jamf School table: the API key methods of the requests the app sends")
    func jamfSchoolTable() async throws {
        let server = MockServer { request in
            if request.method == "POST" { return .json(200, #"{"code": 200}"#) }
            if request.path == "/api/devices" {
                return .json(200, #"{"code": 200, "devices": [{"UDID": "\#(Self.udid)", "serialNumber": "\#(Self.serial)"}]}"#)
            }
            return .json(200, #"{"code": 200, "device": {"UDID": "\#(Self.udid)", "serialNumber": "\#(Self.serial)"}}"#)
        }
        let config = try #require(JamfConfiguration.make(
            urlString: "school.example.com", credentials: .jamfSchool(networkID: "012345", apiKey: "KEY")))
        let client = try JamfService(configuration: config,
                                     recorder: RequestRecorder(session: server.session, log: ActivityLog(), service: "Jamf School"))

        try await client.testConnection()
        _ = try await client.lookup(.serialNumber(Self.serial), computers: .always)
        _ = try await client.lookup(.udid(Self.udid), computers: .always)
        let required = Set(server.requests.map(Self.schoolMethod))
        let record = try #require(try await client.lookup(.udid(Self.udid), computers: .always).record)
        try await client.updateAssetTag("LAB-01", record: record)
        let all = Set(server.requests.map(Self.schoolMethod))

        let rows = try Self.rows("Jamf School")
        #expect(Set(rows.map(\.permission)) == all)
        #expect(Set(rows.filter(\.isRequired).map(\.permission)) == required)
    }

    // MARK: Apple Business and Apple School Manager

    /// Exceptions: the Apple rows have no machine-readable source in the code.
    /// Apple Business puts every read the app sends under one role permission
    /// (Apple's “Create an API account” page), and Apple School Manager asks
    /// for no role. So the test checks the rows are these two, and that every
    /// request the app sends to Apple stays inside what that permission covers:
    /// GET on `v1/orgDevices` and `v1/mdmServers`, plus the sign-in.
    private static let appleRows = [
        "View device management services, manage default platform assignment, and add devices with Apple Configurator (a permission of the account’s role in Apple Business)",
        "API account (Apple School Manager asks for no role)",
    ]

    @Test("Apple table: the documented rows, and every Apple request is a read they cover")
    func appleTable() async throws {
        let rows = try Self.rows("Apple Business and Apple School Manager")
        #expect(rows.map(\.permission) == Self.appleRows)
        #expect(rows.allSatisfy { $0.isRequired })

        let serial = Self.serial
        let server = MockServer { request in
            if request.url.host() == "account.apple.com" {
                return .json(200, #"{"access_token": "tok", "token_type": "Bearer", "expires_in": 3600}"#)
            }
            switch request.path {
            case "/v1/orgDevices/\(serial)":
                return .json(200, #"{"data": {"id": "\#(serial)", "type": "orgDevices", "attributes": {"serialNumber": "\#(serial)", "status": "ASSIGNED"}}}"#)
            case "/v1/orgDevices/\(serial)/relationships/assignedServer":
                return .json(200, #"{"data": {"type": "mdmServers", "id": "SERVER-1"}}"#)
            case "/v1/orgDevices/\(serial)/appleCareCoverage":
                return .json(200, #"{"data": []}"#)
            case "/v1/mdmServers":
                return .json(200, #"{"data": [{"id": "SERVER-1", "type": "mdmServers", "attributes": {"serverName": "Lab MDM"}}]}"#)
            default:
                return .json(404, #"{"errors": [{"status": "404", "code": "NOT_FOUND", "title": "Not Found"}]}"#)
            }
        }
        let record = AppleBusinessConnection(name: "Lab Org", service: .appleBusinessManager, signIn: .applePrivateKey,
                                             clientID: "BUSINESSAPI.00000000-0000-0000-0000-000000000000",
                                             keyID: "key-id-placeholder")
        let configuration = try #require(AppleBusinessStore.configuration(for: record, hasPrivateKey: true))
        let pem = P256.Signing.PrivateKey().pemRepresentation
        let client = try AppleBusinessStore.makeClient(configuration.connection, privateKey: { pem },
                                                       session: server.session, log: nil, waits: nil)
        _ = try await client.testConnection()
        let (state, _) = try await AppleBusinessStore.lookup(serial: serial, client: client, serverNames: nil)
        guard case .found(let found) = state else {
            Issue.record("Expected the device, got \(state)")
            return
        }
        #expect(found.mdmServerName == "Lab MDM")

        let apple = server.requests.filter { $0.url.host() != "account.apple.com" }
        // Test Connection and the lookup each read the service list; the lookup also
        // the device, its assigned service and its AppleCare coverage.
        #expect(Set(apple.map(\.path)).count == 4)
        for request in apple {
            #expect(request.method == "GET", "\(request.path)")
            #expect(request.path.hasPrefix("/v1/orgDevices/") || request.path == "/v1/mdmServers", "\(request.path)")
        }
    }
}
