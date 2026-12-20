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
import StikJIT

/// The debugger half of the built-in JIT path.
///
/// A process cannot attach a debugger to itself (`get-task-allow` debugging is
/// synchronous), so the app starts this extension in its own process and
/// hands it the app's PID and pairing file. StikJIT then attaches to the app
/// over the LocalDevVPN loopback tunnel, runs the UTM JIT script and detaches
/// once the app has claimed what it needs. Everything here blocks on purpose:
/// StikJIT's prepare/enable APIs are synchronous and must stay on one serial
/// queue.
private enum JITHelperWork {
    /// One request at a time: enabling holds this queue while the debugger is
    /// attached.
    static let queue = DispatchQueue(label: "com.utmapp.poi.jit-helper")

    static func handle(_ request: JITHelperRequest) -> JITHelperRequest.Response {
        let fm = FileManager.default
        let cacheRoot = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: cacheRoot)

        do {
            try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)

            if request.operation == .resetDDI {
                try StikJIT.resetCachedDDI(at: paths)
                return .init(success: true,
                             message: "Developer Disk Image cache cleared.",
                             txmPresent: StikJIT.isTXMPresent)
            }

            guard let pairingData = request.pairingData, !pairingData.isEmpty else {
                throw helperError("The pairing file was not provided.")
            }
            // StikJIT wants a file URL; keep it inside the extension's own
            // container and delete it as soon as the call returns.
            let pairingURL = cacheRoot.appendingPathComponent("pairing-\(UUID().uuidString).plist")
            try pairingData.write(to: pairingURL, options: .atomic)
            defer { try? fm.removeItem(at: pairingURL) }

            switch request.operation {
            case .prepare:
                let readiness = StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths) { stage in
                    NSLog("[POIJIT] prepare: %@", String(describing: stage))
                }
                switch readiness {
                case .ready(let security):
                    return .init(success: true,
                                 message: "LocalDevVPN is reachable and the Developer Disk Image is ready.",
                                 txmPresent: security.isTXMPresent)
                case .unreachable(let reason), .preparationFailed(let reason):
                    return .init(success: false, message: reason, txmPresent: StikJIT.isTXMPresent)
                @unknown default:
                    return .init(success: false,
                                 message: "StikJIT returned an unknown preparation state.",
                                 txmPresent: StikJIT.isTXMPresent)
                }

            case .enable:
                guard let targetPID = request.targetPID else {
                    throw helperError("The target process was not provided.")
                }
                // UTM / PC on iPhone implement the legacy JIT breakpoint
                // protocol; .legacy runs the legacy.js bundled inside
                // StikJIT. forceScript skips TXM auto-detection so the
                // configured script is always the one that runs.
                try StikJIT.enableJIT(targetPID: targetPID,
                                      pairingFile: pairingURL,
                                      ddiPaths: paths,
                                      script: .legacy,
                                      forceScript: true,
                                      preparationProgress: { stage in
                                          NSLog("[POIJIT] prepare: %@", String(describing: stage))
                                      },
                                      progress: { message in
                                          NSLog("[POIJIT] %@", message)
                                      })
                return .init(success: true,
                             message: "JIT helper detached.",
                             txmPresent: StikJIT.isTXMPresent)

            case .resetDDI:
                preconditionFailure("handled above")
            }
        } catch {
            return .init(success: false,
                         message: error.localizedDescription,
                         txmPresent: StikJIT.isTXMPresent)
        }
    }

    private static func helperError(_ message: String) -> NSError {
        NSError(domain: "POIJITHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Principal class named in Info.plist (`NSExtensionPrincipalClass`).
///
/// The request arrives as JSON in the first input item. The reply goes back as
/// JSON in the item the request completes with. An `enable` request only
/// completes once StikJIT has detached, so the extension process lives for as
/// long as the debugger is attached.
@objc(JITHelperHandler)
final class JITHelperHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo
        let payload = info?[JITHelperRequest.itemKey] as? Data
        JITHelperWork.queue.async {
            let response: JITHelperRequest.Response
            if let payload, let request = try? JSONDecoder().decode(JITHelperRequest.self, from: payload) {
                response = JITHelperWork.handle(request)
            } else {
                response = .init(success: false,
                                 message: "The JIT helper received no request.",
                                 txmPresent: nil)
            }
            let item = NSExtensionItem()
            item.userInfo = [JITHelperRequest.Response.itemKey: (try? JSONEncoder().encode(response)) ?? Data()]
            context.completeRequest(returningItems: [item], completionHandler: nil)
        }
    }
}
