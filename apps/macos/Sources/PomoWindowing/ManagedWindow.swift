import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

@_silgen_name("_AXUIElementGetWindow")
private func pomoAXWindowID(
    _ element: AXUIElement,
    _ windowID: UnsafeMutablePointer<CGWindowID>
) -> AXError

// Lattices' zero-motion visibility substrate. SkyLight is resolved at runtime;
// unsupported macOS versions fail closed instead of moving or minimizing a
// user's Chrome window.
private typealias SLSMainConnectionIDFunction = @convention(c) () -> Int32
private typealias SLSDisableUpdateFunction = @convention(c) (Int32) -> Int32
private typealias SLSReenableUpdateFunction = @convention(c) (Int32) -> Int32

private let pomoSkyLightHandle = dlopen(
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
    RTLD_NOW
)

private let pomoSLSMainConnectionID: SLSMainConnectionIDFunction? = {
    guard let pomoSkyLightHandle,
          let symbol = dlsym(pomoSkyLightHandle, "SLSMainConnectionID")
    else { return nil }
    return unsafeBitCast(symbol, to: SLSMainConnectionIDFunction.self)
}()

private let pomoSLSDisableUpdate: SLSDisableUpdateFunction? = {
    guard let pomoSkyLightHandle,
          let symbol = dlsym(pomoSkyLightHandle, "SLSDisableUpdate")
    else { return nil }
    return unsafeBitCast(symbol, to: SLSDisableUpdateFunction.self)
}()

private let pomoSLSReenableUpdate: SLSReenableUpdateFunction? = {
    guard let pomoSkyLightHandle,
          let symbol = dlsym(pomoSkyLightHandle, "SLSReenableUpdate")
    else { return nil }
    return unsafeBitCast(symbol, to: SLSReenableUpdateFunction.self)
}()

/// Stable identity for one Pomo-managed macOS window.
///
/// Pomo deliberately keeps the Core Graphics window id and process id together:
/// neither an application bundle id nor a mutable window title is specific
/// enough to safely drive one Chrome window when several are open.
public struct ManagedWindowTarget: Codable, Equatable, Sendable {
    public let windowID: UInt32
    public let processIdentifier: Int32
    public let bundleIdentifier: String
    public let applicationName: String
    public let title: String
    public let frame: CGRect

    public init(
        windowID: UInt32,
        processIdentifier: Int32,
        bundleIdentifier: String,
        applicationName: String,
        title: String,
        frame: CGRect
    ) {
        self.windowID = windowID
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.title = title
        self.frame = frame
    }
}

/// Non-sensitive Chrome profile metadata used to make profile selection
/// explicit. Pomo reads only Chrome's `Local State` profile index; it never
/// opens profile cookies, history, passwords, or account tokens.
public struct ChromeProfile: Identifiable, Equatable, Sendable {
    public let directoryName: String
    public let displayName: String
    public let accountLabel: String?

    public var id: String { directoryName }

    public init(directoryName: String, displayName: String, accountLabel: String?) {
        self.directoryName = directoryName
        self.displayName = displayName
        self.accountLabel = accountLabel
    }
}

public struct ChromeProfileCatalog: Equatable, Sendable {
    public let profiles: [ChromeProfile]
    public let lastUsedDirectory: String?

    public init(profiles: [ChromeProfile], lastUsedDirectory: String?) {
        self.profiles = profiles
        self.lastUsedDirectory = lastUsedDirectory
    }
}

public enum ManagedWindowError: LocalizedError {
    case accessibilityPermissionRequired
    case invalidCompanionURL
    case chromeNotInstalled
    case chromeProfileUnavailable
    case companionLaunchFailed(String)
    case companionCreationTimedOut
    case applicationClosed
    case windowClosed
    case windowIdentityChanged
    case accessibilityLookupFailed(String)
    case accessibilityActionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "Allow Pomo to control your computer in System Settings, then try again."
        case .invalidCompanionURL:
            return "Paste a valid HTTP or HTTPS media URL before opening the Chrome module."
        case .chromeNotInstalled:
            return "Google Chrome is not installed. Install Chrome before opening the browser module."
        case .chromeProfileUnavailable:
            return "That Chrome profile is no longer available. Choose another profile in Pomo Settings."
        case .companionLaunchFailed(let detail):
            return "Chrome could not open the browser module. \(detail)"
        case .companionCreationTimedOut:
            return "Chrome opened, but Pomo could not identify a new companion window. Your existing Chrome windows were left untouched."
        case .applicationClosed:
            return "Chrome is no longer running."
        case .windowClosed:
            return "The Chrome module was closed."
        case .windowIdentityChanged:
            return "The connected window could not be verified, so Pomo disconnected rather than controlling another window."
        case .accessibilityLookupFailed(let detail), .accessibilityActionFailed(let detail):
            return detail
        }
    }
}

/// The small window-management substrate Pomo needs from Lattices: create an
/// explicit companion, verify its identity, and place it. It is linked into Pomo;
/// no Lattices process or daemon is involved.
public enum ManagedWindowController {
    private static let parkingHandleSize: CGFloat = 40
    private static let chromeBundleIDOrder = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
    ]
    private static let chromeBundleIDs = Set(chromeBundleIDOrder)

    public static var accessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Requests the single permission used by both window placement and semantic
    /// browser control. Because this code runs in-process, macOS attributes the
    /// grant to Pomo rather than to a helper product.
    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }

    /// Resolves the installed Chrome bundle, preferring an already-running
    /// channel so the companion joins the user's existing browser process and
    /// profile instead of creating a Pomo-owned browser session.
    public static func installedChromeApplicationURL() -> URL? {
        for bundleID in chromeBundleIDOrder {
            if let running = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated }),
               let bundleURL = running.bundleURL {
                return bundleURL
            }
        }

        for bundleID in chromeBundleIDOrder {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        return nil
    }

    /// Reads Chrome's profile index for the selected channel. `Local State`
    /// contains display metadata only; no per-profile browser database is read.
    public static func installedChromeProfileCatalog(
        applicationURL: URL
    ) -> ChromeProfileCatalog {
        guard let bundleID = Bundle(url: applicationURL)?.bundleIdentifier,
              let userDataDirectory = chromeUserDataDirectory(for: bundleID)
        else {
            return ChromeProfileCatalog(profiles: [], lastUsedDirectory: nil)
        }
        return chromeProfileCatalog(in: userDataDirectory)
    }

    /// Keeps ordinary YouTube URLs on the normal first-party page. YouTube's
    /// `/embed/` player is not a standalone browser destination: when opened as
    /// a top-level Chrome app window it has no enclosing-page Referer and fails
    /// with player error 153. Direct embed URLs are therefore canonicalized back
    /// to their normal watch or playlist page.
    public static func companionPresentationURL(for source: URL) throws -> URL {
        guard let scheme = source.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = source.host?.lowercased(),
              !host.isEmpty
        else {
            throw ManagedWindowError.invalidCompanionURL
        }

        let youtubeHosts = Set([
            "youtube.com",
            "www.youtube.com",
            "m.youtube.com",
            "music.youtube.com",
            "youtu.be",
        ])
        guard youtubeHosts.contains(host) else { return source }

        let components = URLComponents(url: source, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value ?? ""
        }
        let pathParts = source.path.split(separator: "/").map(String.init)
        guard pathParts.first == "embed", pathParts.count >= 2 else {
            return source
        }

        var presentation = URLComponents()
        presentation.scheme = "https"
        presentation.host = "www.youtube.com"

        if pathParts[1] == "videoseries" {
            guard let list = query["list"], !list.isEmpty else {
                throw ManagedWindowError.invalidCompanionURL
            }
            presentation.path = "/playlist"
            presentation.queryItems = [URLQueryItem(name: "list", value: list)]
        } else {
            presentation.path = "/watch"
            var items = [URLQueryItem(name: "v", value: pathParts[1])]
            for name in ["list", "index"] {
                if let value = query[name], !value.isEmpty {
                    items.append(URLQueryItem(name: name, value: value))
                }
            }
            if let start = query["start"], !start.isEmpty {
                items.append(URLQueryItem(name: "t", value: "\(start)s"))
            }
            presentation.queryItems = items
        }

        guard let url = presentation.url else {
            throw ManagedWindowError.invalidCompanionURL
        }
        return url
    }

    /// Opens one dedicated Chrome app-mode window and returns only the window
    /// created by this call. Existing Chrome window ids are snapshotted first;
    /// ordinary browser windows are never adopted as a fallback.
    public static func launchChromeCompanion(
        at sourceURL: URL,
        applicationURL: URL,
        profileDirectory: String? = nil,
        initialAccessibilityFrame: CGRect? = nil,
        timeout: Duration = .seconds(12)
    ) async throws -> ManagedWindowTarget {
        guard accessibilityTrusted else {
            throw ManagedWindowError.accessibilityPermissionRequired
        }

        guard let bundle = Bundle(url: applicationURL),
              let bundleID = bundle.bundleIdentifier,
              chromeBundleIDs.contains(bundleID),
              let executableName = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
        else {
            throw ManagedWindowError.chromeNotInstalled
        }

        let presentationURL = try companionPresentationURL(for: sourceURL)
        let requestedProfile = profileDirectory?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let requestedProfile, !requestedProfile.isEmpty {
            let catalog = installedChromeProfileCatalog(applicationURL: applicationURL)
            guard catalog.profiles.contains(where: {
                $0.directoryName == requestedProfile
            }) else {
                throw ManagedWindowError.chromeProfileUnavailable
            }
        }
        let previousWindowIDs = Set(chromeWindowRecords(allWindows()).map(\.id))
        let executableURL = applicationURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName, isDirectory: false)

        let process = Process()
        process.executableURL = executableURL
        process.arguments = chromeLaunchArguments(
            presentationURL: presentationURL,
            profileDirectory: requestedProfile,
            initialAccessibilityFrame: initialAccessibilityFrame
        )
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw ManagedWindowError.companionLaunchFailed(error.localizedDescription)
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var stableCandidateID: UInt32?
        var stableCandidateProcessIdentifier: Int32?
        var stableCandidateObservations = 0
        var suppressedCandidateIDs = Set<UInt32>()
        var suppressedCandidates: [UInt32: ChromeWindowRecord] = [:]
        var suppressionFailure: Error?
        while clock.now < deadline {
            if Task.isCancelled {
                cleanupUnadoptedCompanionWindows(
                    previousWindowIDs: previousWindowIDs,
                    rememberedCandidates: Array(suppressedCandidates.values)
                )
                throw CancellationError()
            }
            // Use the full window list because a surface can be absent from the
            // on-screen-only list while launch updates are suppressed.
            let records = chromeWindowRecords(allWindows())
            let newCandidates = records.filter {
                !previousWindowIDs.contains($0.id)
                    && chromeBundleIDs.contains($0.bundleIdentifier)
                    && $0.layer == 0
                    && $0.bounds.width >= 240
                    && $0.bounds.height >= 120
            }
            let matchingCandidates = newCandidates.filter {
                accessibilityDocumentURL(for: $0).map {
                    pageIdentity(for: $0) == pageIdentity(for: presentationURL)
                } ?? false
            }

            // A cold Chrome profile can restore unrelated ordinary windows
            // before publishing the requested app window. Only park a new
            // window whose exact AXDocument matches the requested page; never
            // touch every post-launch Chrome surface as a class.
            for candidate in matchingCandidates where !suppressedCandidateIDs.contains(candidate.id) {
                do {
                    try setCompositorVisible(
                        false,
                        windowID: candidate.id,
                        processIdentifier: candidate.pid,
                        bundleIdentifier: candidate.bundleIdentifier,
                        presentationFrame: candidate.bounds
                    )
                    suppressedCandidateIDs.insert(candidate.id)
                    suppressedCandidates[candidate.id] = candidate
                } catch {
                    suppressionFailure = error
                }
            }

            // Parked windows can lag in the CG snapshot. Keep only records that
            // were URL-verified as this launch's companion.
            let candidateRecords = deduplicatedChromeWindowRecords(
                matchingCandidates + Array(suppressedCandidates.values)
            )

            if let candidate = newCompanionCandidate(
                previousWindowIDs: previousWindowIDs,
                records: candidateRecords
            ), let target = try? managedTarget(for: candidate) {
                if stableCandidateID == candidate.id,
                   stableCandidateProcessIdentifier == candidate.pid {
                    stableCandidateObservations += 1
                } else {
                    stableCandidateID = candidate.id
                    stableCandidateProcessIdentifier = candidate.pid
                    stableCandidateObservations = 1
                }

                // Chrome can publish a provisional app-mode CG window and
                // replace it as the profile-backed page attaches. Returning on
                // the first frame leaves a valid-looking id that soon becomes
                // an unowned compositor ghost. Require the exact CG+AX mapping
                // to survive several polls before Pomo adopts it.
                if stableCandidateObservations >= 4 {
                    guard suppressedCandidateIDs.contains(candidate.id) else {
                        try? close(target)
                        throw suppressionFailure
                            ?? ManagedWindowError.accessibilityActionFailed(
                                "Pomo could not hide Chrome safely during startup."
                            )
                    }
                    return target
                }
            } else {
                stableCandidateID = nil
                stableCandidateProcessIdentifier = nil
                stableCandidateObservations = 0
            }
            // Cancellation is handled at the top of the next iteration so the
            // exact launch candidates are cleaned up before this method exits.
            try? await Task.sleep(for: .milliseconds(25))
        }
        cleanupUnadoptedCompanionWindows(
            previousWindowIDs: previousWindowIDs,
            rememberedCandidates: Array(suppressedCandidates.values)
        )
        throw ManagedWindowError.companionCreationTimedOut
    }

    /// Re-resolves a target from its exact CG window id and process id. This is
    /// the verification gate every mutating action passes through.
    public static func refresh(_ target: ManagedWindowTarget) throws -> ManagedWindowTarget {
        guard let app = NSRunningApplication(processIdentifier: target.processIdentifier),
              !app.isTerminated
        else {
            throw ManagedWindowError.applicationClosed
        }
        guard app.bundleIdentifier == target.bundleIdentifier else {
            throw ManagedWindowError.windowIdentityChanged
        }
        let window = allWindows().first(where: {
            $0.id == target.windowID && $0.pid == target.processIdentifier && $0.layer == 0
        })
        let exactAccessibilityWindow = exactAccessibilityWindow(
            pid: target.processIdentifier,
            windowID: target.windowID
        )
        guard window != nil || exactAccessibilityWindow != nil else {
            throw ManagedWindowError.windowClosed
        }

        // CGWindowName can temporarily disappear after a compositor alpha
        // transition even though the exact id and pid are unchanged. Keep using
        // the last AX-verified title in that case; falling straight to geometry
        // can be ambiguous when Chrome retains an internal Aura window at the
        // same frame.
        let resolutionTitle = accessibilityResolutionTitle(
            currentCGTitle: window?.title ?? "",
            lastVerifiedTitle: target.title
        )

        let element: AXUIElement
        if let exactAccessibilityWindow {
            element = exactAccessibilityWindow
        } else if let window {
            element = try resolveAccessibilityWindow(
                pid: window.pid,
                windowID: window.id,
                frame: window.bounds,
                title: resolutionTitle
            )
        } else {
            throw ManagedWindowError.windowClosed
        }
        let title = stringValue(element, attribute: kAXTitleAttribute)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let frame = accessibilityFrame(of: element) ?? window?.bounds ?? target.frame

        return ManagedWindowTarget(
            windowID: target.windowID,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            applicationName: app.localizedName ?? target.applicationName,
            title: title?.isEmpty == false ? title! : resolutionTitle,
            frame: frame
        )
    }

    /// Provides the verified AX window to the semantic computer-use layer.
    public static func withResolvedAccessibilityWindow<T>(
        _ target: ManagedWindowTarget,
        perform body: (AXUIElement) throws -> T
    ) throws -> T {
        let current = try refresh(target)
        let window = try resolveAccessibilityWindow(
            pid: current.processIdentifier,
            windowID: current.windowID,
            frame: current.frame,
            title: current.title
        )
        return try body(window)
    }

    /// Moves and resizes only the verified companion window. This does not focus
    /// Chrome or synthesize input.
    @discardableResult
    public static func setFrame(
        _ frame: CGRect,
        for target: ManagedWindowTarget
    ) throws -> ManagedWindowTarget {
        let sized = try setSize(frame.size, for: target)
        return try setPosition(frame.origin, for: sized)
    }

    /// Resizes the exact verified companion without moving it. Launch uses this
    /// while the real Chrome window is compositor-hidden, so profile restoration
    /// and size convergence cannot make an on-screen window jump.
    @discardableResult
    public static func setSize(
        _ size: CGSize,
        for target: ManagedWindowTarget
    ) throws -> ManagedWindowTarget {
        guard accessibilityTrusted else {
            throw ManagedWindowError.accessibilityPermissionRequired
        }

        let applied = try withResolvedAccessibilityWindow(target) { window -> CGRect in
            var requestedSize = size
            guard let dimensions = AXValueCreate(.cgSize, &requestedSize) else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Could not encode the requested browser size."
                )
            }

            var sizeSettled = false
            var toggledZoomState = false
            if zoomedState(window) == true {
                toggledZoomState = toggleZoom(window)
                Thread.sleep(forTimeInterval: 0.15)
            }

            for sizeAttempt in 0..<4 {
                let sizeResult = AXUIElementSetAttributeValue(
                    window,
                    kAXSizeAttribute as CFString,
                    dimensions
                )
                guard sizeResult == .success else {
                    throw ManagedWindowError.accessibilityActionFailed(
                        "Chrome refused the requested window size (AX error \(sizeResult.rawValue))."
                    )
                }

                var appliedSizeFrame: CGRect?
                for _ in 0..<10 {
                    Thread.sleep(forTimeInterval: 0.04)
                    guard let applied = accessibilityFrame(of: window) else { break }
                    appliedSizeFrame = applied
                    if abs(applied.width - size.width) + abs(applied.height - size.height) <= 6 {
                        sizeSettled = true
                        break
                    }
                }
                if sizeSettled { break }

                // Chrome can restore a profile's maximized/tiled state after
                // accepting AXSize. Toggle the exact invisible window out of
                // that state once, then retry. Never
                // toggle twice: doing so simply re-maximizes the window while
                // its animated restore is still settling.
                if sizeAttempt < 3,
                   !toggledZoomState,
                   let appliedSizeFrame,
                   appliedSizeFrame.width > size.width * 1.25
                    || appliedSizeFrame.height > size.height * 1.25 {
                    toggledZoomState = toggleZoom(window)
                    Thread.sleep(forTimeInterval: 0.15)
                }
            }

            guard let applied = accessibilityFrame(of: window) else {
                throw ManagedWindowError.accessibilityLookupFailed(
                    "Pomo could not verify Chrome's resized window."
                )
            }
            guard sizeSettled else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Chrome did not settle at the requested size (requested \(Int(size.width))×\(Int(size.height)); got \(Int(applied.width))×\(Int(applied.height))). Try Redock."
                )
            }
            return applied
        }

        return ManagedWindowTarget(
            windowID: target.windowID,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            applicationName: target.applicationName,
            title: target.title,
            frame: applied
        )
    }

    /// Moves the already-sized exact companion once, immediately before reveal.
    @discardableResult
    public static func setPosition(
        _ position: CGPoint,
        for target: ManagedWindowTarget
    ) throws -> ManagedWindowTarget {
        guard accessibilityTrusted else {
            throw ManagedWindowError.accessibilityPermissionRequired
        }

        let applied = try withResolvedAccessibilityWindow(target) { window -> CGRect in
            var requestedPosition = position
            guard let encodedPosition = AXValueCreate(.cgPoint, &requestedPosition) else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Could not encode the requested browser position."
                )
            }

            var lastAppliedFrame: CGRect?
            for attempt in 0..<2 {
                let result = AXUIElementSetAttributeValue(
                    window,
                    kAXPositionAttribute as CFString,
                    encodedPosition
                )
                guard result == .success else {
                    throw ManagedWindowError.accessibilityActionFailed(
                        "Chrome refused the requested window position (AX error \(result.rawValue))."
                    )
                }
                Thread.sleep(forTimeInterval: 0.04)
                guard let current = accessibilityFrame(of: window) else { continue }
                lastAppliedFrame = current
                if abs(current.minX - position.x) + abs(current.minY - position.y) <= 6 {
                    return current
                }
                if attempt == 0 { Thread.sleep(forTimeInterval: 0.04) }
            }

            if let lastAppliedFrame {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Chrome did not settle beside Pomo (requested \(Int(position.x)), \(Int(position.y)); got \(Int(lastAppliedFrame.minX)), \(Int(lastAppliedFrame.minY))). Try Redock."
                )
            }
            throw ManagedWindowError.accessibilityLookupFailed(
                "Pomo could not verify Chrome's final position."
            )
        }

        return ManagedWindowTarget(
            windowID: target.windowID,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            applicationName: target.applicationName,
            title: target.title,
            frame: applied
        )
    }

    /// Atomically presents or parks one verified foreign window without using
    /// the Dock/minimize animation. WindowServer updates are suspended around
    /// the direct Lattices move, so no intermediate motion is composited.
    @discardableResult
    public static func setVisible(
        _ visible: Bool,
        for target: ManagedWindowTarget
    ) throws -> ManagedWindowTarget {
        let current = try refresh(target)
        // `target.frame` is deliberately the remembered presentation frame.
        // Refreshing a parked window returns its physical 40-point edge frame;
        // using that as the next show destination would make Hide irreversible.
        let presentationFrame = target.frame
        try setCompositorVisible(
            visible,
            windowID: current.windowID,
            processIdentifier: current.processIdentifier,
            bundleIdentifier: current.bundleIdentifier,
            presentationFrame: presentationFrame
        )
        return ManagedWindowTarget(
            windowID: current.windowID,
            processIdentifier: current.processIdentifier,
            bundleIdentifier: current.bundleIdentifier,
            applicationName: current.applicationName,
            title: current.title,
            frame: presentationFrame
        )
    }

    /// Resizes a parked companion without moving it back on-screen, while
    /// retaining the frame that the next show operation should restore.
    @discardableResult
    public static func setHiddenFrame(
        _ presentationFrame: CGRect,
        for target: ManagedWindowTarget
    ) throws -> ManagedWindowTarget {
        let current = try refresh(target)
        let sized = try setSize(presentationFrame.size, for: current)
        return ManagedWindowTarget(
            windowID: sized.windowID,
            processIdentifier: sized.processIdentifier,
            bundleIdentifier: sized.bundleIdentifier,
            applicationName: sized.applicationName,
            title: sized.title,
            frame: presentationFrame
        )
    }

    /// Changes compositor visibility for one exact foreign window. Lattices
    /// positions foreign windows through Accessibility, with WindowServer
    /// updates suspended around the write so the change is composited as one
    /// frame rather than as visible travel. Direct cross-process SkyLight moves
    /// return success inconsistently (and error 1000 on some signed builds), so
    /// they are intentionally not used here.
    private static func setCompositorVisible(
        _ visible: Bool,
        windowID: UInt32,
        processIdentifier: Int32,
        bundleIdentifier: String,
        presentationFrame: CGRect
    ) throws {
        guard let application = NSRunningApplication(
            processIdentifier: processIdentifier
        ), application.bundleIdentifier == bundleIdentifier,
              chromeBundleIDs.contains(bundleIdentifier)
        else {
            throw ManagedWindowError.windowIdentityChanged
        }
        let hasCGIdentity = allWindows().contains(where: {
                  $0.id == windowID
                      && $0.pid == processIdentifier
                      && $0.layer == 0
              })
        var accessibilityWindow = exactAccessibilityWindow(
            pid: processIdentifier,
            windowID: windowID
        )
        guard hasCGIdentity || accessibilityWindow != nil else {
            throw ManagedWindowError.windowIdentityChanged
        }
        // Chrome can publish its CG surface shortly before its AX window. The
        // launch coordinate is already parked, so wait briefly for the exact
        // wid→AX mapping instead of falling back to title or geometry matching.
        if accessibilityWindow == nil {
            for _ in 0..<25 {
                Thread.sleep(forTimeInterval: 0.01)
                accessibilityWindow = exactAccessibilityWindow(
                    pid: processIdentifier,
                    windowID: windowID
                )
                if accessibilityWindow != nil { break }
            }
        }
        guard let accessibilityWindow else {
            throw ManagedWindowError.accessibilityLookupFailed(
                "Pomo could not resolve Chrome's exact window while changing its visibility."
            )
        }
        guard let connection = pomoSLSMainConnectionID,
              let disableUpdate = pomoSLSDisableUpdate,
              let reenableUpdate = pomoSLSReenableUpdate
        else {
            throw ManagedWindowError.accessibilityActionFailed(
                "Instant window visibility is unavailable on this version of macOS."
            )
        }

        let connectionID = connection()
        var destination = visible
            ? presentationFrame.origin
            : parkingOrigin(
                for: presentationFrame,
                screenFrames: NSScreen.screens.map {
                    accessibilityFrame(fromAppKit: $0.frame)
                }
            )
        guard let encodedDestination = AXValueCreate(.cgPoint, &destination) else {
            throw ManagedWindowError.accessibilityActionFailed(
                "Could not encode Chrome's visibility position."
            )
        }
        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetAttributeValue(
            applicationElement,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanFalse
        )
        _ = disableUpdate(connectionID)
        let moveResult = AXUIElementSetAttributeValue(
            accessibilityWindow,
            kAXPositionAttribute as CFString,
            encodedDestination
        )
        if visible, moveResult == .success {
            AXUIElementPerformAction(accessibilityWindow, kAXRaiseAction as CFString)
        }
        _ = reenableUpdate(connectionID)
        AXUIElementSetAttributeValue(
            applicationElement,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
        guard moveResult == .success else {
            throw ManagedWindowError.accessibilityActionFailed(
                "Chrome refused to \(visible ? "show" : "hide") the module (AX error \(moveResult.rawValue))."
            )
        }

        // SkyLight can report success for a no-op on a foreign window. Verify
        // both geometry and visibility so the HUD never flips independently of
        // the real Chrome surface.
        for _ in 0..<20 {
            let isOnScreen = onScreenWindows().contains {
                $0.id == windowID
                    && $0.pid == processIdentifier
                    && $0.layer == 0
            }
            let appliedFrame = exactAccessibilityWindow(
                pid: processIdentifier,
                windowID: windowID
            ).flatMap(accessibilityFrame(of:))
            let geometryMatches = appliedFrame.map {
                abs($0.minX - destination.x) + abs($0.minY - destination.y) <= 8
            } ?? false
            // A non-minimized Chrome window is constrained to keep a 40-point
            // handle on a display. Hidden means "at the verified parking
            // coordinate"; Pomo's tiny edge cover obscures that handle.
            if geometryMatches, visible ? isOnScreen : true { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw ManagedWindowError.accessibilityActionFailed(
            "Chrome did not \(visible ? "appear" : "disappear") after macOS accepted the window request."
        )
    }

    /// A failed or cancelled launch must not leave an invisible live Chrome
    /// window behind for the next button press to orphan. Close only windows
    /// created after this launch's baseline. If AX never attached, restore the
    /// surface rather than risk stranding a user's Chrome window transparent.
    private static func cleanupUnadoptedCompanionWindows(
        previousWindowIDs: Set<UInt32>,
        rememberedCandidates: [ChromeWindowRecord] = []
    ) {
        let liveCandidates = chromeWindowRecords(allWindows()).filter { live in
            rememberedCandidates.contains(where: {
                $0.id == live.id && $0.pid == live.pid
            })
        }
        let candidates = deduplicatedChromeWindowRecords(
            (liveCandidates + rememberedCandidates)
                .filter { !previousWindowIDs.contains($0.id) }
        )
        for candidate in candidates {
            if let target = try? managedTarget(for: candidate) {
                try? close(target)
            } else {
                try? setCompositorVisible(
                    true,
                    windowID: candidate.id,
                    processIdentifier: candidate.pid,
                    bundleIdentifier: candidate.bundleIdentifier,
                    presentationFrame: candidate.bounds
                )
            }
        }
    }

    /// Parks only the verified companion beyond the desktop's outer bottom-right
    /// edge. Chrome insists that a non-minimized window retain a 40-point grab
    /// area; Pomo covers that exact intersection while the window is parked.
    @discardableResult
    public static func park(_ target: ManagedWindowTarget) throws -> ManagedWindowTarget {
        guard accessibilityTrusted else {
            throw ManagedWindowError.accessibilityPermissionRequired
        }
        let parkingPosition = parkingOrigin(
            for: target.frame,
            screenFrames: NSScreen.screens.map {
                accessibilityFrame(fromAppKit: $0.frame)
            }
        )
        try withResolvedAccessibilityWindow(target) { window in
            var origin = parkingPosition
            guard let position = AXValueCreate(.cgPoint, &origin) else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Could not encode the browser parking position."
                )
            }
            let result = AXUIElementSetAttributeValue(
                window,
                kAXPositionAttribute as CFString,
                position
            )
            guard result == .success else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Chrome refused to hide the browser module (AX error \(result.rawValue))."
                )
            }
        }
        // Preserve the intended on-screen frame. A later setFrame call resolves
        // the same window by id and restores it to this presentation frame.
        return target
    }

    static func parkingOrigin(
        for frame: CGRect,
        screenFrames: [CGRect]
    ) -> CGPoint {
        let desktopRight = screenFrames.map(\.maxX).max() ?? frame.maxX
        let desktopBottom = screenFrames.map(\.maxY).max() ?? frame.maxY
        return CGPoint(
            x: desktopRight - parkingHandleSize,
            y: desktopBottom - parkingHandleSize
        )
    }

    /// Produces a parked launch frame with the requested final size. Chrome may
    /// clamp command-line coordinates, so launch still verifies and parks the
    /// exact window immediately after creation.
    public static func parkedAccessibilityFrame(for frame: CGRect) -> CGRect {
        CGRect(
            origin: parkingOrigin(
                for: frame,
                screenFrames: NSScreen.screens.map {
                    accessibilityFrame(fromAppKit: $0.frame)
                }
            ),
            size: frame.size
        )
    }

    /// AppKit frame covering Chrome's unavoidable parked-window intersection.
    /// This is intentionally only the 40-point handle, never the full display
    /// edge; a broad preparation strip reads as a broken black mask.
    public static func parkedCoverAppKitFrame() -> CGRect {
        let screenFrames = NSScreen.screens.map {
            accessibilityFrame(fromAppKit: $0.frame)
        }
        let screen = screenFrames.max { lhs, rhs in lhs.maxX < rhs.maxX }
            ?? CGRect(x: 0, y: 0, width: parkingHandleSize, height: parkingHandleSize)
        return appKitFrame(fromAccessibility: CGRect(
            x: screen.maxX - parkingHandleSize,
            y: screen.maxY - parkingHandleSize,
            width: parkingHandleSize,
            height: parkingHandleSize
        ))
    }

    /// Covers Chrome's command-line launch clamp at the outer bottom-right
    /// corner until the exact AX window can be moved under the in-place loader.
    public static func launchCoverAppKitFrame(for size: CGSize) -> CGRect {
        let screenFrames = NSScreen.screens.map {
            accessibilityFrame(fromAppKit: $0.frame)
        }
        let screen = screenFrames.max { lhs, rhs in lhs.maxX < rhs.maxX }
            ?? CGRect(origin: .zero, size: size)
        return appKitFrame(fromAccessibility: CGRect(
            x: screen.maxX - size.width,
            y: screen.maxY - size.height,
            width: size.width,
            height: size.height
        ))
    }

    /// Closes only the verified companion window through its AX close button.
    public static func close(_ target: ManagedWindowTarget) throws {
        guard accessibilityTrusted else {
            throw ManagedWindowError.accessibilityPermissionRequired
        }
        var logicalWindow: AXUIElement?
        try withResolvedAccessibilityWindow(target) { window in
            logicalWindow = window
            var value: CFTypeRef?
            let lookup = AXUIElementCopyAttributeValue(
                window,
                kAXCloseButtonAttribute as CFString,
                &value
            )
            guard lookup == .success,
                  let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID()
            else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Chrome did not expose a close control for the browser module."
                )
            }
            let closeButton = value as! AXUIElement
            let result = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
            guard result == .success else {
                throw ManagedWindowError.accessibilityActionFailed(
                    "Chrome refused to close the browser module (AX error \(result.rawValue))."
                )
            }
        }

        // Issue the logical close while Chrome can still process the control,
        // then suppress the exact CG surface immediately. Hiding before AXPress
        // made Chrome occasionally accept but ignore the close request.
        try? setCompositorVisible(
            false,
            windowID: target.windowID,
            processIdentifier: target.processIdentifier,
            bundleIdentifier: target.bundleIdentifier,
            presentationFrame: target.frame
        )

        // AXPress returns when Chrome accepts the close, not when its logical
        // window has disappeared. Track the verified AX object itself instead
        // of the CG id or on-screen list: both can change during an alpha
        // transition while the same Chrome window remains alive.
        guard let logicalWindow else {
            throw ManagedWindowError.accessibilityLookupFailed(
                "Pomo lost the verified Chrome window during close."
            )
        }
        let application = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.35)
        for _ in 0..<120 {
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(
                application,
                kAXWindowsAttribute as CFString,
                &value
            )
            if result == .invalidUIElement { return }
            if result == .success, let windows = value as? [AXUIElement] {
                let stillExists = windows.contains { candidate in
                    CFEqual(candidate, logicalWindow)
                }
                if !stillExists { return }
            }
            Thread.sleep(forTimeInterval: 0.025)
        }

        throw ManagedWindowError.accessibilityActionFailed(
            "Chrome accepted the close request, but the browser module is still visible."
        )
    }

    /// Converts an AppKit window frame (bottom-left origin) to the global AX/CG
    /// coordinate space (top-left origin).
    public static func accessibilityFrame(fromAppKit frame: CGRect) -> CGRect {
        let desktopTop = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        return CGRect(
            x: frame.minX,
            y: desktopTop - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// Converts a global AX/CG frame back into AppKit's bottom-left coordinate
    /// space for Pomo-owned presentation panels.
    public static func appKitFrame(fromAccessibility frame: CGRect) -> CGRect {
        let desktopTop = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        return CGRect(
            x: frame.minX,
            y: desktopTop - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// Computes the browser's AppKit frame from the live HUD frame. Keeping this
    /// pure makes the relative-positioning contract testable independently of
    /// Chrome's initial window position.
    public static func companionFrame(
        beside anchorFrame: CGRect,
        in visibleFrame: CGRect
    ) -> CGRect {
        let gap: CGFloat = 8
        let width = min(560, max(420, visibleFrame.width * 0.40))
        let height = min(500, max(400, (width * 9.0 / 16.0) + 104))

        let rightX = anchorFrame.maxX + gap
        let leftX = anchorFrame.minX - gap - width
        let x: CGFloat
        if rightX + width <= visibleFrame.maxX {
            x = rightX
        } else if leftX >= visibleFrame.minX {
            x = leftX
        } else {
            x = min(max(rightX, visibleFrame.minX), visibleFrame.maxX - width)
        }

        let preferredY = anchorFrame.maxY - height
        let y = min(max(preferredY, visibleFrame.minY), visibleFrame.maxY - height)
        return CGRect(
            x: x.rounded(),
            y: y.rounded(),
            width: width.rounded(),
            height: height.rounded()
        )
    }

    struct WindowRecord {
        let id: UInt32
        let pid: Int32
        let title: String
        let bounds: CGRect
        let layer: Int
    }

    struct ChromeWindowRecord: Equatable {
        let id: UInt32
        let pid: Int32
        let bundleIdentifier: String
        let applicationName: String
        let title: String
        let bounds: CGRect
        let layer: Int
    }

    static func deduplicatedChromeWindowRecords(
        _ records: [ChromeWindowRecord]
    ) -> [ChromeWindowRecord] {
        Array(Dictionary(
            records.map { ($0.id, $0) },
            uniquingKeysWith: { live, _ in live }
        ).values)
    }

    static func newCompanionCandidate(
        previousWindowIDs: Set<UInt32>,
        records: [ChromeWindowRecord]
    ) -> ChromeWindowRecord? {
        records
            .filter {
                !previousWindowIDs.contains($0.id)
                    && chromeBundleIDs.contains($0.bundleIdentifier)
                    && $0.layer == 0
                    && $0.bounds.width >= 240
                    && $0.bounds.height >= 120
            }
            .max {
                ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height)
            }
    }

    static func accessibilityResolutionTitle(
        currentCGTitle: String,
        lastVerifiedTitle: String
    ) -> String {
        let current = currentCGTitle.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return current.isEmpty ? lastVerifiedTitle : current
    }

    private static func onScreenWindows() -> [WindowRecord] {
        windowRecords(options: [.optionOnScreenOnly, .excludeDesktopElements])
    }

    private static func allWindows() -> [WindowRecord] {
        windowRecords(options: [.optionAll, .excludeDesktopElements])
    }

    private static func windowRecords(options: CGWindowListOption) -> [WindowRecord] {
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return raw.compactMap { info in
            guard let id = number(info[kCGWindowNumber as String]).map(UInt32.init),
                  let pid = number(info[kCGWindowOwnerPID as String]).map(Int32.init),
                  let layer = number(info[kCGWindowLayer as String]),
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary
            else { return nil }

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDictionary, &bounds) else { return nil }
            return WindowRecord(
                id: id,
                pid: pid,
                title: info[kCGWindowName as String] as? String ?? "",
                bounds: bounds,
                layer: layer
            )
        }
    }

    private static func chromeWindowRecords(_ records: [WindowRecord]) -> [ChromeWindowRecord] {
        records.compactMap { record in
            guard let application = NSRunningApplication(processIdentifier: record.pid),
                  let bundleID = application.bundleIdentifier,
                  chromeBundleIDs.contains(bundleID)
            else { return nil }
            return ChromeWindowRecord(
                id: record.id,
                pid: record.pid,
                bundleIdentifier: bundleID,
                applicationName: application.localizedName ?? "Google Chrome",
                title: record.title,
                bounds: record.bounds,
                layer: record.layer
            )
        }
    }

    private static func accessibilityDocumentURL(
        for record: ChromeWindowRecord
    ) -> URL? {
        guard let element = exactAccessibilityWindow(
            pid: record.pid,
            windowID: record.id
        ), let value = stringValue(element, attribute: kAXDocumentAttribute)
        else { return nil }
        return URL(string: value)
    }

    private static func pageIdentity(for url: URL) -> String {
        let host = (url.host ?? "")
            .lowercased()
            .replacingOccurrences(of: "www.", with: "")
            .replacingOccurrences(of: "m.", with: "")
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary(
            (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { first, _ in first }
        )
        if host == "youtu.be" {
            return "youtube:video:\(url.path.split(separator: "/").first ?? "")"
        }
        if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if let video = query["v"], !video.isEmpty {
                return "youtube:video:\(video)"
            }
            if let list = query["list"], !list.isEmpty {
                return "youtube:list:\(list)"
            }
        }
        return "\(host)\(url.path)"
    }

    private static func managedTarget(for record: ChromeWindowRecord) throws -> ManagedWindowTarget {
        let element = try resolveAccessibilityWindow(
            pid: record.pid,
            windowID: record.id,
            frame: record.bounds,
            title: record.title
        )
        let accessibilityTitle = stringValue(element, attribute: kAXTitleAttribute)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ManagedWindowTarget(
            windowID: record.id,
            processIdentifier: record.pid,
            bundleIdentifier: record.bundleIdentifier,
            applicationName: record.applicationName,
            title: accessibilityTitle?.isEmpty == false ? accessibilityTitle! : record.title,
            frame: record.bounds
        )
    }

    private static func number(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    private static func chromeUserDataDirectory(for bundleIdentifier: String) -> URL? {
        let channelDirectory: String
        switch bundleIdentifier {
        case "com.google.Chrome":
            channelDirectory = "Chrome"
        case "com.google.Chrome.beta":
            channelDirectory = "Chrome Beta"
        case "com.google.Chrome.dev":
            channelDirectory = "Chrome Dev"
        case "com.google.Chrome.canary":
            channelDirectory = "Chrome Canary"
        default:
            return nil
        }
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { return nil }
        return applicationSupport
            .appendingPathComponent("Google", isDirectory: true)
            .appendingPathComponent(channelDirectory, isDirectory: true)
    }

    static func chromeProfileCatalog(in userDataDirectory: URL) -> ChromeProfileCatalog {
        let localStateURL = userDataDirectory.appendingPathComponent("Local State")
        let root = (try? Data(contentsOf: localStateURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let profileRoot = root?["profile"] as? [String: Any]
        let infoCache = profileRoot?["info_cache"] as? [String: Any]
        let lastUsed = profileRoot?["last_used"] as? String

        var profiles: [ChromeProfile] = (infoCache ?? [:]).compactMap { directory, raw in
            guard let metadata = raw as? [String: Any] else { return nil }
            let rawName = (metadata["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = rawName?.isEmpty == false ? rawName! : directory
            let rawAccount = (metadata["user_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let accountLabel = rawAccount?.isEmpty == false ? rawAccount : nil
            return ChromeProfile(
                directoryName: directory,
                displayName: displayName,
                accountLabel: accountLabel
            )
        }

        if profiles.isEmpty,
           let directories = try? FileManager.default.contentsOfDirectory(
               at: userDataDirectory,
               includingPropertiesForKeys: [.isDirectoryKey],
               options: [.skipsHiddenFiles]
           ) {
            profiles = directories.compactMap { url in
                let name = url.lastPathComponent
                guard name == "Default" || name.hasPrefix("Profile ") else { return nil }
                return ChromeProfile(directoryName: name, displayName: name, accountLabel: nil)
            }
        }

        profiles.sort {
            let lhsWasLastUsed = $0.directoryName == lastUsed
            let rhsWasLastUsed = $1.directoryName == lastUsed
            if lhsWasLastUsed != rhsWasLastUsed { return lhsWasLastUsed }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        let verifiedLastUsed = profiles.contains { $0.directoryName == lastUsed }
            ? lastUsed
            : nil
        return ChromeProfileCatalog(
            profiles: profiles,
            lastUsedDirectory: verifiedLastUsed
        )
    }

    static func chromeLaunchArguments(
        presentationURL: URL,
        profileDirectory: String?,
        initialAccessibilityFrame: CGRect? = nil
    ) -> [String] {
        let size = initialAccessibilityFrame?.size ?? CGSize(width: 560, height: 419)
        var arguments = [
            "--app=\(presentationURL.absoluteString)",
            "--new-window",
            "--window-size=\(Int(size.width.rounded())),\(Int(size.height.rounded()))",
        ]
        if let initialAccessibilityFrame {
            arguments.append(
                "--window-position=\(Int(initialAccessibilityFrame.minX.rounded())),\(Int(initialAccessibilityFrame.minY.rounded()))"
            )
        }
        if let profileDirectory, !profileDirectory.isEmpty {
            arguments.insert("--profile-directory=\(profileDirectory)", at: 0)
        }
        return arguments
    }

    private static func exactAccessibilityWindow(
        pid: Int32,
        windowID: UInt32
    ) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXWindowsAttribute as CFString,
            &value
        ) == .success,
        let windows = value as? [AXUIElement]
        else { return nil }

        return windows.first { window in
            var candidate: CGWindowID = 0
            return pomoAXWindowID(window, &candidate) == .success
                && candidate == windowID
        }
    }

    private static func resolveAccessibilityWindow(
        pid: Int32,
        windowID: UInt32,
        frame: CGRect,
        title: String
    ) throws -> AXUIElement {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 1.0)

        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            application,
            kAXWindowsAttribute as CFString,
            &value
        )
        guard result == .success, let windows = value as? [AXUIElement], !windows.isEmpty else {
            throw ManagedWindowError.accessibilityLookupFailed(
                "Pomo could not inspect Chrome's windows (AX error \(result.rawValue))."
            )
        }

        if let exact = windows.first(where: { window in
            var candidate: CGWindowID = 0
            return pomoAXWindowID(window, &candidate) == .success
                && candidate == windowID
        }) {
            return exact
        }

        // AXWindowNumber is advisory in Chrome. Some builds expose an internal
        // Aura id here rather than the Core Graphics window number, and the
        // value can appear only after an app-mode page finishes loading. Use an
        // exact match when Chrome provides one, but never interpret a different
        // value as proof that the verified CG window changed identity.
        let identifiedWindows = windows.map { window -> (AXUIElement, UInt32?) in
            guard let number = integerValue(window, attribute: "AXWindowNumber"),
                  number >= 0,
                  number <= Int(UInt32.max)
            else { return (window, nil) }
            return (window, UInt32(number))
        }
        if let exact = identifiedWindows.first(where: { $0.1 == windowID }) {
            return exact.0
        }

        let expectedTitle = normalizedWindowTitle(title)
        if expectedTitle.count >= 6 {
            let titleMatches = windows.filter { window in
                guard let candidateTitle = stringValue(
                    window,
                    attribute: kAXTitleAttribute
                ) else { return false }
                let candidate = normalizedWindowTitle(candidateTitle)
                return candidate == expectedTitle
                    || candidate.contains(expectedTitle)
                    || expectedTitle.contains(candidate)
            }
            if titleMatches.count == 1 {
                return titleMatches[0]
            }
        }

        // The exact CG id and pid have already selected a live window in
        // `refresh`. Map that record into AX only when its geometry has one
        // unambiguous candidate; overlapping or near-tied Chrome windows still
        // fail closed rather than letting Pomo touch an ordinary browser.
        let ranked = windows.compactMap { window -> (AXUIElement, CGFloat)? in
            guard let candidate = accessibilityFrame(of: window) else { return nil }
            let distance = abs(candidate.minX - frame.minX)
                + abs(candidate.minY - frame.minY)
                + abs(candidate.width - frame.width)
                + abs(candidate.height - frame.height)
            return (window, distance)
        }.sorted { $0.1 < $1.1 }

        guard let best = ranked.first,
              best.1 <= 24,
              ranked.dropFirst().first.map({ $0.1 - best.1 > 8 }) ?? true
        else {
            throw ManagedWindowError.windowIdentityChanged
        }
        return best.0
    }

    private static func normalizedWindowTitle(_ raw: String) -> String {
        raw
            .replacingOccurrences(
                of: #"^\(\d+\)\s*"#,
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(of: "🔊", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func accessibilityFrame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    @discardableResult
    private static func toggleZoom(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            window,
            kAXZoomButtonAttribute as CFString,
            &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }

        let result = AXUIElementPerformAction(
            value as! AXUIElement,
            kAXPressAction as CFString
        )
        return result == .success
    }

    private static func zoomedState(_ window: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            window,
            kAXZoomButtonAttribute as CFString,
            &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }

        var state: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            value as! AXUIElement,
            kAXValueAttribute as CFString,
            &state
        ) == .success,
        let state
        else { return nil }
        if let number = state as? NSNumber { return number.boolValue }
        return nil
    }

    private static func stringValue(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func integerValue(_ element: AXUIElement, attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }
}

/// Frames for Pomo's minimal trim around a normal YouTube page. Only Chrome's
/// native app-mode title strip is covered; YouTube's own header, player, title,
/// channel, and controls remain visible and interactive in the real window.
public struct ManagedWindowMaskLayout: Equatable, Sendable {
    public let topMaskFrame: CGRect
    public let bottomMaskFrame: CGRect
    public let visibleContentFrame: CGRect

    public init(
        browserFrame: CGRect,
        topChromeHeight: CGFloat = 30
    ) {
        let topHeight = min(max(0, topChromeHeight), browserFrame.height)
        bottomMaskFrame = CGRect(
            x: browserFrame.minX,
            y: browserFrame.minY,
            width: browserFrame.width,
            height: 0
        )
        visibleContentFrame = CGRect(
            x: browserFrame.minX,
            y: browserFrame.minY,
            width: browserFrame.width,
            height: browserFrame.height - topHeight
        )
        topMaskFrame = CGRect(
            x: browserFrame.minX,
            y: visibleContentFrame.maxY,
            width: browserFrame.width,
            height: topHeight
        )
    }
}

/// Owns the preparation cover and minimal final trim around the verified Chrome
/// companion. Floating panels are shown only while Pomo or the exact companion
/// is frontmost; ordinary Chrome windows never inherit the presentation mask.
@MainActor
public final class ManagedWindowMaskController: NSObject {
    private let topMask = ManagedWindowMaskPanel()
    private let bottomMask = ManagedWindowMaskPanel()
    private let preparationCover = ManagedWindowMaskPanel(ignoresMouseEvents: true)
    private let loadingCover = ManagedWindowLoadingPanel()
    private var requestedFrame: CGRect?
    private var loadingFrame: CGRect?
    private var targetWindowID: UInt32?
    private var targetProcessIdentifier: Int32?
    private var isPreparing = false
    private var isLoading = false

    public override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(frontmostApplicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Covers the only area macOS allows a non-minimized parked Chrome window
    /// to retain on-screen. Call before launch so startup never exposes native
    /// Chrome UI while Pomo is still discovering the exact companion window.
    public func beginPreparation(for browserSize: CGSize) {
        isPreparing = true
        requestedFrame = nil
        targetWindowID = nil
        targetProcessIdentifier = nil
        topMask.orderOut(nil)
        bottomMask.orderOut(nil)
        configure(
            preparationCover,
            frame: ManagedWindowController.launchCoverAppKitFrame(
                for: browserSize
            )
        )
        preparationCover.orderFrontRegardless()
    }

    /// Keeps a verified parked companion fully obscured without minimizing it.
    public func coverParkedWindow(
        above targetWindowID: UInt32,
        processIdentifier: Int32
    ) {
        isPreparing = true
        requestedFrame = nil
        self.targetWindowID = targetWindowID
        targetProcessIdentifier = processIdentifier
        topMask.orderOut(nil)
        bottomMask.orderOut(nil)
        configure(
            preparationCover,
            frame: ManagedWindowController.parkedCoverAppKitFrame()
        )
        preparationCover.orderFrontRegardless()
    }

    /// Removes any in-place loading surface after the exact Chrome window has
    /// reached its parking coordinate. The tiny edge cover remains active, so
    /// Hide has no Dock animation and no visible Chrome remnant.
    public func completeParking() {
        isLoading = false
        loadingFrame = nil
        loadingCover.hideAnimated()
    }

    /// Holds a quiet Pomo shimmer over the companion while the real page loads
    /// at its final size and position.
    public func beginLoading(
        at browserFrame: CGRect,
        above targetWindowID: UInt32,
        processIdentifier: Int32
    ) {
        isLoading = true
        loadingFrame = browserFrame
        self.targetWindowID = targetWindowID
        targetProcessIdentifier = processIdentifier
        loadingCover.setFrame(browserFrame.integral, display: false)
        loadingCover.show()
    }

    /// Covers a visible companion before close begins. The shimmer stays until
    /// Chrome confirms that exact window has left the visible window list.
    public func beginUnloading(
        at browserFrame: CGRect,
        above targetWindowID: UInt32,
        processIdentifier: Int32
    ) {
        beginLoading(
            at: browserFrame,
            above: targetWindowID,
            processIdentifier: processIdentifier
        )
    }

    /// The real window is now stable behind the in-place loading cover, so the
    /// outer-edge preparation strip is no longer needed.
    public func finishInPlacePreparation() {
        isPreparing = false
        preparationCover.orderOut(nil)
    }

    /// Records the verified companion identity for the reveal. Chrome keeps its
    /// honest native title bar in steady state; Pomo no longer pastes a dark
    /// strip over the window frame.
    public func prepareReveal(
        around _: CGRect,
        above targetWindowID: UInt32,
        processIdentifier: Int32
    ) {
        requestedFrame = nil
        self.targetWindowID = targetWindowID
        targetProcessIdentifier = processIdentifier
        topMask.orderOut(nil)
        bottomMask.orderOut(nil)
        updateOrderForFrontmostApplication()
    }

    public func completeReveal() {
        isPreparing = false
        preparationCover.orderOut(nil)
        // Establish the final trim while the opaque loading surface is still
        // present, then fade only that surface. Calling the normal ordering
        // update after clearing `isLoading` would order it out immediately and
        // turn the intended dissolve into a hard cut.
        updateOrderForFrontmostApplication()
        isLoading = false
        loadingFrame = nil
        loadingCover.hideAnimated()
    }

    public func present(
        around browserFrame: CGRect,
        above targetWindowID: UInt32,
        processIdentifier: Int32
    ) {
        prepareReveal(
            around: browserFrame,
            above: targetWindowID,
            processIdentifier: processIdentifier
        )
        completeReveal()
    }

    public func hide() {
        isPreparing = false
        isLoading = false
        requestedFrame = nil
        loadingFrame = nil
        targetWindowID = nil
        targetProcessIdentifier = nil
        orderOutPanels()
    }

    @objc private func frontmostApplicationChanged(_ notification: Notification) {
        updateOrderForFrontmostApplication()
    }

    private func updateOrderForFrontmostApplication() {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            orderOutPanels()
            return
        }

        let isPomoFrontmost = frontmost.bundleIdentifier == Bundle.main.bundleIdentifier
        let isTargetFrontmost = targetProcessIdentifier.map {
            frontmost.processIdentifier == $0
        } ?? false
        let isExactTargetFrontmost = isTargetFrontmost && targetWindowIsFrontmost()

        if isPreparing,
           targetProcessIdentifier == nil || isPomoFrontmost || isExactTargetFrontmost {
            preparationCover.orderFrontRegardless()
        } else if !isPreparing || (!isPomoFrontmost && !isExactTargetFrontmost) {
            preparationCover.orderOut(nil)
        }

        // Chrome briefly swaps provisional app-mode windows while the profile
        // and page attach. During that handoff the process is still the right
        // one even though the exact target can momentarily lose first position
        // in the CG window list. Keep the opaque loading surface continuous for
        // the target process; exact-window verification remains mandatory for
        // every mutation and for the steady-state trim below.
        if isLoading,
           loadingFrame != nil,
           targetProcessIdentifier == nil || isPomoFrontmost || isTargetFrontmost {
            loadingCover.show()
        } else if !isLoading || (!isPomoFrontmost && !isTargetFrontmost) {
            loadingCover.orderOut(nil)
        }

        guard let requestedFrame else {
            topMask.orderOut(nil)
            bottomMask.orderOut(nil)
            return
        }
        guard isPomoFrontmost || isExactTargetFrontmost else {
            topMask.orderOut(nil)
            bottomMask.orderOut(nil)
            return
        }
        guard targetWindowID != nil, targetProcessIdentifier != nil else {
            topMask.orderOut(nil)
            bottomMask.orderOut(nil)
            return
        }

        let layout = ManagedWindowMaskLayout(browserFrame: requestedFrame)
        configure(topMask, frame: layout.topMaskFrame)
        configure(bottomMask, frame: layout.bottomMaskFrame)

        if layout.bottomMaskFrame.height >= 1 {
            bottomMask.orderFrontRegardless()
        } else {
            bottomMask.orderOut(nil)
        }
        if layout.topMaskFrame.height >= 1 {
            topMask.orderFrontRegardless()
        } else {
            topMask.orderOut(nil)
        }
    }

    private func orderOutPanels() {
        topMask.orderOut(nil)
        bottomMask.orderOut(nil)
        preparationCover.orderOut(nil)
        loadingCover.orderOut(nil)
    }

    private func configure(_ panel: NSPanel, frame: CGRect) {
        panel.setFrame(frame.integral, display: false)
    }

    private func targetWindowIsFrontmost() -> Bool {
        guard let targetWindowID, let targetProcessIdentifier,
              let raw = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
              ) as? [[String: Any]]
        else { return false }

        for info in raw {
            guard let pid = info[kCGWindowOwnerPID as String] as? NSNumber,
                  pid.int32Value == targetProcessIdentifier,
                  let layer = info[kCGWindowLayer as String] as? NSNumber,
                  layer.intValue == 0,
                  let number = info[kCGWindowNumber as String] as? NSNumber
            else { continue }
            return number.uint32Value == targetWindowID
        }
        return false
    }
}

@MainActor
private final class ManagedWindowMaskPanel: NSPanel {
    init(ignoresMouseEvents: Bool = false) {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backgroundColor = NSColor(srgbRed: 0.055, green: 0.055, blue: 0.055, alpha: 1)
        level = .floating
        isOpaque = true
        hasShadow = false
        self.ignoresMouseEvents = ignoresMouseEvents
        isMovable = false
        animationBehavior = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ManagedWindowLoadingPanel: NSPanel {
    private let shimmerView = ManagedWindowShimmerView()

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        ignoresMouseEvents = false
        isMovable = false
        animationBehavior = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle]
        level = .floating
        contentView = shimmerView
    }

    func show() {
        // Workspace activation notifications can ask us to reaffirm ordering
        // several times during Chrome startup. Do not restart the shimmer or
        // reset its opacity on every notification: that produces a perceptible
        // flash just before reveal.
        if !isVisible {
            alphaValue = 1
            shimmerView.startShimmer()
        }
        orderFrontRegardless()
    }

    func hideAnimated() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.shimmerView.stopShimmer()
                self.orderOut(nil)
                self.alphaValue = 1
            }
        }
    }

    override func orderOut(_ sender: Any?) {
        shimmerView.stopShimmer()
        super.orderOut(sender)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ManagedWindowShimmerView: NSView {
    private let surfaceLayer = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private let shimmerMask = CALayer()
    private var skeletonLayers: [CALayer] = []
    private var maskLayers: [CALayer] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = surfaceLayer
        surfaceLayer.backgroundColor = NSColor(
            srgbRed: 0.055,
            green: 0.055,
            blue: 0.055,
            alpha: 1
        ).cgColor
        surfaceLayer.cornerRadius = 12
        surfaceLayer.cornerCurve = .continuous
        surfaceLayer.masksToBounds = true
        surfaceLayer.borderWidth = 0.5
        surfaceLayer.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor

        for _ in 0..<5 {
            let skeleton = CALayer()
            skeleton.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
            surfaceLayer.addSublayer(skeleton)
            skeletonLayers.append(skeleton)

            let mask = CALayer()
            mask.backgroundColor = NSColor.white.cgColor
            shimmerMask.addSublayer(mask)
            maskLayers.append(mask)
        }

        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.white.withAlphaComponent(0.14).cgColor,
            NSColor.clear.cgColor,
        ]
        shimmerLayer.locations = [0, 0.5, 1]
        shimmerLayer.startPoint = CGPoint(x: -0.4, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.mask = shimmerMask
        surfaceLayer.addSublayer(shimmerLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        surfaceLayer.frame = bounds
        let width = bounds.width
        let height = bounds.height
        let inset: CGFloat = 36
        let mediaHeight = min(238, max(150, height * 0.54))
        let mediaFrame = CGRect(
            x: inset,
            y: max(112, height - 56 - mediaHeight),
            width: max(1, width - inset * 2),
            height: mediaHeight
        )
        let titleY = max(72, mediaFrame.minY - 30)
        let frames = [
            CGRect(x: inset, y: height - 32, width: 92, height: 10),
            mediaFrame,
            CGRect(x: inset, y: titleY, width: max(120, width * 0.58), height: 13),
            CGRect(x: inset, y: titleY - 22, width: max(90, width * 0.32), height: 9),
            CGRect(x: inset, y: max(24, titleY - 64), width: 28, height: 28),
        ]
        let radii: [CGFloat] = [5, 8, 6.5, 4.5, 14]

        shimmerMask.frame = bounds
        shimmerLayer.frame = bounds
        for index in frames.indices {
            skeletonLayers[index].frame = frames[index]
            skeletonLayers[index].cornerRadius = radii[index]
            maskLayers[index].frame = frames[index]
            maskLayers[index].cornerRadius = radii[index]
        }
        CATransaction.commit()
    }

    func startShimmer() {
        guard shimmerLayer.animation(forKey: "pomo-shimmer") == nil else { return }
        let start = CABasicAnimation(keyPath: "startPoint")
        start.fromValue = CGPoint(x: -0.4, y: 0.5)
        start.toValue = CGPoint(x: 1, y: 0.5)
        let end = CABasicAnimation(keyPath: "endPoint")
        end.fromValue = CGPoint(x: 0, y: 0.5)
        end.toValue = CGPoint(x: 1.4, y: 0.5)
        let group = CAAnimationGroup()
        group.animations = [start, end]
        group.duration = 1.35
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shimmerLayer.add(group, forKey: "pomo-shimmer")
    }

    func stopShimmer() {
        shimmerLayer.removeAnimation(forKey: "pomo-shimmer")
    }
}
