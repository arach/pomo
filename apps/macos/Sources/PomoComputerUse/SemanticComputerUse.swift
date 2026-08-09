@preconcurrency import ApplicationServices
import Foundation
import PomoWindowing

public struct ComputerActionReceipt: Equatable, Sendable {
    public let action: String
    public let matchedLabel: String
    public let role: String
    public let windowID: UInt32
    public let performed: Bool

    public init(action: String, matchedLabel: String, role: String, windowID: UInt32, performed: Bool) {
        self.action = action
        self.matchedLabel = matchedLabel
        self.role = role
        self.windowID = windowID
        self.performed = performed
    }
}

public struct BrowserPlaybackReadiness: Equatable, Sendable {
    public let pageMatchesExpectedURL: Bool
    public let playerFound: Bool
    public let isPlaying: Bool
    public let canStartPlayback: Bool
    public let isAdvertisementPlaying: Bool

    public var readyToReveal: Bool {
        pageMatchesExpectedURL && playerFound && !isAdvertisementPlaying
    }

    /// YouTube can render and start media before its Pause control appears in
    /// the accessibility tree. No exposed Play control is the best available
    /// positive signal during that short interval.
    public var likelyPlaying: Bool {
        isPlaying || (readyToReveal && !canStartPlayback)
    }

    public init(
        pageMatchesExpectedURL: Bool,
        playerFound: Bool,
        isPlaying: Bool,
        canStartPlayback: Bool,
        isAdvertisementPlaying: Bool
    ) {
        self.pageMatchesExpectedURL = pageMatchesExpectedURL
        self.playerFound = playerFound
        self.isPlaying = isPlaying
        self.canStartPlayback = canStartPlayback
        self.isAdvertisementPlaying = isAdvertisementPlaying
    }
}

public enum SemanticComputerUseError: LocalizedError {
    case controlNotFound([String])
    case actionUnavailable(String)
    case actionFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .controlNotFound(let labels):
            return "The connected page did not expose a \(labels.joined(separator: "/")) control."
        case .actionUnavailable(let label):
            return "The \(label) control is visible but does not support a press action."
        case .actionFailed(let label, let code):
            return "Chrome rejected the \(label) action (AX error \(code))."
        }
    }
}

/// The small semantic-driving substrate Pomo needs from Action. It only receives
/// a window target that the windowing layer has already pinned and verified;
/// it never discovers an arbitrary app or emits global keyboard/mouse input.
public enum SemanticComputerUse {
    /// Verifies that the connected Chrome window has reached the expected page
    /// and that the real YouTube player surface exists. Playback controls are a
    /// secondary state signal, not the reveal gate: video frames commonly begin
    /// before YouTube publishes its Pause control to accessibility.
    public static func playbackReadiness(
        in target: ManagedWindowTarget,
        expectedURL: URL
    ) throws -> BrowserPlaybackReadiness {
        try ManagedWindowController.withResolvedAccessibilityWindow(target) { window in
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var index = 0
            var visited = 0
            var pageMatchesExpectedURL = false
            var player: AXUIElement?
            let discoveryDeadline = Date().addingTimeInterval(0.55)

            while index < queue.count, visited < 1_000, Date() < discoveryDeadline {
                let (element, depth) = queue[index]
                index += 1
                visited += 1

                if let rawURL = urlStringValue(element),
                   pageURL(rawURL, matches: expectedURL) {
                    pageMatchesExpectedURL = true
                }
                if player == nil,
                   candidateLabels(element).contains(where: {
                       normalize($0).contains("youtube video player")
                   }) {
                    player = element
                }

                if depth < 24, (!pageMatchesExpectedURL || player == nil) {
                    queue.append(contentsOf: children(of: element).map { ($0, depth + 1) })
                }
                if pageMatchesExpectedURL, player != nil { break }
            }

            guard let player else {
                return BrowserPlaybackReadiness(
                    pageMatchesExpectedURL: pageMatchesExpectedURL,
                    playerFound: false,
                    isPlaying: false,
                    canStartPlayback: false,
                    isAdvertisementPlaying: false
                )
            }

            var playerQueue: [(AXUIElement, Int)] = [(player, 0)]
            var playerIndex = 0
            var playerVisited = 0
            var isPlaying = false
            var canStartPlayback = false
            var isAdvertisementPlaying = false
            let controlsDeadline = Date().addingTimeInterval(0.35)

            while playerIndex < playerQueue.count,
                  playerVisited < 350,
                  Date() < controlsDeadline {
                let (element, depth) = playerQueue[playerIndex]
                playerIndex += 1
                playerVisited += 1
                let labels = candidateLabels(element).map(normalize)
                if labels.contains(where: { $0 == "pause" || $0.hasPrefix("pause (") }) {
                    isPlaying = true
                }
                if labels.contains(where: { $0 == "play" || $0.hasPrefix("play (") }) {
                    canStartPlayback = true
                }
                if labels.contains(where: {
                    $0 == "sponsored" || $0 == "ad" || $0.contains("advertisement")
                }) {
                    isAdvertisementPlaying = true
                }
                if depth < 16 {
                    playerQueue.append(contentsOf: children(of: element).map { ($0, depth + 1) })
                }
            }

            return BrowserPlaybackReadiness(
                pageMatchesExpectedURL: pageMatchesExpectedURL,
                playerFound: true,
                isPlaying: isPlaying,
                canStartPlayback: canStartPlayback,
                isAdvertisementPlaying: isAdvertisementPlaying
            )
        }
    }

    public static func pressFirstControl(
        in target: ManagedWindowTarget,
        matching labels: [String],
        actionName: String
    ) throws -> ComputerActionReceipt {
        try ManagedWindowController.withResolvedAccessibilityWindow(target) { window in
            guard let candidate = bestPressCandidate(in: window, labels: labels) else {
                throw SemanticComputerUseError.controlNotFound(labels)
            }
            guard candidate.actions.contains(kAXPressAction as String) else {
                throw SemanticComputerUseError.actionUnavailable(candidate.label)
            }

            let result = AXUIElementPerformAction(candidate.element, kAXPressAction as CFString)
            guard result == .success else {
                throw SemanticComputerUseError.actionFailed(candidate.label, result.rawValue)
            }

            return ComputerActionReceipt(
                action: actionName,
                matchedLabel: candidate.label,
                role: candidate.role,
                windowID: target.windowID,
                performed: true
            )
        }
    }

    private struct PressCandidate {
        let element: AXUIElement
        let label: String
        let role: String
        let actions: [String]
        let score: Int
    }

    private static func bestPressCandidate(in root: AXUIElement, labels: [String]) -> PressCandidate? {
        let needles = labels.map(normalize).filter { !$0.isEmpty }
        guard !needles.isEmpty else { return nil }

        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var visited = 0
        var best: PressCandidate?
        let deadline = Date().addingTimeInterval(0.8)

        while index < queue.count, visited < 900, Date() < deadline {
            let (element, depth) = queue[index]
            index += 1
            visited += 1

            let role = stringValue(element, attribute: kAXRoleAttribute) ?? ""
            let actions = actionNames(element)
            let values = candidateLabels(element)

            for value in values {
                guard let labelScore = matchScore(value: value, needles: needles) else { continue }
                let roleScore = role == (kAXButtonRole as String) ? 30 : 0
                let actionScore = actions.contains(kAXPressAction as String) ? 25 : 0
                let depthPenalty = min(depth, 20)
                let candidate = PressCandidate(
                    element: element,
                    label: value,
                    role: role,
                    actions: actions,
                    score: labelScore + roleScore + actionScore - depthPenalty
                )
                if best == nil || candidate.score > best!.score {
                    best = candidate
                }
            }

            if depth < 24 {
                queue.append(contentsOf: children(of: element).map { ($0, depth + 1) })
            }
        }

        return best
    }

    static func matchScore(value: String, needles: [String]) -> Int? {
        let candidate = normalize(value)
        guard !candidate.isEmpty else { return nil }
        var best: Int?
        for needle in needles {
            let score: Int?
            if candidate == needle {
                score = 120
            } else if candidate.hasPrefix(needle + " ") || candidate.hasPrefix(needle + " (") {
                score = 108
            } else if candidate.contains(needle) {
                score = 82
            } else {
                score = nil
            }
            if let score, score > (best ?? Int.min) { best = score }
        }
        return best
    }

    static func pageURL(_ rawCandidate: String, matches expectedURL: URL) -> Bool {
        let candidateValue = rawCandidate.contains("://")
            ? rawCandidate
            : "https://\(rawCandidate)"
        guard let candidateURL = URL(string: candidateValue),
              let candidateHost = candidateURL.host?.lowercased(),
              let expectedHost = expectedURL.host?.lowercased()
        else { return false }

        let normalizedCandidateHost = candidateHost.hasPrefix("www.")
            ? String(candidateHost.dropFirst(4))
            : candidateHost
        let normalizedExpectedHost = expectedHost.hasPrefix("www.")
            ? String(expectedHost.dropFirst(4))
            : expectedHost
        guard normalizedCandidateHost == normalizedExpectedHost else { return false }

        let expectedQuery = URLComponents(url: expectedURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .reduce(into: [String: String]()) { result, item in
                if let value = item.value { result[item.name] = value }
            } ?? [:]
        let candidateQuery = URLComponents(url: candidateURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .reduce(into: [String: String]()) { result, item in
                if let value = item.value { result[item.name] = value }
            } ?? [:]

        if let expectedVideo = expectedQuery["v"] {
            return candidateQuery["v"] == expectedVideo
        }
        if let expectedPlaylist = expectedQuery["list"] {
            return candidateQuery["list"] == expectedPlaylist
        }
        return candidateURL.path == expectedURL.path
    }

    private static func normalize(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private static func candidateLabels(_ element: AXUIElement) -> [String] {
        [
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXHelpAttribute,
            kAXValueAttribute,
            kAXIdentifierAttribute,
        ].compactMap { stringValue(element, attribute: $0) }
    }

    private static func stringValue(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func urlStringValue(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXURLAttribute as CFString,
            &value
        ) == .success, let value else { return nil }
        if let string = value as? String { return string }
        if let url = value as? URL { return url.absoluteString }
        return nil
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else {
            return []
        }
        return value as? [AXUIElement] ?? []
    }

    private static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let names else {
            return []
        }
        return names as? [String] ?? []
    }
}
