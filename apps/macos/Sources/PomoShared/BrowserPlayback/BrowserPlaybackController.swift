import AppKit
import Observation
import PomoComputerUse
import PomoWindowing

enum BrowserPlaybackConnectionState: Equatable {
    case disconnected
    case needsPermission
    case connecting
    case connected
    case failed
}

/// Pomo's only public-facing abstraction for real-browser playback.
///
/// Internally, companion creation/placement follows the Lattices model and
/// semantic control follows the Action model. Chrome still owns the browser
/// process and profile; Pomo owns only one dedicated companion window's
/// presentation. Both internal implementations are linked into Pomo, so the
/// user installs one app and grants one Accessibility permission.
@MainActor
@Observable
final class BrowserPlaybackController {
    private(set) var state: BrowserPlaybackConnectionState = .disconnected
    private(set) var status: String
    private(set) var isWorking = false
    private(set) var connectedWindowTitle = ""
    private(set) var connectedProfileName = ""
    private(set) var connectedProfileDirectory = ""
    private(set) var lastAction = ""
    private(set) var isPlaying = false
    private(set) var isCompanionPresented = false
    private(set) var accessibilityPermissionGranted: Bool
    private(set) var permissionRequestStarted = false
    private(set) var availableProfiles: [ChromeProfile] = []
    private(set) var defaultProfileDirectory: String?

    @ObservationIgnored private var target: ManagedWindowTarget?
    @ObservationIgnored private var placementTask: Task<Void, Never>?
    @ObservationIgnored private var visibilityTask: Task<Void, Never>?
    @ObservationIgnored private var placementGeneration = 0
    @ObservationIgnored private var desiredPresentationFrame: CGRect?
    @ObservationIgnored private var connectedSourceURL: URL?
    @ObservationIgnored private var desiredPresentationVisible = false
    @ObservationIgnored private var presentationVisible = false
    @ObservationIgnored private let presentationMask = ManagedWindowMaskController()

    var isConnected: Bool { state == .connected && target != nil }
    var hasAccessibilityPermission: Bool { accessibilityPermissionGranted }
    var permissionAppURL: URL { Bundle.main.bundleURL }
    var permissionAppName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? Bundle.main.bundleURL.deletingPathExtension().lastPathComponent
    }

    init() {
        let granted = ManagedWindowController.accessibilityTrusted
        accessibilityPermissionGranted = granted
        state = granted ? .disconnected : .needsPermission
        status = granted
            ? "Pomo is ready to open a dedicated Chrome module."
            : "Accessibility is required to position and control the Chrome module."
        refreshChromeProfiles()
    }

    func refreshChromeProfiles() {
        guard let chromeApplicationURL = ManagedWindowController.installedChromeApplicationURL() else {
            availableProfiles = []
            defaultProfileDirectory = nil
            return
        }
        let catalog = ManagedWindowController.installedChromeProfileCatalog(
            applicationURL: chromeApplicationURL
        )
        availableProfiles = catalog.profiles
        defaultProfileDirectory = catalog.lastUsedDirectory ?? catalog.profiles.first?.directoryName
    }

    func resolvedProfileDirectory(for storedDirectory: String) -> String? {
        let trimmed = storedDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if availableProfiles.contains(where: { $0.directoryName == trimmed }) {
            return trimmed
        }
        return defaultProfileDirectory
    }

    func profile(for directory: String) -> ChromeProfile? {
        availableProfiles.first { $0.directoryName == directory }
    }

    func requestPermission() {
        permissionRequestStarted = true
        let granted = ManagedWindowController.requestAccessibilityPermission()
        accessibilityPermissionGranted = granted
        if granted {
            state = .disconnected
            status = "Pomo is ready to open a dedicated Chrome module."
        } else {
            state = .needsPermission
            status = "If Pomo is missing from the list, add the exact app below."
        }
    }

    /// Refreshes the current TCC state without showing another permission prompt.
    /// Settings calls this while the browser-playback card is visible so granting
    /// access produces a clear, automatic success state when the user returns.
    func refreshAccessibilityPermission() {
        let granted = ManagedWindowController.accessibilityTrusted
        guard granted != accessibilityPermissionGranted else { return }

        accessibilityPermissionGranted = granted
        if granted {
            permissionRequestStarted = false
            if state == .needsPermission {
                state = .disconnected
            }
            status = "Pomo is ready to open a dedicated Chrome module."
        } else {
            permissionRequestStarted = true
            presentationMask.hide()
            cancelPendingPlacement()
            visibilityTask?.cancel()
            visibilityTask = nil
            target = nil
            desiredPresentationFrame = nil
            desiredPresentationVisible = false
            presentationVisible = false
            connectedWindowTitle = ""
            connectedProfileName = ""
            connectedProfileDirectory = ""
            connectedSourceURL = nil
            lastAction = ""
            isPlaying = false
            isCompanionPresented = false
            state = .needsPermission
            status = "Accessibility was turned off. Enable Pomo in System Settings to reconnect Chrome."
        }
    }

    func openAccessibilitySettings() {
        permissionRequestStarted = true
        status = "Add \(permissionAppName) if needed, then turn it on. This screen updates automatically."
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    func revealPermissionApp() {
        NSWorkspace.shared.activateFileViewerSelecting([permissionAppURL])
    }

    func permissionAppDragCompleted() {
        status = "After adding \(permissionAppName), turn it on. This screen updates automatically."
        refreshAccessibilityPermission()
    }

    func openCompanion(
        urlString: String,
        profileDirectory: String,
        beside anchor: NSWindow?
    ) {
        guard !isWorking else { return }
        refreshAccessibilityPermission()
        guard hasAccessibilityPermission else {
            state = .needsPermission
            status = "Enable Pomo in System Settings before opening the Chrome module."
            return
        }
        guard let sourceURL = Self.sourceURL(from: urlString) else {
            state = .failed
            status = ManagedWindowError.invalidCompanionURL.localizedDescription
            return
        }
        guard let chromeApplicationURL = ManagedWindowController.installedChromeApplicationURL() else {
            state = .failed
            status = ManagedWindowError.chromeNotInstalled.localizedDescription
            return
        }
        refreshChromeProfiles()
        let resolvedProfileDirectory = resolvedProfileDirectory(for: profileDirectory)
        if !profileDirectory.isEmpty, resolvedProfileDirectory != profileDirectory {
            state = .failed
            status = ManagedWindowError.chromeProfileUnavailable.localizedDescription
            return
        }
        let profileName = resolvedProfileDirectory
            .flatMap { profile(for: $0)?.displayName }
        let expectedURL = (try? ManagedWindowController.companionPresentationURL(for: sourceURL))
            ?? sourceURL

        isWorking = true
        state = .connecting
        isPlaying = false
        status = profileName.map { "Preparing Chrome with \($0)…" }
            ?? "Preparing a dedicated Chrome module…"
        let targetFrame = anchor.map(Self.browserFrame(beside:))
        desiredPresentationFrame = targetFrame
        isCompanionPresented = true
        desiredPresentationVisible = anchor?.isVisible == true
        presentationVisible = false
        let launchAccessibilityFrame = targetFrame.map(
            ManagedWindowController.accessibilityFrame(fromAppKit:)
        ) ?? CGRect(x: 0, y: 0, width: 560, height: 419)
        // Ask Chrome for its final geometry from the outset. The launcher
        // suppresses the new CG surface immediately, so physical off-screen
        // parking only creates a second, visible-looking motion to undo.
        let initialAccessibilityFrame = launchAccessibilityFrame
        if let targetFrame {
            presentationMask.beginPreparation(for: targetFrame.size)
            presentationMask.beginLoading(
                at: targetFrame,
                above: 0,
                processIdentifier: 0
            )
        }

        Task { [weak self] in
            let result: Result<ManagedWindowTarget, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try await ManagedWindowController.launchChromeCompanion(
                        at: sourceURL,
                        applicationURL: chromeApplicationURL,
                        profileDirectory: resolvedProfileDirectory,
                        initialAccessibilityFrame: initialAccessibilityFrame
                    ))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            switch result {
            case .success(let target):
                self.target = target
                self.connectedWindowTitle = target.title
                self.connectedProfileName = profileName ?? "Chrome default"
                self.connectedProfileDirectory = resolvedProfileDirectory ?? ""
                self.connectedSourceURL = sourceURL
                if let targetFrame {
                    await self.finishOpening(target, at: targetFrame, expectedURL: expectedURL)
                } else {
                    self.isWorking = false
                    self.state = .connected
                    self.status = "Chrome module is ready in the background. Show Pomo to reveal it."
                }
            case .failure(let error):
                self.isWorking = false
                self.presentationMask.hide()
                self.fail(error)
            }
        }
    }

    func closeCompanion() {
        guard !isWorking, target != nil else { return }
        isWorking = true
        status = "Closing the Chrome module…"
        let wasPresentationVisible = presentationVisible
        let wasPlaying = isPlaying
        desiredPresentationVisible = false
        let activePlacementTask = cancelPendingPlacement()
        let activeVisibilityTask = visibilityTask
        if wasPresentationVisible,
           let target,
           let frame = desiredPresentationFrame {
            presentationMask.beginUnloading(
                at: frame,
                above: target.windowID,
                processIdentifier: target.processIdentifier
            )
        }

        Task { [weak self] in
            await activePlacementTask?.value
            await activeVisibilityTask?.value
            guard let self else { return }
            guard let target = self.target else {
                self.isWorking = false
                return
            }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ManagedWindowController.close(target) }
            }.value
            self.isWorking = false
            switch result {
            case .success:
                self.presentationMask.hide()
                self.target = nil
                self.desiredPresentationFrame = nil
                self.desiredPresentationVisible = false
                self.presentationVisible = false
                self.connectedWindowTitle = ""
                self.connectedProfileName = ""
                self.connectedProfileDirectory = ""
                self.connectedSourceURL = nil
                self.lastAction = ""
                self.isPlaying = false
                self.isCompanionPresented = false
                self.state = .disconnected
                self.status = "Chrome module closed. Your ordinary Chrome windows were untouched."
            case .failure(let error):
                self.fail(error)
                self.desiredPresentationVisible = wasPresentationVisible
                self.presentationVisible = wasPresentationVisible
                self.isPlaying = wasPlaying
                if wasPresentationVisible, let target = self.target {
                    _ = await Task.detached(priority: .userInitiated) {
                        try? ManagedWindowController.setVisible(true, for: target)
                    }.value
                    if let frame = self.desiredPresentationFrame {
                        self.presentationMask.present(
                            around: frame,
                            above: target.windowID,
                            processIdentifier: target.processIdentifier
                        )
                    }
                }
            }
        }
    }

    /// Replaces only Pomo's verified companion window with one owned by the
    /// selected Chrome profile. Ordinary Chrome windows and the profile's data
    /// remain entirely under Chrome's ownership.
    func switchCompanionProfile(to profileDirectory: String, beside anchor: NSWindow?) {
        guard !isWorking else { return }
        refreshChromeProfiles()
        guard let profile = profile(for: profileDirectory) else {
            state = .failed
            status = ManagedWindowError.chromeProfileUnavailable.localizedDescription
            return
        }
        guard isConnected else {
            status = "Selected \(profile.displayName) for the next Chrome module."
            return
        }
        guard profileDirectory != connectedProfileDirectory else {
            status = "The Chrome module is already using \(profile.displayName)."
            return
        }
        guard let sourceURL = connectedSourceURL,
              let previousTarget = target,
              let chromeApplicationURL = ManagedWindowController.installedChromeApplicationURL()
        else {
            state = .failed
            status = "Pomo could not reopen the current page with that Chrome profile."
            return
        }

        let targetFrame = anchor.map(Self.browserFrame(beside:)) ?? desiredPresentationFrame
        let launchAccessibilityFrame = targetFrame.map(
            ManagedWindowController.accessibilityFrame(fromAppKit:)
        ) ?? CGRect(x: 0, y: 0, width: 560, height: 419)
        let initialAccessibilityFrame = launchAccessibilityFrame
        let expectedURL = (try? ManagedWindowController.companionPresentationURL(for: sourceURL))
            ?? sourceURL
        desiredPresentationFrame = targetFrame
        let shouldPresent = isCompanionPresented
        desiredPresentationVisible = shouldPresent && anchor?.isVisible == true
        presentationVisible = false
        isWorking = true
        state = .connecting
        isPlaying = false
        status = "Switching the Chrome module to \(profile.displayName)…"
        if let targetFrame {
            presentationMask.beginPreparation(for: targetFrame.size)
            presentationMask.beginLoading(
                at: targetFrame,
                above: previousTarget.windowID,
                processIdentifier: previousTarget.processIdentifier
            )
        }
        let activePlacementTask = cancelPendingPlacement()
        let activeVisibilityTask = visibilityTask

        Task { [weak self] in
            await activePlacementTask?.value
            await activeVisibilityTask?.value
            guard let self else { return }

            let closeResult = await Task.detached(priority: .userInitiated) {
                Result { try ManagedWindowController.close(previousTarget) }
            }.value
            if case .failure(let error) = closeResult {
                let oldWindowIsAlreadyGone: Bool
                if let managedError = error as? ManagedWindowError {
                    switch managedError {
                    case .windowClosed, .applicationClosed:
                        oldWindowIsAlreadyGone = true
                    default:
                        oldWindowIsAlreadyGone = false
                    }
                } else {
                    oldWindowIsAlreadyGone = false
                }
                guard oldWindowIsAlreadyGone else {
                    self.isWorking = false
                    self.presentationMask.hide()
                    self.fail(error)
                    return
                }
            }

            self.target = nil
            self.connectedWindowTitle = ""
            self.connectedProfileName = ""
            self.connectedProfileDirectory = ""
            self.connectedSourceURL = nil

            let launchResult: Result<ManagedWindowTarget, Error> = await Task.detached(
                priority: .userInitiated
            ) {
                do {
                    return .success(try await ManagedWindowController.launchChromeCompanion(
                        at: sourceURL,
                        applicationURL: chromeApplicationURL,
                        profileDirectory: profileDirectory,
                        initialAccessibilityFrame: initialAccessibilityFrame
                    ))
                } catch {
                    return .failure(error)
                }
            }.value

            switch launchResult {
            case .success(let replacement):
                self.target = replacement
                self.connectedWindowTitle = replacement.title
                self.connectedProfileName = profile.displayName
                self.connectedProfileDirectory = profileDirectory
                self.connectedSourceURL = sourceURL
                self.isCompanionPresented = shouldPresent
                if let targetFrame {
                    await self.finishOpening(
                        replacement,
                        at: targetFrame,
                        expectedURL: expectedURL
                    )
                } else {
                    self.isWorking = false
                    self.state = .connected
                    self.status = "Chrome switched to \(profile.displayName) in the background. Show Pomo to reveal it."
                }
            case .failure(let error):
                self.isWorking = false
                self.presentationMask.hide()
                self.isCompanionPresented = false
                self.desiredPresentationVisible = false
                self.presentationVisible = false
                self.fail(error)
            }
        }
    }

    func togglePlayback() {
        performSemanticAction(
            name: "Play / Pause",
            labels: ["Pause", "Play"]
        )
    }

    func nextTrack() {
        performSemanticAction(
            name: "Next",
            labels: ["Next", "Next video", "Next track"]
        )
    }

    func previousTrack() {
        performSemanticAction(
            name: "Previous",
            labels: ["Previous", "Previous video", "Previous track"]
        )
    }

    func placeBeside(_ anchor: NSWindow?) {
        guard !isWorking else { return }
        guard target != nil else {
            status = "Open the Chrome module before placing it."
            state = .disconnected
            return
        }
        guard let anchor else {
            status = "Show Pomo before placing the browser beside it."
            return
        }

        isCompanionPresented = true
        status = "Docking the Chrome module…"
        updateWindowVisibility(anchor.isVisible, beside: anchor)
    }

    /// Re-docks once the HUD has stopped moving. AppKit emits a stream of frame
    /// notifications during a drag; moving Chrome for every one made the module
    /// chase the HUD and flip sides near display edges.
    func redockBeside(_ anchor: NSWindow?) {
        guard let anchor, target != nil else { return }
        let frame = Self.browserFrame(beside: anchor)
        desiredPresentationFrame = frame
        guard presentationVisible else { return }
        guard visibilityTask == nil else { return }
        placementGeneration &+= 1
        let generation = placementGeneration
        placementTask?.cancel()
        placementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled,
                  let self,
                  generation == self.placementGeneration,
                  let target = self.target
            else { return }

            let accessibilityFrame = ManagedWindowController.accessibilityFrame(
                fromAppKit: frame
            )
            let currentFrame = ManagedWindowController.appKitFrame(
                fromAccessibility: target.frame
            )
            self.presentationMask.beginUnloading(
                at: currentFrame,
                above: target.windowID,
                processIdentifier: target.processIdentifier
            )
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let hidden = try ManagedWindowController.setVisible(false, for: target)
                    let retargeted = Self.target(
                        hidden,
                        replacingFrameWith: accessibilityFrame
                    )
                    return try ManagedWindowController.setHiddenFrame(
                        accessibilityFrame,
                        for: retargeted
                    )
                }
            }.value
            guard !Task.isCancelled, generation == self.placementGeneration else { return }
            switch result {
            case .success(let updated):
                self.target = updated
                self.presentationVisible = false
                self.presentationMask.coverParkedWindow(
                    above: updated.windowID,
                    processIdentifier: updated.processIdentifier
                )
                if self.desiredPresentationVisible {
                    let showResult = await Task.detached(priority: .userInitiated) {
                        Result { try ManagedWindowController.setVisible(true, for: updated) }
                    }.value
                    guard !Task.isCancelled,
                          generation == self.placementGeneration
                    else { return }
                    switch showResult {
                    case .success(let visible):
                        self.target = visible
                        self.presentationVisible = true
                        self.presentationMask.present(
                            around: frame,
                            above: visible.windowID,
                            processIdentifier: visible.processIdentifier
                        )
                    case .failure(let error):
                        if self.invalidatesTarget(error) {
                            self.fail(error)
                        } else {
                            self.isCompanionPresented = self.presentationVisible
                            self.presentationMask.completeParking()
                            self.status = error.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                self.presentationMask.hide()
                if self.invalidatesTarget(error) {
                    self.fail(error)
                }
            }
            if generation == self.placementGeneration {
                self.placementTask = nil
            }
        }
    }

    /// Matches the companion's presentation state to Pomo's visibility.
    func setCompanionVisible(_ hudVisible: Bool, beside anchor: NSWindow?) {
        updateWindowVisibility(hudVisible && isCompanionPresented, beside: anchor)
    }

    func showCompanion(beside anchor: NSWindow?) {
        guard isConnected else { return }
        isCompanionPresented = true
        updateWindowVisibility(true, beside: anchor)
    }

    func hideCompanion() {
        guard isConnected else { return }
        isCompanionPresented = false
        updateWindowVisibility(false, beside: nil)
    }

    func toggleCompanion(beside anchor: NSWindow?) {
        if isCompanionPresented {
            hideCompanion()
        } else {
            showCompanion(beside: anchor)
        }
    }

    static func prefersCompanion(for rawValue: String) -> Bool {
        guard let host = sourceURL(from: rawValue)?.host?.lowercased() else { return false }
        return host == "youtu.be"
            || host == "youtube.com"
            || host.hasSuffix(".youtube.com")
    }

    private func updateWindowVisibility(_ visible: Bool, beside anchor: NSWindow?) {
        desiredPresentationVisible = visible
        if let anchor {
            desiredPresentationFrame = Self.browserFrame(beside: anchor)
        }
        cancelPendingPlacement()
        // While opening, this method records only the latest presentation
        // intent. `finishOpening` owns the sole reveal gate after semantic
        // readiness and final placement have both succeeded.
        guard state != .connecting else { return }
        guard target != nil, visibilityTask == nil else { return }

        visibilityTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let target = self.target {
                let requestedVisibility = self.desiredPresentationVisible
                let intendedFrame = self.desiredPresentationFrame

                if !requestedVisibility {
                    if self.presentationVisible, let intendedFrame {
                        self.presentationMask.beginUnloading(
                            at: intendedFrame,
                            above: target.windowID,
                            processIdentifier: target.processIdentifier
                        )
                    }
                    let hideResult = await Task.detached(priority: .userInitiated) {
                        Result { try ManagedWindowController.setVisible(false, for: target) }
                    }.value
                    guard !Task.isCancelled else { break }
                    switch hideResult {
                    case .success(let hidden):
                        self.target = hidden
                        self.presentationVisible = false
                        self.presentationMask.coverParkedWindow(
                            above: hidden.windowID,
                            processIdentifier: hidden.processIdentifier
                        )
                        self.presentationMask.completeParking()
                        self.state = .connected
                        self.lastAction = "Hid browser module"
                        self.status = "Chrome module is hidden."
                    case .failure(let error):
                        if self.invalidatesTarget(error) {
                            self.fail(error)
                        } else {
                            if self.presentationVisible, let intendedFrame {
                                self.presentationMask.present(
                                    around: intendedFrame,
                                    above: target.windowID,
                                    processIdentifier: target.processIdentifier
                                )
                            }
                            self.status = error.localizedDescription
                        }
                    }
                } else if let intendedFrame {
                    if self.presentationVisible {
                        self.presentationMask.beginUnloading(
                            at: intendedFrame,
                            above: target.windowID,
                            processIdentifier: target.processIdentifier
                        )
                    }
                    let accessibilityFrame = ManagedWindowController.accessibilityFrame(
                        fromAppKit: intendedFrame
                    )
                    let wasPresentationVisible = self.presentationVisible
                    let placementResult = await Task.detached(priority: .userInitiated) {
                        Result {
                            let hidden = wasPresentationVisible
                                ? try ManagedWindowController.setVisible(false, for: target)
                                : target
                            let retargeted = Self.target(
                                hidden,
                                replacingFrameWith: accessibilityFrame
                            )
                            let sizeDelta = abs(hidden.frame.width - accessibilityFrame.width)
                                + abs(hidden.frame.height - accessibilityFrame.height)
                            guard sizeDelta > 8 else { return retargeted }
                            return try ManagedWindowController.setHiddenFrame(
                                accessibilityFrame,
                                for: retargeted
                            )
                        }
                    }.value
                    guard !Task.isCancelled else { break }
                    switch placementResult {
                    case .success(let placed):
                        self.target = placed
                        self.presentationVisible = false
                        self.presentationMask.coverParkedWindow(
                            above: placed.windowID,
                            processIdentifier: placed.processIdentifier
                        )

                        // A hide request may have arrived while AX was settling.
                        // Honor the latest intent before any reveal, so rapid
                        // clicks converge without a one-frame flash.
                        guard self.desiredPresentationVisible else { continue }
                        let showResult = await Task.detached(priority: .userInitiated) {
                            Result { try ManagedWindowController.setVisible(true, for: placed) }
                        }.value
                        guard !Task.isCancelled else { break }
                        switch showResult {
                        case .success(let shown):
                            self.target = shown
                            self.presentationVisible = true
                            self.presentationMask.present(
                                around: intendedFrame,
                                above: shown.windowID,
                                processIdentifier: shown.processIdentifier
                            )
                            self.state = .connected
                            self.lastAction = "Showed browser module"
                            self.status = "Chrome module is visible beside Pomo."
                        case .failure(let error):
                            if self.invalidatesTarget(error) {
                                self.fail(error)
                            } else {
                                self.isCompanionPresented = self.presentationVisible
                                self.presentationMask.completeParking()
                                self.status = error.localizedDescription
                            }
                        }
                    case .failure(let error):
                        self.presentationVisible = false
                        self.presentationMask.completeParking()
                        if self.invalidatesTarget(error) {
                            self.fail(error)
                        } else {
                            self.isCompanionPresented = self.presentationVisible
                            self.status = error.localizedDescription
                        }
                    }
                } else {
                    self.isCompanionPresented = self.presentationVisible
                    self.status = "Show Pomo before restoring the browser module."
                }
                if requestedVisibility == self.desiredPresentationVisible {
                    break
                }
            }
            self.visibilityTask = nil
        }
    }

    /// Drains pending presentation work, then restores a hidden companion before
    /// Pomo exits so Chrome can never be stranded transparent.
    func restoreBeforeTermination() async {
        desiredPresentationVisible = false
        let activePlacementTask = cancelPendingPlacement()
        let activeVisibilityTask = visibilityTask
        activeVisibilityTask?.cancel()
        await activePlacementTask?.value
        await activeVisibilityTask?.value
        guard let target, let desiredPresentationFrame else { return }
        let accessibilityFrame = ManagedWindowController.accessibilityFrame(
            fromAppKit: desiredPresentationFrame
        )
        _ = await Task.detached(priority: .userInitiated) {
            let retargeted = Self.target(
                target,
                replacingFrameWith: accessibilityFrame
            )
            _ = try? ManagedWindowController.setVisible(true, for: retargeted)
        }.value
        presentationMask.hide()
    }

    private func performSemanticAction(name: String, labels: [String]) {
        guard !isWorking else { return }
        guard let target else {
            status = "Open the Chrome module first."
            state = .disconnected
            return
        }

        isWorking = true
        status = "Finding \(name.lowercased()) in the connected window…"

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try SemanticComputerUse.pressFirstControl(
                        in: target,
                        matching: labels,
                        actionName: name
                    )
                }
            }.value
            guard let self else { return }
            self.isWorking = false
            switch result {
            case .success(let receipt):
                self.state = .connected
                self.lastAction = "\(receipt.action) · \(receipt.matchedLabel)"
                if name == "Play / Pause" {
                    let label = receipt.matchedLabel
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    // The label names the action available before the press.
                    // Pressing Play means playback is now active; pressing
                    // Pause means it is now stopped.
                    self.isPlaying = label == "play" || label.hasPrefix("play ")
                }
                self.status = "Sent \(receipt.action.lowercased()) to the Chrome module."
            case .failure(let error):
                self.fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        if invalidatesTarget(error) {
            presentationMask.hide()
            cancelPendingPlacement()
            visibilityTask?.cancel()
            visibilityTask = nil
            target = nil
            desiredPresentationFrame = nil
            desiredPresentationVisible = false
            presentationVisible = false
            connectedWindowTitle = ""
            connectedProfileName = ""
            connectedProfileDirectory = ""
            connectedSourceURL = nil
            isPlaying = false
            isCompanionPresented = false
        }
        state = target == nil ? .failed : .connected
        status = error.localizedDescription
    }

    private func finishOpening(
        _ target: ManagedWindowTarget,
        at frame: CGRect,
        expectedURL: URL
    ) async {
        let accessibilityFrame = ManagedWindowController.accessibilityFrame(fromAppKit: frame)
        let clock = ContinuousClock()
        var currentTarget = target
        var placementFailure: Error?

        // Move the exact AX-backed window underneath the already-visible loader.
        // Keeping Chrome on-screen lets its player render and publish AX state;
        // parking here caused the readiness check to wait for the full timeout.
        let initialPlacementResult = await Task.detached(priority: .userInitiated) {
            Result {
                try ManagedWindowController.setFrame(
                    accessibilityFrame,
                    for: target
                )
            }
        }.value
        switch initialPlacementResult {
        case .success(let placed):
            currentTarget = placed
            self.target = placed
            presentationMask.beginLoading(
                at: frame,
                above: placed.windowID,
                processIdentifier: placed.processIdentifier
            )
            presentationMask.finishInPlacePreparation()
        case .failure(let error):
            _ = await Task.detached(priority: .userInitiated) {
                try? ManagedWindowController.close(target)
            }.value
            self.target = nil
            isWorking = false
            presentationMask.hide()
            fail(error)
            return
        }

        let deadline = clock.now.advanced(by: .seconds(18))
        var latestReadiness: BrowserPlaybackReadiness?
        var attemptedPlaybackStart = false
        var surfaceReady = false
        var playbackObserved = false

        while clock.now < deadline {
            let readinessResult = await Task.detached(priority: .userInitiated) {
                Result {
                    try SemanticComputerUse.playbackReadiness(
                        in: currentTarget,
                        expectedURL: expectedURL
                    )
                }
            }.value

            switch readinessResult {
            case .success(let readiness):
                latestReadiness = readiness
                if readiness.pageMatchesExpectedURL,
                   readiness.playerFound,
                   readiness.canStartPlayback,
                   !attemptedPlaybackStart {
                    attemptedPlaybackStart = true
                    _ = await Task.detached(priority: .userInitiated) {
                        try? SemanticComputerUse.pressFirstControl(
                            in: currentTarget,
                            matching: ["Play"],
                            actionName: "Start playback"
                        )
                    }.value
                }
                if readiness.readyToReveal {
                    surfaceReady = true
                    playbackObserved = readiness.likelyPlaying
                        || attemptedPlaybackStart
                    break
                }
            case .failure(let error):
                if abortsReadinessWait(error) {
                    _ = await Task.detached(priority: .userInitiated) {
                        try? ManagedWindowController.close(currentTarget)
                    }.value
                    isWorking = false
                    self.target = nil
                    presentationMask.hide()
                    fail(error)
                    return
                }
                // Chrome briefly reports stale AX geometry while an app-mode
                // window is settling. The exact CG window id still exists, so
                // retry instead of turning a presentation race into a false
                // identity disconnect. Ordinary controls remain protected by
                // the full identity gate after the reveal phase.
            }

            try? await Task.sleep(for: .milliseconds(300))
        }

        // Chrome can restore saved profile geometry after the first AX write.
        // Re-converge the complete frame underneath the in-place loader.
        var finalTarget = currentTarget
        for finalPlacementAttempt in 0..<4 {
            let sizingTarget = finalTarget
            let finalPlacementResult = await Task.detached(priority: .userInitiated) {
                Result {
                    try ManagedWindowController.setFrame(
                        accessibilityFrame,
                        for: sizingTarget
                    )
                }
            }.value
            switch finalPlacementResult {
            case .success(let updated):
                finalTarget = updated
                placementFailure = nil
            case .failure(let error):
                placementFailure = error
            }
            if placementFailure == nil { break }
            if finalPlacementAttempt < 3 {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }

        if let placementFailure {
            _ = await Task.detached(priority: .userInitiated) {
                try? ManagedWindowController.close(finalTarget)
            }.value
            self.target = nil
            isWorking = false
            presentationMask.hide()
            fail(placementFailure)
            return
        }

        let shouldReveal = desiredPresentationVisible && surfaceReady
        if shouldReveal {
            let revealResult = await Task.detached(priority: .userInitiated) {
                Result { try ManagedWindowController.setVisible(true, for: finalTarget) }
            }.value
            switch revealResult {
            case .success(let visibleTarget):
                finalTarget = visibleTarget
                presentationVisible = true
                presentationMask.present(
                    around: frame,
                    above: visibleTarget.windowID,
                    processIdentifier: visibleTarget.processIdentifier
                )
            case .failure(let error):
                _ = await Task.detached(priority: .userInitiated) {
                    try? ManagedWindowController.close(finalTarget)
                }.value
                self.target = nil
                isWorking = false
                presentationMask.hide()
                fail(error)
                return
            }
        } else {
            let parkedResult = await Task.detached(priority: .userInitiated) {
                Result { try ManagedWindowController.setVisible(false, for: finalTarget) }
            }.value
            switch parkedResult {
            case .success(let parkedTarget):
                finalTarget = parkedTarget
                presentationVisible = false
                presentationMask.coverParkedWindow(
                    above: parkedTarget.windowID,
                    processIdentifier: parkedTarget.processIdentifier
                )
                presentationMask.completeParking()
            case .failure(let error):
                _ = await Task.detached(priority: .userInitiated) {
                    try? ManagedWindowController.close(finalTarget)
                }.value
                self.target = nil
                isWorking = false
                presentationMask.hide()
                fail(error)
                return
            }
        }
        self.target = finalTarget
        isPlaying = playbackObserved

        isWorking = false
        state = .connected
        lastAction = surfaceReady
            ? "Opened browser module after its player became ready"
            : "Opened browser module after readiness timeout"

        if surfaceReady, shouldReveal {
            status = playbackObserved
                ? "Chrome module is ready and playing beside Pomo."
                : "Chrome module is ready beside Pomo."
        } else if surfaceReady {
            status = "Chrome module is ready in the background. Show Pomo to reveal it."
        } else if latestReadiness?.pageMatchesExpectedURL == true,
                  latestReadiness?.playerFound == true {
            isCompanionPresented = false
            desiredPresentationVisible = false
            status = "YouTube needs attention. Click the video button to inspect it."
        } else {
            isCompanionPresented = false
            desiredPresentationVisible = false
            status = "YouTube took too long to become ready. Click the video button to inspect it."
        }
    }

    private func invalidatesTarget(_ error: Error) -> Bool {
        guard let error = error as? ManagedWindowError else { return false }
        switch error {
        case .applicationClosed, .windowClosed, .windowIdentityChanged,
             .accessibilityPermissionRequired:
            return true
        default:
            return target == nil
        }
    }

    private func abortsReadinessWait(_ error: Error) -> Bool {
        guard let error = error as? ManagedWindowError else { return false }
        switch error {
        case .applicationClosed, .windowClosed, .accessibilityPermissionRequired:
            return true
        default:
            return false
        }
    }

    @discardableResult
    private func cancelPendingPlacement() -> Task<Void, Never>? {
        placementGeneration &+= 1
        let task = placementTask
        placementTask = nil
        task?.cancel()
        return task
    }

    private static func sourceURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else { return nil }
        return url
    }

    private static func browserFrame(beside anchor: NSWindow) -> CGRect {
        let screen = anchor.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? anchor.frame.insetBy(dx: -600, dy: -400)
        return ManagedWindowController.companionFrame(
            beside: anchor.frame,
            in: visible
        )
    }

    nonisolated private static func target(
        _ target: ManagedWindowTarget,
        replacingFrameWith frame: CGRect
    ) -> ManagedWindowTarget {
        ManagedWindowTarget(
            windowID: target.windowID,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            applicationName: target.applicationName,
            title: target.title,
            frame: frame
        )
    }
}
