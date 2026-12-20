import Foundation
import os
import TabPanesCore

/// Shared `dlsym` resolution with a record of what was found, so the
/// diagnostics panel can show exactly which private symbols an OS update broke.
package enum PrivateSymbols {
    package struct Record: Sendable {
        package let name: String
        package let framework: String
        package let resolved: Bool
    }

    /// Symbols are resolved from static initialisers, which run on whichever thread
    /// first touches them — so the list and its lock are one value, and the compiler
    /// can see that every access goes through the lock.
    private static let records = OSAllocatedUnfairLock<[Record]>(initialState: [])

    package static var allRecords: [Record] { records.withLock { $0 } }

    package static var allResolved: Bool { allRecords.allSatisfy(\.resolved) }

    package static func resolve<T>(_ name: String, in framework: String, as type: T.Type) -> T? {
        var handle = dlopen(framework, RTLD_LAZY)
        if handle == nil {
            // Already-loaded frameworks resolve through RTLD_DEFAULT.
            handle = UnsafeMutableRawPointer(bitPattern: -2)
        }
        let symbol = handle.flatMap { dlsym($0, name) }
        let record = Record(name: name, framework: (framework as NSString).lastPathComponent, resolved: symbol != nil)
        records.withLock { $0.append(record) }
        if symbol == nil {
            appLog(Log.platform, "platform", "private symbol \(name) NOT resolved — falling back")
        }
        return symbol.map { unsafeBitCast($0, to: type) }
    }
}
