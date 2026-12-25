import Foundation
import Security
import XCTest
@testable import PortDeck

/// Stores the actual attributes and bytes sent by the adapter; no real Keychain access.
final class InMemoryKeychainItemClient: KeychainItemClient, @unchecked Sendable {
    enum Operation { case read, update, add, delete }
    struct Call {
        let operation: Operation
        let query: [String: Any]
    }
    struct Failure {
        let operation: Operation
        let status: OSStatus
        var synchronizable: Bool? = nil
    }

    private var items: [[String: Any]] = []
    private(set) var calls: [Call] = []
    var failures: [Failure] = []

    func seed(
        service: String,
        account: String,
        data: Data,
        synchronizable: Bool = true,
        accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String
    ) {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
            kSecValueData as String: data
        ]
        if let accessGroup {
            item[kSecAttrAccessGroup as String] = accessGroup
        }
        items.append(item)
    }

    func attributes(
        service: String,
        account: String,
        synchronizable: Bool,
        accessGroup: String? = nil
    ) -> [String: Any]? {
        var query: [String: Any] = [
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return items.first { matches($0, query: query) }
    }

    func data(account: String, accessGroup: String? = nil) -> Data? {
        var query: [String: Any] = [kSecAttrAccount as String: account]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return items.first { matches($0, query: query) }?[kSecValueData as String] as? Data
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: Any?) {
        if let status = record(.read, query) { return (status, nil) }
        let returnsData = query[kSecReturnData as String] as? Bool == true
        if returnsData, query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
            return (errSecParam, nil)
        }
        var matchedItems = items.filter { matches($0, query: query) }
        if !returnsData {
            for index in matchedItems.indices { matchedItems[index][kSecValueData as String] = nil }
        }
        guard !matchedItems.isEmpty else { return (errSecItemNotFound, nil) }
        if query[kSecReturnAttributes as String] as? Bool != true {
            return (errSecSuccess, matchedItems[0][kSecValueData as String])
        }
        if query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String {
            return (errSecSuccess, matchedItems[0])
        }
        return (errSecSuccess, matchedItems)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        if let status = record(.update, query) { return status }
        guard let index = items.firstIndex(where: { matches($0, query: query) }) else { return errSecItemNotFound }
        items[index].merge(attributes) { _, new in new }
        return errSecSuccess
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        if let status = record(.add, attributes) { return status }
        guard !items.contains(where: { matches($0, query: attributes) }) else { return errSecDuplicateItem }
        items.append(attributes)
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        if let status = record(.delete, query) { return status }
        let previousCount = items.count
        items.removeAll { matches($0, query: query) }
        return items.count == previousCount ? errSecItemNotFound : errSecSuccess
    }

    private func record(_ operation: Operation, _ query: [String: Any]) -> OSStatus? {
        calls.append(Call(operation: operation, query: query))
        guard let index = failures.firstIndex(where: {
            $0.operation == operation && ($0.synchronizable == nil
                || $0.synchronizable == query[kSecAttrSynchronizable as String] as? Bool)
        }) else { return nil }
        return failures.remove(at: index).status
    }

    private func matches(_ item: [String: Any], query: [String: Any]) -> Bool {
        [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable, kSecAttrAccessGroup].allSatisfy { key in
            guard let expected = query[key as String] as? NSObject else { return true }
            return (item[key as String] as? NSObject) == expected
        }
    }
}

/// Proves native Keychain access to both the app-private and shared-drafts groups.
/// An unsigned simulator host fails the first disposable insert with `errSecMissingEntitlement`
/// and skips; a signed host must have entitlement for both groups.
func requireNativeKeychainAccessGroups(
    service: String,
    synchronizable: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> (privateGroup: String, draftGroup: String) {
    let privateGroup = try XCTUnwrap(
        Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String,
        file: file,
        line: line
    )
    let draftGroup = try XCTUnwrap(
        Bundle.main.object(forInfoDictionaryKey: "DraftAccessGroup") as? String,
        file: file,
        line: line
    )
    XCTAssertTrue(privateGroup.hasSuffix("net.shadowpuppet.PortDeck"), file: file, line: line)
    XCTAssertTrue(draftGroup.hasSuffix("net.shadowpuppet.PortDeck.shared-drafts"), file: file, line: line)
    XCTAssertNotEqual(privateGroup, draftGroup, file: file, line: line)

    let client = SystemKeychainItemClient()
    let probeAccount = "probe-\(UUID().uuidString)"
    let accessible: CFString = synchronizable
        ? kSecAttrAccessibleAfterFirstUnlock
        : kSecAttrAccessibleWhenUnlockedThisDeviceOnly

    func probe(_ group: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: service,
            kSecAttrAccount as String: probeAccount,
            kSecAttrSynchronizable as String: synchronizable
        ]
        var insert = query
        insert[kSecValueData as String] = Data("probe".utf8)
        insert[kSecAttrAccessible as String] = accessible
        let status = client.add(insert)
        if status == errSecSuccess {
            XCTAssertEqual(client.delete(query), errSecSuccess, file: file, line: line)
        }
        return status
    }

    let hostBundleIsSigned = FileManager.default.fileExists(
        atPath: Bundle.main.bundleURL.appendingPathComponent("_CodeSignature").path
    )
    let isCI = ProcessInfo.processInfo.environment["CI"] != nil

    let privateStatus = probe(privateGroup)
    let draftStatus = probe(draftGroup)
    if privateStatus == errSecMissingEntitlement,
       draftStatus == errSecMissingEntitlement,
       !hostBundleIsSigned,
       !isCI {
        throw XCTSkip("Native Keychain access requires simulator ad hoc signing: CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-")
    }
    XCTAssertEqual(privateStatus, errSecSuccess, "Signed host must have access to PrivateKeychainAccessGroup", file: file, line: line)
    XCTAssertEqual(draftStatus, errSecSuccess, "Signed host must have access to DraftAccessGroup", file: file, line: line)
    return (privateGroup, draftGroup)
}
