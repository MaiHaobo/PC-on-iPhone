//
// Copyright © 2026 PC on iPhone. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation

#if os(iOS) && WITH_JIT

/// Where the remote pairing file came from.
enum JITPairingSource: String {
    /// Created on this iPhone by the built-in pairing session.
    case onDevice
    /// Imported from a file made on a computer.
    case imported
}

/// The RPPairing plist built-in StikJIT authenticates with.
///
/// Stored at `Documents/StikJIT/pairingFile.plist`, which the Files app shows
/// because the app shares its Documents folder. The file is device-sensitive:
/// it is only ever handed to the app's own helper extension.
enum JITPairingFileStore {
    private static let sourceKey = "JITPairingSource"

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
    }

    static var fileURL: URL {
        directory.appendingPathComponent("pairingFile.plist")
    }

    static var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// How the current file was obtained; nil when there is none.
    static var source: JITPairingSource? {
        guard exists else { return nil }
        return UserDefaults.standard.string(forKey: sourceKey)
            .flatMap(JITPairingSource.init(rawValue:)) ?? .imported
    }

    static func data() throws -> Data {
        try Data(contentsOf: fileURL)
    }

    /// Copies a user-picked file into the store. The URL may be outside the
    /// app's sandbox, hence the security-scoped access.
    static func importFile(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try store(try Data(contentsOf: url), source: .imported)
    }

    /// Validates a remote pairing plist and makes it the pairing file.
    static func store(_ data: Data, source: JITPairingSource) throws {
        try validate(data)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        UserDefaults.standard.set(source.rawValue, forKey: sourceKey)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: fileURL)
        UserDefaults.standard.removeObject(forKey: sourceKey)
    }

    /// An RPPairing plist carries a fresh 32-byte host key pair and a
    /// non-empty identifier; anything else is the wrong kind of file.
    static func validate(_ data: Data) throws {
        let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil))
            as? [String: Any]
        guard let plist,
              let publicKey = plist["public_key"] as? Data, publicKey.count == 32,
              let privateKey = plist["private_key"] as? Data, privateKey.count == 32,
              let identifier = plist["identifier"] as? String, !identifier.isEmpty else {
            throw NSError(domain: "PCIJIT", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "That is not a remote pairing file. Pair on this iPhone, or import a file made with the StikDebug pairing-file guide.",
            ])
        }
    }
}

#endif
