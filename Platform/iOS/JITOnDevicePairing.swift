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

import BackgroundTasks
import Combine
import dnssd
import Foundation
import UIKit
import UserNotifications

#if os(iOS) && WITH_JIT

/// The code the iPhone is asking to confirm, delivered on the pairing thread.
private func poiPairingPinCallback(_ pin: UnsafePointer<CChar>?, _ context: UnsafeMutableRawPointer?) {
    guard let pin, let context else { return }
    let code = String(cString: pin)
    let owner = Unmanaged<JITOnDevicePairing>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated { owner.show(code: code) }
    }
}

/// Pairs this iPhone with itself, without a computer, on iOS 27.
///
/// iOS 27 lets the iPhone start remote pairing: Settings › Privacy & Security ›
/// Developer Mode lists every `_remotepairing-pairable-host._tcp` service on
/// the local network and asks for the code that host shows. This class plays
/// the host for its own iPhone. `libpoi_rppairing.a` (JITPairing/) listens on
/// a port and runs idevice's `PairableHost`; mDNSResponder publishes the port
/// (dns_sd needs only the Local Network permission, not the multicast
/// entitlement); the resulting RPPairing plist is saved where built-in StikJIT
/// reads it.
///
/// The user pairs from Settings, so the app has to keep running in the
/// background: a BGContinuedProcessingTask (`<bundle id>.pairing.session`,
/// permitted by `$(PRODUCT_BUNDLE_IDENTIFIER).pairing.*` in Info.plist) whose
/// progress banner also shows the code. The code is sent as a notification
/// too. If iOS refuses the continued task — usually because a sideloader
/// changed the bundle identifier so it no longer matches the permitted
/// pattern — only the short background grace period remains, and the guide
/// says so.
@MainActor
final class JITOnDevicePairing: ObservableObject {
    static let shared = JITOnDevicePairing()

    /// Shown by the iPhone in Developer Mode as the computer to pair with.
    static let hostName = "PC on iPhone"
    static let timeout: TimeInterval = 300

    enum Phase: Equatable {
        case idle
        /// Advertising on Bonjour; the user has not picked the host yet.
        case advertising
        /// The iPhone asked for confirmation; show this code.
        case pin(String)
        case paired(device: String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// iOS refused the continued-processing task; the app can only wait
    /// briefly in the background.
    @Published private(set) var backgroundLimited = false

    /// Device-initiated pairing is an iOS 27 feature.
    static var isSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }

    var isActive: Bool {
        switch phase {
        case .advertising, .pin: return true
        default: return false
        }
    }

    private var session: OpaquePointer?
    private var registration: DNSServiceRef?
    private var continuedTask: AnyObject?
    private var registeredIdentifier: String?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var deadline: Timer?

    private init() {}

    /// Clears a finished or failed attempt so a fresh screen starts clean.
    func reset() {
        guard session == nil, !isActive else { return }
        phase = .idle
    }

    /// Opens a listener with a fresh host identity and advertises it. The
    /// phone replaces its previous record for this identifier, so only the
    /// newest pairing file works afterwards.
    func start() {
        guard Self.isSupported, session == nil, !isActive else { return }
        var error: UnsafeMutablePointer<CChar>?
        guard let session = poi_rppairing_new(Self.hostName, &error) else {
            fail(Self.take(error) ?? "Could not open a pairing port.")
            return
        }
        self.session = session
        phase = .advertising
        backgroundLimited = false
        requestNotificationPermission()
        guard advertise(session) else {
            poi_rppairing_free(session)
            self.session = nil
            return
        }
        beginBackgroundWork()
        deadline = Timer.scheduledTimer(withTimeInterval: Self.timeout, repeats: false) { _ in
            MainActor.assumeIsolated {
                JITOnDevicePairing.shared.cancel(reason: "Pairing timed out. Tap Pair Again when you are ready.")
            }
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var deviceName: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = poi_rppairing_accept(session, poiPairingPinCallback, context,
                                              &bytes, &length, &deviceName, &failure)
            let plist = bytes.map { Data(bytes: $0, count: length) }
            poi_rppairing_bytes_free(bytes, length)
            let name = Self.take(deviceName)
            let message = Self.take(failure)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let owner = Unmanaged<JITOnDevicePairing>.fromOpaque(context).takeUnretainedValue()
                    owner.finished(status: status, data: plist, deviceName: name, message: message)
                }
            }
        }
    }

    /// Stops a pairing in progress. `reason` is shown as the failure; nil
    /// simply returns to idle.
    func cancel(reason: String? = nil) {
        guard let session else { return }
        poi_rppairing_cancel(session)
        stopAdvertising()
        deadline?.invalidate()
        deadline = nil
        phase = reason.map(Phase.failed) ?? .idle
    }

    fileprivate func show(code: String) {
        guard isActive else { return }
        phase = .pin(code)
        if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
            task.updateTitle("Pairing code \(code)", subtitle: "Enter this code on this iPhone")
            task.progress.completedUnitCount = 1
        }
        if UIApplication.shared.applicationState != .active {
            notify(title: "PC on iPhone pairing code: \(code)",
                   body: "Enter this code in Settings › Privacy & Security › Developer Mode on this iPhone.")
        }
    }

    private func finished(status: Int32, data: Data?, deviceName: String?, message: String?) {
        if let session { poi_rppairing_free(session) }
        session = nil
        stopAdvertising()
        deadline?.invalidate()
        deadline = nil
        switch status {
        case 0:
            guard let data else {
                fail("Pairing finished without a pairing file.")
                return
            }
            do {
                try JITPairingFileStore.store(data, source: .onDevice)
                phase = .paired(device: deviceName ?? "this iPhone")
                endBackgroundWork(success: true)
                if UIApplication.shared.applicationState != .active {
                    notify(title: "Paired with PC on iPhone",
                           body: "Return to PC on iPhone to finish enabling JIT.")
                }
            } catch {
                fail(error.localizedDescription)
            }
        case 2:
            endBackgroundWork(success: false)
        default:
            fail(message.map { "Pairing failed: \($0)" } ?? "Pairing failed. Try again.")
        }
    }

    private func fail(_ message: String) {
        if let session { poi_rppairing_cancel(session) }
        stopAdvertising()
        deadline?.invalidate()
        deadline = nil
        phase = .failed(message)
        endBackgroundWork(success: false)
    }

    nonisolated private static func take(_ string: UnsafeMutablePointer<CChar>?) -> String? {
        guard let string else { return nil }
        defer { poi_rppairing_string_free(string) }
        return String(cString: string)
    }

    // MARK: - Bonjour

    private func advertise(_ session: OpaquePointer) -> Bool {
        var record = TXTRecordRef()
        TXTRecordCreate(&record, 0, nil)
        defer { TXTRecordDeallocate(&record) }
        for index in 0..<poi_rppairing_txt_count(session) {
            guard let key = poi_rppairing_txt_key(session, index),
                  let value = poi_rppairing_txt_value(session, index) else { continue }
            TXTRecordSetValue(&record, key, UInt8(clamping: strlen(value)), value)
        }
        var ref: DNSServiceRef?
        let error = DNSServiceRegister(
            &ref, 0, 0,
            poi_rppairing_service_name(session), "_remotepairing-pairable-host._tcp",
            nil, nil, poi_rppairing_port(session).bigEndian,
            TXTRecordGetLength(&record), TXTRecordGetBytesPtr(&record),
            { _, _, error, _, _, _, _ in
                guard error != DNSServiceErrorType(kDNSServiceErr_NoError) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        JITOnDevicePairing.shared.advertisingFailed(error)
                    }
                }
            }, nil)
        guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let ref else {
            advertisingFailed(error)
            return false
        }
        DNSServiceSetDispatchQueue(ref, .main)
        registration = ref
        return true
    }

    private func advertisingFailed(_ error: DNSServiceErrorType) {
        guard isActive || session != nil else { return }
        fail(error == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
             ? "PC on iPhone needs Local Network access to pair. Allow it in Settings › Privacy & Security › Local Network, then try again."
             : "PC on iPhone could not advertise itself on the local network. Check that Wi-Fi is on, then try again.")
    }

    private func stopAdvertising() {
        if let registration { DNSServiceRefDeallocate(registration) }
        registration = nil
    }

    // MARK: - Background

    /// The permitted `"<bundle id>.pairing.*"` identifier from Info.plist,
    /// turned into the concrete identifier used to register and submit.
    private var taskIdentifier: String? {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let wildcard = permitted.first(where: { $0.hasSuffix(".pairing.*") }) else { return nil }
        return String(wildcard.dropLast()) + "session"
    }

    private func beginBackgroundWork() {
        grace = UIApplication.shared.beginBackgroundTask(withName: "Pairing") {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let owner = JITOnDevicePairing.shared
                    if owner.continuedTask == nil && owner.isActive {
                        owner.cancel(reason: "iOS suspended PC on iPhone before pairing finished. Try again, and pair directly from Settings.")
                    }
                    owner.endGrace()
                }
            }
        }
        if #available(iOS 26.0, *) {
            submitContinued()
        } else {
            backgroundLimited = true
        }
    }

    @available(iOS 26.0, *)
    private func submitContinued() {
        guard let identifier = taskIdentifier else {
            backgroundLimited = true
            return
        }
        if registeredIdentifier != identifier {
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                MainActor.assumeIsolated { JITOnDevicePairing.shared.attach(task) }
            }
            guard registered else {
                backgroundLimited = true
                return
            }
            registeredIdentifier = identifier
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier,
                                                       title: "Pairing with PC on iPhone",
                                                       subtitle: "Settings › Privacy & Security › Developer Mode")
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            backgroundLimited = true
        }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard isActive else {
            task.setTaskCompleted(success: false)
            return
        }
        continuedTask = task
        task.progress.totalUnitCount = 2
        if case .pin(let code) = phase {
            task.updateTitle("Pairing code \(code)", subtitle: "Enter this code on this iPhone")
            task.progress.completedUnitCount = 1
        }
        task.expirationHandler = {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let owner = JITOnDevicePairing.shared
                    owner.continuedTask = nil
                    owner.cancel(reason: "iOS stopped pairing in the background. Try again.")
                }
            }
        }
    }

    private func endBackgroundWork(success: Bool) {
        if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: success)
        }
        continuedTask = nil
        endGrace()
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "poi.pairing.\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

#endif
