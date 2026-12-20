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

import Darwin
import Foundation
import SwiftUI
import UIKit

#if os(iOS) && WITH_JIT

/// How PC on iPhone switches JIT on for itself.
///
/// Stored under `JITMethod` in the app's defaults; the raw values are part of
/// that store, so existing cases must keep theirs.
enum JITMethod: Int, CaseIterable, Identifiable {
    /// The app starts the StikJIT helper extension bundled inside it.
    case builtIn = 0
    /// Hand the process over to the StikDebug app through its URL scheme.
    case stikDebug = 1

    var id: Int { rawValue }

    static let defaultsKey = "JITMethod"

    var title: LocalizedStringKey {
        switch self {
        case .builtIn:
            return "Built-in (StikJIT)"
        case .stikDebug:
            return "StikDebug"
        }
    }
}

// MARK: - Private extension API

/// The parts of `ExtensionFoundation`'s `NSExtension` class used to run an
/// extension bundled with this app. The class and its selectors are private,
/// so they are reached through `NSClassFromString` and these shims rather than
/// at compile time.
@objc private protocol NSExtensionClassShim {
    @objc(extensionWithIdentifier:error:)
    func `extension`(withIdentifier identifier: String) throws -> AnyObject
}

@objc private protocol NSExtensionShim {
    @objc(beginExtensionRequestWithInputItems:completion:)
    func beginExtensionRequest(withInputItems items: [Any], completion: @escaping (NSUUID?) -> Void)
    @objc(pidForRequestIdentifier:)
    func pid(forRequestIdentifier identifier: NSUUID) -> Int32
    @objc(setRequestCompletionBlock:)
    func setRequestCompletionBlock(_ block: @escaping (NSUUID?, [Any]?) -> Void)
    @objc(setRequestCancellationBlock:)
    func setRequestCancellationBlock(_ block: @escaping (NSUUID?, NSError?) -> Void)
    @objc(setRequestInterruptionBlock:)
    func setRequestInterruptionBlock(_ block: @escaping (NSUUID?) -> Void)
}

// MARK: - Built-in helper

/// Starts and talks to the JIT helper extension
/// (`PlugIns/JITHelper.appex`).
///
/// A process cannot synchronously attach a debugger to itself, so the helper
/// extension is a separate process. It is a classic app extension found by
/// its own bundle identifier — read from its `Info.plist` in this
/// installation, because sideloaders rename the app and its extensions
/// together — and started through the private `NSExtension` API, the same way
/// LiveContainer starts its own helper process.
@MainActor
enum BuiltInJIT {
    /// The extension's principal class as written in `JITHelper/Info.plist`.
    private static let helperPrincipalClass = "JITHelperHandler"

    /// In-flight requests, kept alive until the helper answers them.
    fileprivate static var live: [JITHelperExchange] = []

    /// The helper's bundle identifier in this installation, found by scanning
    /// the app's built-in plug-ins for the one with our principal class.
    static let helperIdentifier: String? = {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: plugins, includingPropertiesForKeys: nil) else {
            return nil
        }
        for url in entries where url.pathExtension == "appex" {
            guard let bundle = Bundle(url: url),
                  let extensionInfo = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                  let principal = extensionInfo["NSExtensionPrincipalClass"] as? String,
                  principal == helperPrincipalClass else {
                continue
            }
            return bundle.bundleIdentifier
        }
        return nil
    }()

    /// Why the built-in path cannot be used on this device, or nil when it
    /// can. Shown instead of the built-in steps.
    static var unavailableReason: String? {
        #if targetEnvironment(simulator)
        return "Built-in JIT only works on a real device."
        #else
        if #unavailable(iOS 26.0) {
            return "Built-in JIT needs iOS 26 or later. Use StikDebug instead."
        }
        if getenv("LC_HOME_PATH") != nil {
            return "Built-in JIT is not available inside LiveContainer. Use StikDebug instead."
        }
        if helperIdentifier == nil {
            return "This installation is missing PC on iPhone's JIT helper. Reinstall and keep its app extensions if your sideloader asks, or use StikDebug."
        }
        return nil
        #endif
    }

    static var isAvailable: Bool { unavailableReason == nil }

    /// Sends one request to the helper. The completion runs on the main
    /// actor; for `.enable` it is called only once StikJIT has detached.
    static func send(_ request: JITHelperRequest,
                     started: @escaping () -> Void = {},
                     completion: @escaping (Result<JITHelperRequest.Response, NSError>) -> Void) {
        if let reason = unavailableReason {
            completion(.failure(error(1, reason)))
            return
        }
        guard let identifier = helperIdentifier else {
            completion(.failure(error(2, "PC on iPhone's JIT helper is missing from this installation.")))
            return
        }
        if NSClassFromString("NSExtension") == nil {
            dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
        }
        guard let extensionClass = NSClassFromString("NSExtension") else {
            completion(.failure(error(3, "This version of iOS does not provide the extension API the JIT helper needs.")))
            return
        }
        let factory = unsafeBitCast(extensionClass as AnyObject, to: NSExtensionClassShim.self)
        let instance: AnyObject
        do {
            instance = try factory.extension(withIdentifier: identifier)
        } catch {
            completion(.failure(BuiltInJIT.error(2, "Could not find the JIT helper (\(identifier)): \(error.localizedDescription). Reinstall PC on iPhone.")))
            return
        }
        guard let payload = try? JSONEncoder().encode(request) else {
            completion(.failure(error(4, "Could not encode the request for the JIT helper.")))
            return
        }
        let exchange = JITHelperExchange(instance: instance, completion: completion)
        live.append(exchange)
        exchange.begin(payload: payload, started: started)
    }

    static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "PCIJITHelper", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    fileprivate static func done(_ exchange: JITHelperExchange) {
        live.removeAll { $0 === exchange }
    }
}

/// One helper request from start to its single answer.
@MainActor
private final class JITHelperExchange {
    private let instance: AnyObject
    private let shim: NSExtensionShim
    private var completion: ((Result<JITHelperRequest.Response, NSError>) -> Void)?

    init(instance: AnyObject, completion: @escaping (Result<JITHelperRequest.Response, NSError>) -> Void) {
        self.instance = instance
        self.shim = unsafeBitCast(instance, to: NSExtensionShim.self)
        self.completion = completion
    }

    func begin(payload: Data, started: @escaping () -> Void) {
        // The runtime calls these blocks on whatever queue it likes; hop to
        // the main actor before touching any state.
        shim.setRequestCompletionBlock { [weak self] _, items in
            let data = ((items?.first as? NSExtensionItem)?.userInfo)?[JITHelperRequest.Response.itemKey] as? Data
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.answered(data) }
            }
        }
        shim.setRequestCancellationBlock { [weak self] _, error in
            let detail = error?.localizedDescription ?? "the request was cancelled"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finish(.failure(BuiltInJIT.error(5, "The JIT helper stopped: \(detail)")))
                }
            }
        }
        shim.setRequestInterruptionBlock { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finish(.failure(BuiltInJIT.error(6, "The JIT helper stopped unexpectedly. Try again.")))
                }
            }
        }
        let item = NSExtensionItem()
        item.userInfo = [JITHelperRequest.itemKey: payload]
        shim.beginExtensionRequest(withInputItems: [item]) { [weak self] uuid in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard uuid != nil else {
                        self.finish(.failure(BuiltInJIT.error(7, "The JIT helper did not start. Reinstall PC on iPhone and keep its app extensions if your sideloader asks.")))
                        return
                    }
                    started()
                }
            }
        }
    }

    private func answered(_ data: Data?) {
        guard let data,
              let response = try? JSONDecoder().decode(JITHelperRequest.Response.self, from: data) else {
            finish(.failure(BuiltInJIT.error(8, "The JIT helper finished without an answer.")))
            return
        }
        finish(.success(response))
    }

    private func finish(_ result: Result<JITHelperRequest.Response, NSError>) {
        guard let completion else { return }   // the first result counts
        self.completion = nil
        BuiltInJIT.done(self)
        completion(result)
    }
}

#endif
