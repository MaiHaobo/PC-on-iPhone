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

/// JSON messages exchanged between the app and its JIT helper extension
/// (`JITHelper.appex` / `JITHelper-SE.appex`).
///
/// Each request travels as JSON in an `NSExtensionItem`'s `userInfo`; the
/// response comes back the same way. This file is compiled into both the app
/// targets and the helper targets, so both sides agree on the shape.
struct JITHelperRequest: Codable, Sendable {
    static let itemKey = "poi-jit-request"

    enum Operation: String, Codable, Sendable {
        /// Reach the device through LocalDevVPN and make sure the matching
        /// Developer Disk Image is downloaded, mounted and verified.
        case prepare
        /// Attach StikJIT to `targetPID` and run the UTM JIT script until it
        /// detaches. The request only completes once the attach has ended.
        case enable
        /// Clear the cached Developer Disk Image files.
        case resetDDI
    }

    let operation: Operation
    let targetPID: Int32?
    let pairingData: Data?

    static func prepare(pairingData: Data) -> JITHelperRequest {
        JITHelperRequest(operation: .prepare, targetPID: nil, pairingData: pairingData)
    }

    static func enable(targetPID: Int32, pairingData: Data) -> JITHelperRequest {
        JITHelperRequest(operation: .enable, targetPID: targetPID, pairingData: pairingData)
    }

    static var resetDDI: JITHelperRequest {
        JITHelperRequest(operation: .resetDDI, targetPID: nil, pairingData: nil)
    }

    struct Response: Codable, Sendable {
        static let itemKey = "poi-jit-response"

        let success: Bool
        let message: String
        let txmPresent: Bool?
    }
}
