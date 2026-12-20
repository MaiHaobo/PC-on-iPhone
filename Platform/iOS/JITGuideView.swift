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

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Walks the user through enabling JIT, then plays the confirmation animation.
///
/// Presented as a full-screen cover over the launch animation, so the mark
/// the user just watched fan apart is the same mark that starts spinning.
/// Two ways in are offered: PC on iPhone's own StikJIT helper extension
/// (built-in, the default) and the StikDebug app as a fallback.
struct JITGuideView: View {
    var reason: JITGuideReason
    /// Called after the closing animation has finished.
    var onDismiss: () -> Void

    var body: some View {
        #if os(iOS) && WITH_JIT
        JITSetupGuideView(reason: reason, onDismiss: onDismiss)
        #else
        // JIT is compiled out of this build; the guide is never presented,
        // but keep the type available for the shared call sites.
        Color.clear.onAppear { onDismiss() }
        #endif
    }
}

#if os(iOS) && WITH_JIT

@MainActor
private struct JITSetupGuideView: View {
    var reason: JITGuideReason
    var onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(JITMethod.defaultsKey) private var methodRaw = JITMethod.builtIn.rawValue
    @AppStorage("JitStreamerAddress") private var address = "69.69.0.1"

    /// The shipped placeholder from the Settings pane. The guide only reveals
    /// the field once the user has changed it away from this, because it is
    /// not a real server address and showing it invites confusion.
    private static let jitStreamerDefault = "69.69.0.1"

    @ObservedObject private var pairing = JITOnDevicePairing.shared

    private enum Phase: Equatable {
        /// Explaining the steps, waiting for the user to start.
        case instructions
        /// Reaching for the JIT helper / StikDebug; the mark spins.
        case enabling
        /// The mark freezes, then plays the launch fan-out as a finale.
        case finished
    }

    @State private var phase: Phase = .instructions
    @State private var failureMessage: String?
    /// Set once the StikDebug hand-off fails, which swaps the steps for the
    /// manual LocalDevVPN → StikDebug → return walkthrough.
    @State private var showsFallbackSteps = false
    /// Continuous rotation, in degrees. The spinner drives this 0 → 360 and
    /// repeats; `settle` stops it at a whole turn so the stop is seamless.
    @State private var angle: Double = 0
    @State private var isSpinning = false
    @State private var settled = false

    // Built-in path: pairing file state, the live status line under the
    // spinner, and the poll that watches for the debugger attaching.
    @State private var showsPairingImporter = false
    @State private var hasPairingFile = JITPairingFileStore.exists
    @State private var pairingSource = JITPairingFileStore.source
    @State private var statusLine: String?
    @State private var jitAlreadyOn = false
    @State private var attachTimeoutTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            LiquidGlassPaper()

            switch phase {
            case .instructions:
                instructions
                    .transition(.opacity)
            case .enabling, .finished:
                spinner
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.28), value: phase)
        // Cannot be swiped away: the exits are a successful enable, "Not Now"
        // or closing the app, and an accidental dismiss during an attach would
        // leave the process half-configured.
        .interactiveDismissDisabled()
        .onAppear {
            jitAlreadyOn = Main.refreshJITAvailability()
            refreshPairing()
            pairing.reset()
        }
        .onDisappear {
            attachTimeoutTask?.cancel()
            attachTimeoutTask = nil
            if pairing.isActive { pairing.cancel() }
        }
        // The StikDebug hand-off happens in another app and the built-in
        // helper is watched by a poll; either way, returning from Settings
        // should pick up a pairing made while away and refresh the status.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            jitAlreadyOn = Main.refreshJITAvailability()
            refreshPairing()
            if phase == .enabling, effectiveMethod == .stikDebug, Main.refreshJITAvailability() {
                Task { await settleAndFinish() }
            }
        }
        .onChange(of: pairing.phase) { newPhase in
            if case .paired = newPhase { refreshPairing() }
        }
        .fileImporter(isPresented: $showsPairingImporter,
                      allowedContentTypes: [.propertyList, .data],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
    }

    private var storedMethod: JITMethod {
        JITMethod(rawValue: methodRaw) ?? .builtIn
    }

    /// The method actually used: built-in when this installation supports it,
    /// otherwise StikDebug regardless of the stored preference.
    private var effectiveMethod: JITMethod {
        BuiltInJIT.isAvailable ? storedMethod : .stikDebug
    }

    // MARK: Instructions

    private var instructions: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)

            LiquidGlassMark(side: 68)
                .padding(.bottom, 18)

            Text("Enable JIT")
                .font(.largeTitle.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.bottom, 8)

            Text(reason == .newVirtualMachine
                 ? "Emulating another architecture needs JIT compilation. Without it, virtual machines fall back to a much slower interpreter."
                 : "This build runs virtual machines through JIT compilation, which iOS only allows when it is switched on from outside the app.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal, 32)

            Spacer(minLength: 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    methodPicker
                    if effectiveMethod == .builtIn {
                        builtInSteps
                    } else {
                        stikDebugSteps
                    }
                    if address != Self.jitStreamerDefault {
                        addressField
                    }
                }
                .padding(18)
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 18)
            }

            if let failureMessage {
                Text(failureMessage)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 26)
                    .padding(.top, 10)
                if effectiveMethod == .builtIn, hasPairingFile {
                    Button {
                        resetDeveloperDiskImage()
                    } label: {
                        capsuleLabel("Reset Developer Disk Image")
                    }
                    .padding(.top, 8)
                }
            }

            if jitAlreadyOn {
                Label("JIT is already on.", systemImage: "checkmark.seal.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.top, 14)
            } else {
                primaryButton
            }

            Button(role: .cancel) {
                onDismiss()
            } label: {
                Text("Not Now")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .foregroundStyle(.white)
    }

    /// Method switcher, shown only when the built-in path is actually usable.
    @ViewBuilder private var methodPicker: some View {
        if BuiltInJIT.isAvailable {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Method", selection: $methodRaw) {
                    ForEach(JITMethod.allCases) { method in
                        Text(method.title).tag(method.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(pairing.isActive)
                Text(effectiveMethod == .builtIn
                     ? "PC on iPhone starts its own JIT helper and attaches it to the app. No StikDebug needed — just LocalDevVPN and this iPhone's pairing file."
                     : "Hands this process to StikDebug. It must be installed and have the UTM debug script assigned.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let unavailable = BuiltInJIT.unavailableReason {
            Text(unavailable)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Built-in steps

    @ViewBuilder private var builtInSteps: some View {
        numbered(1, "Pair this iPhone",
                 "The helper authenticates with this iPhone's remote pairing file. Make one right here on iOS 27, or import one made on a computer.") {
            pairingControls
        }
        step(2, "Connect LocalDevVPN",
             "The JIT helper reaches this iPhone through the loopback VPN. Turn it on before continuing.",
             action: ("Open LocalDevVPN", openLocalDevVPN))
        step(3, "Turn on JIT",
             "PC on iPhone starts its helper, which attaches to this very process. The spinner finishes as soon as JIT is on.",
             action: nil)
    }

    @ViewBuilder private var pairingControls: some View {
        switch pairing.phase {
        case .advertising:
            Text("Advertising as “\(JITOnDevicePairing.hostName)”… Allow Local Network access if iOS asks.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
            Text("On this iPhone open Settings › Privacy & Security › Developer Mode, choose this computer, then enter the code it asks for here.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
            capsuleButton("Cancel") { pairing.cancel() }

        case .pin(let code):
            Text("Enter this pairing code on this iPhone:")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
            Text(code)
                .font(.system(size: 38, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.vertical, 2)
            if pairing.backgroundLimited {
                Text("iOS did not grant background time for pairing, so keep this screen open while entering the code.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The code is also shown in the system banner, so you can switch to Settings.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            capsuleButton("Cancel") { pairing.cancel() }

        case .paired(let device):
            Label("Paired with \(device)", systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)

        case .failed(let message):
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if JITOnDevicePairing.isSupported {
                    capsuleButton("Try Pairing Again") { pairing.start() }
                }
                capsuleButton("Import File…") { showsPairingImporter = true }
            }

        case .idle:
            if hasPairingFile {
                Label("Pairing file ready", systemImage: "checkmark.circle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                Text(pairingSourceText)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
            } else {
                Text("No pairing file yet.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.72))
            }
            if JITOnDevicePairing.isSupported {
                HStack(spacing: 8) {
                    capsuleButton(hasPairingFile ? "Pair Again" : "Pair on this iPhone") {
                        pairing.start()
                    }
                    capsuleButton(hasPairingFile ? "Import File…" : "Import Pairing File…") {
                        showsPairingImporter = true
                    }
                }
            } else {
                Text("Pairing on the iPhone needs iOS 27. Import a pairing file made on a computer instead.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                capsuleButton("Import Pairing File…") { showsPairingImporter = true }
            }
        }
    }

    private var pairingSourceText: String {
        switch pairingSource {
        case .onDevice:
            return "Paired on this iPhone."
        case .imported:
            return "Imported pairing file."
        case .none:
            return ""
        }
    }

    // MARK: StikDebug steps

    @ViewBuilder private var stikDebugSteps: some View {
        if showsFallbackSteps {
            // Reached only after the hand-off failed, so the user gets the
            // step-by-step route instead of a dead end.
            step(1, "Connect LocalDevVPN",
                 "StikDebug does not work without the loopback VPN running.",
                 action: ("Open LocalDevVPN", openLocalDevVPN))
            step(2, "Import the pairing file in StikDebug",
                 "One-time setup. Generate it on a computer with iLoader or iDevicePair.",
                 action: ("Open StikDebug", openStikDebug))
            step(3, "Pick PC on iPhone and start JIT",
                 "On iOS 26+ StikDebug also needs the UTM debug script assigned.",
                 action: ("Open StikDebug", openStikDebug))
            step(4, "Come back here",
                 "JIT is detected automatically when the app returns.",
                 action: nil)
        } else {
            step(1, "LocalDevVPN must be connected",
                 "StikDebug needs the loopback VPN. Turn it on first if it is not.",
                 action: ("Open LocalDevVPN", openLocalDevVPN))
            step(2, "Tap below to hand off to StikDebug",
                 "PC on iPhone asks StikDebug to attach to this very process.",
                 action: nil)
            step(3, "Return to PC on iPhone",
                 "JIT is detected automatically and the animation finishes.",
                 action: nil)
        }
    }

    private var addressField: some View {
        TextField("JitStreamer IP Address", text: $address)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.white.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Building blocks

    /// A numbered step, optionally carrying the button that performs it.
    private func step(_ number: Int,
                      _ title: String,
                      _ detail: String,
                      action: (String, () -> Void)?) -> some View {
        numbered(number, title, detail) {
            if let (label, run) = action {
                capsuleButton(LocalizedStringKey(label), action: run)
            }
        }
    }

    private func numbered<Content: View>(_ number: Int,
                                         _ title: String,
                                         _ detail: String,
                                         @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(.white.opacity(0.22), in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                content()
            }
            Spacer(minLength: 0)
        }
    }

    private func capsuleLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.white.opacity(0.18), in: Capsule())
    }

    private func capsuleButton(_ title: LocalizedStringKey,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            capsuleLabel(title)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var primaryButton: some View {
        if effectiveMethod == .builtIn {
            let blocked = !hasPairingFile || pairing.isActive
            Button {
                turnOnBuiltIn()
            } label: {
                primaryLabel("Turn On JIT")
            }
            .disabled(blocked)
            .opacity(blocked ? 0.45 : 1)
            .padding(.horizontal, 18)
            .padding(.top, 16)
        } else {
            Button {
                Task { await handOffToStikDebug() }
            } label: {
                primaryLabel(showsFallbackSteps ? "Try Again" : "Turn On JIT")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
        }
    }

    private func primaryLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(colorScheme == .dark
                             ? LiquidGlassMark.glassBottom
                             : LiquidGlassMark.glassTop)
    }

    // MARK: Spinner

    private var spinner: some View {
        VStack(spacing: 22) {
            LiquidGlassMark(side: 84,
                            scatter: settled ? 1 : 0,
                            spin: .degrees(angle),
                            showsDot: false)
                .frame(height: 200)
                .animation(.spring(response: 0.75, dampingFraction: 0.62), value: settled)

            if phase == .enabling {
                Text(statusLine ?? "Turning on JIT…")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
        }
        .onAppear { startSpinning() }
    }

    /// Rotation is driven by a long-running linear animation rather than a
    /// `.repeatForever` on a boolean: a boolean can only flip once, so
    /// stopping it (on success or failure) would cut the mark mid-turn with
    /// no way to restart. A repeating angle animation is re-triggerable.
    private func startSpinning() {
        guard !reduceMotion else { return }
        isSpinning = true
        angle = 0
        withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
            angle = 360
        }
    }

    /// Stop the mark at a whole turn so it does not jump when the fan-out
    /// takes over. The repeating animation is cut by removing it, then a
    /// short linear pass lands exactly on the next boundary.
    private func stopSpinning() {
        guard isSpinning else { return }
        isSpinning = false
        // Snap the model value to the current on-screen angle's boundary.
        let boundary = (angle / 360).rounded(.up) * 360
        angle = boundary
        withAnimation(.linear(duration: 0.001)) {
            angle = boundary
        }
    }

    private func settleAndFinish() async {
        // Several paths (the poll loop, the helper's completion and the
        // did-become-active observer) can land here; only the first counts.
        guard !settled else { return }
        stopSpinning()
        settled = true
        try? await Task.sleep(nanoseconds: 900_000_000)
        phase = .finished
        try? await Task.sleep(nanoseconds: 700_000_000)
        onDismiss()
    }

    private func fail(_ message: String, showFallback: Bool = false) {
        attachTimeoutTask?.cancel()
        attachTimeoutTask = nil
        isSpinning = false
        angle = 0
        settled = false
        withAnimation(.easeInOut(duration: 0.25)) {
            failureMessage = message
            showsFallbackSteps = showFallback
            phase = .instructions
        }
    }

    // MARK: Built-in enabling

    private func refreshPairing() {
        hasPairingFile = JITPairingFileStore.exists
        pairingSource = JITPairingFileStore.source
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            failureMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try JITPairingFileStore.importFile(from: url)
                refreshPairing()
                failureMessage = nil
                if storedMethod != .builtIn { methodRaw = JITMethod.builtIn.rawValue }
            } catch {
                failureMessage = error.localizedDescription
            }
        }
    }

    /// Checks LocalDevVPN and the Developer Disk Image, then starts the
    /// helper and waits for the debugger it attaches.
    private func turnOnBuiltIn() {
        guard let pairingData = try? JITPairingFileStore.data() else {
            failureMessage = "Pair this iPhone or import its pairing file first."
            return
        }
        failureMessage = nil
        phase = .enabling
        statusLine = "Checking LocalDevVPN and the Developer Disk Image…"
        BuiltInJIT.send(.prepare(pairingData: pairingData)) { result in
            switch result {
            case .failure(let error):
                failBuiltIn(error.localizedDescription)
            case .success(let response):
                if response.success {
                    startAttach(pairingData: pairingData)
                } else {
                    failBuiltIn(explainHelperMessage(response.message))
                }
            }
        }
    }

    private func startAttach(pairingData: Data) {
        statusLine = "Waiting for the JIT helper to attach…"
        attachTimeoutTask?.cancel()
        attachTimeoutTask = Task { @MainActor in
            let deadline = Date().addingTimeInterval(90)
            while !Task.isCancelled {
                if Main.refreshJITAvailability() {
                    await settleAndFinish()
                    return
                }
                if Date() >= deadline { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            guard !Task.isCancelled else { return }
            failBuiltIn("The JIT helper did not attach within 90 seconds. Check that LocalDevVPN is connected, then try again.")
        }
        // The helper answers once StikJIT has detached. A failure there (a
        // refused connection, a rejected pairing) is what ends the attempt
        // early; a success normally arrives after the poll already finished.
        BuiltInJIT.send(.enable(targetPID: getpid(), pairingData: pairingData)) { result in
            switch result {
            case .success(let response) where response.success:
                if Main.refreshJITAvailability() {
                    Task { await settleAndFinish() }
                }
            case .success(let response):
                failBuiltIn(explainHelperMessage(response.message))
            case .failure(let error):
                failBuiltIn(explainHelperMessage(error.localizedDescription))
            }
        }
    }

    private func failBuiltIn(_ message: String) {
        guard phase == .enabling, !settled else { return }
        fail(message)
    }

    /// Turns the helper's raw error into something actionable: connection
    /// failures are the two common setup mistakes.
    private func explainHelperMessage(_ message: String) -> String {
        let text = message.lowercased()
        let has: ([String]) -> Bool = { needles in needles.contains { text.contains($0) } }
        if has(["connection reset", "connectionreset", "refused connection", "device refused"]) {
            return "This iPhone closed the pairing connection, which usually means it no longer accepts this pairing file — each new pairing replaces the last. Pair again (or import a fresh file), make sure LocalDevVPN is connected, then try again."
        }
        if has(["connection refused", "connectionrefused", "timed out", "timedout",
                "network unreachable", "networkunreachable", "host unreachable", "hostunreachable",
                "no route"]) {
            return "The JIT helper could not reach this iPhone. Connect LocalDevVPN, then try again."
        }
        return message
    }

    private func resetDeveloperDiskImage() {
        BuiltInJIT.send(.resetDDI) { result in
            switch result {
            case .success(let response):
                failureMessage = response.success
                    ? "Developer Disk Image cache cleared. Try turning on JIT again."
                    : response.message
            case .failure(let error):
                failureMessage = error.localizedDescription
            }
        }
    }

    // MARK: StikDebug hand-off

    /// Hand the process to StikDebug. It attaches a debugger and sets
    /// CS_DEBUGGED, which is what actually unlocks executable memory.
    ///
    /// The URL carries our own bundle id and pid, plus the UTM debug script
    /// name: on iOS 26+ StikDebug refuses to attach without a script, and
    /// "UTM" is the name under which it ships the right one. The script is
    /// resolved inside StikDebug, so a missing assignment there shows up as
    /// "returned but JIT still off", which the timeout path explains.
    private func handOffToStikDebug() async {
        failureMessage = nil
        statusLine = nil
        phase = .enabling

        guard let url = stikDebugURL else {
            fail(String(localized: "StikDebug is not installed, or its URL scheme is unavailable."),
                 showFallback: true)
            return
        }

        await UIApplication.shared.open(url)

        // StikDebug has to be brought to the foreground (and its own setup
        // completed) for the attach to land. Poll the flag rather than
        // trusting the round trip: open() succeeding only means iOS found a
        // handler for the scheme.
        let deadline = Date().addingTimeInterval(Self.handOffTimeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Main.refreshJITAvailability() {
                await settleAndFinish()
                return
            }
        }

        fail(String(localized: "StikDebug did not manage to attach. Make sure LocalDevVPN is connected and StikDebug has this iPhone's pairing file, then try again."),
             showFallback: true)
    }

    /// StikDebug registers `stikjit://`; `stikdebug://` is kept as an alias
    /// because some guides and older builds use it. We prefer the documented
    /// one and fall back to the other.
    private var stikDebugURL: URL? {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.utmapp.UTM"
        let pid = ProcessInfo.processInfo.processIdentifier
        var components = URLComponents()
        components.scheme = "stikjit"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleID),
            URLQueryItem(name: "pid", value: "\(pid)"),
            URLQueryItem(name: "script-name", value: "UTM"),
        ]
        return components.url
    }

    private func openLocalDevVPN() {
        // LocalDevVPN returns to the caller through `scheme` once connected;
        // without its URL scheme, fall back to the App Settings page.
        for candidate in ["localdevvpn://enable?scheme=UTM", "localdevvpn://"] {
            if let url = URL(string: candidate), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
                return
            }
        }
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func openStikDebug() {
        guard let url = stikDebugURL else { return }
        UIApplication.shared.open(url)
    }

    /// How long to wait for StikDebug to attach before offering the manual
    /// route. Attaching is usually instant, but the first run also mounts the
    /// Developer Disk Image, which takes seconds.
    private static let handOffTimeout: TimeInterval = 60
}

#endif
