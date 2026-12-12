import Foundation

/// What the Mac knows about one iPhone or iPad, for the Set Up Fast Touch checklist: from devicectl (paired with this
/// Mac, Developer Mode, the OS version) and from fast touch itself. Nil means not known yet.
public struct FastTouchFacts: Sendable, Equatable {
    public enum DeveloperMode: Sendable, Equatable { case on, off, unknown }

    public var family: DeviceFamily
    /// devicectl lists the device and says it is paired with this Mac. False: not listed, or listed as not paired.
    public var paired: Bool?
    public var developerMode: DeveloperMode
    /// "27.2.1": devicectl's, or the version the device app reports.
    public var osVersion: String?
    /// Fast touch is connected and answers.
    public var ready: Bool
    /// Fast touch's own status line ("Connecting to iPad", "This Mac can't see iPad..."), for the last step.
    public var status: String

    public init(family: DeviceFamily, paired: Bool? = nil, developerMode: DeveloperMode = .unknown, osVersion: String? = nil,
                ready: Bool = false, status: String = "") {
        self.family = family
        self.paired = paired
        self.developerMode = developerMode
        self.osVersion = osVersion
        self.ready = ready
        self.status = status
    }

    /// Overrides for testing the checklist without changing the device: "pair", "devmode", "os", "ready" (comma
    /// separated) each force that step to fail. From the Mac app's `DMFastTouchSetupTest` default.
    public func forcing(_ failures: String?) -> FastTouchFacts {
        guard let failures, !failures.isEmpty else { return self }
        var f = self
        let set = Set(failures.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        if set.contains("pair") { f.paired = false; f.developerMode = .unknown; f.ready = false }
        if set.contains("devmode") { f.developerMode = .off; f.ready = false }
        if set.contains("os") { f.osVersion = "26.4"; f.ready = false }
        if set.contains("ready") { f.ready = false; f.status = "Connecting to \(family.name)" }
        return f
    }
}

/// The Set Up Fast Touch checklist, worked out from `FastTouchFacts`: each step done, missing or not known yet, with
/// the fix to show the user and the sentence to give an agent. Shared by the Mac app's banner, sheet and Settings, and
/// by the agent tools' errors, so they always say the same thing.
public struct FastTouchSetup: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case paired, developerMode, osVersion, ready }
    public enum State: Sendable, Equatable { case done, missing, unknown }

    public struct Step: Sendable, Equatable, Identifiable {
        public var kind: Kind
        public var state: State
        /// Short, always shown: "Paired with this Mac".
        public var title: String
        /// What to do, shown while the step is not done.
        public var fix: String
        public var id: Kind { kind }
    }

    public static let minimumMajorVersion = 27
    public static let readmeURL = URL(string: "https://github.com/proSamik/mirror-howl#set-up-fast-touch-iphone-and-ipad")!

    public let facts: FastTouchFacts
    public let steps: [Step]

    public init(_ facts: FastTouchFacts) {
        self.facts = facts
        let device = facts.family.name
        let os = facts.family == .iphone ? "iOS" : "iPadOS"
        let ready = facts.ready

        let paired: State = ready || facts.paired == true ? .done : facts.paired == false ? .missing : .unknown
        let devMode: State = ready || facts.developerMode == .on ? .done
            : facts.developerMode == .off ? .missing : .unknown
        let major = facts.osVersion.flatMap { Int($0.split(separator: ".").first ?? "") }
        let osState: State = ready ? .done : major.map { $0 >= Self.minimumMajorVersion ? .done : .missing } ?? .unknown
        let osFix = "Update to \(os) \(Self.minimumMajorVersion) or later in Settings, General, Software Update."
            + (major.map { _ in " It has \(os) \(facts.osVersion ?? "")." } ?? "")

        let readyFix: String
        if facts.status.isEmpty || facts.status == "Not set up" {
            readyFix = "Click Retry once the steps above are done."
        } else {
            readyFix = facts.status
        }

        steps = [
            Step(kind: .paired, state: paired, title: "Paired with this Mac",
                 fix: "Connect it to this Mac with a cable once and tap Trust on the \(device)."),
            Step(kind: .developerMode, state: devMode, title: "Developer Mode on",
                 fix: "On the \(device): Settings, Privacy & Security, Developer Mode. Turn it on, restart, tap Turn On and enter the passcode. The switch appears only after the \(device) has been connected to a Mac once."),
            Step(kind: .osVersion, state: osState, title: "\(os) \(Self.minimumMajorVersion) or later", fix: osFix),
            Step(kind: .ready, state: ready ? .done : .missing, title: "Fast touch ready", fix: readyFix),
        ]
    }

    public var isReady: Bool { facts.ready }

    /// Steps that are known to be missing, the last (ready) step left out when an earlier one explains it.
    public var missing: [Step] {
        let before = steps.filter { $0.kind != .ready && $0.state == .missing }
        if !before.isEmpty { return before }
        return steps.filter { $0.state == .missing }
    }

    /// One line for the mirror window's banner.
    public var bannerText: String {
        guard let first = missing.first else { return "Fast touch is ready." }
        switch first.kind {
        case .paired: return "To control this \(facts.family.name), connect it to this Mac with a cable once, tap Trust, then turn on Developer Mode."
        case .developerMode: return "To control this \(facts.family.name), turn on Developer Mode on it."
        case .osVersion: return "To control this \(facts.family.name), update it to \(steps[2].title)."
        case .ready: return "Fast touch is connecting to this \(facts.family.name)."
        }
    }

    /// The error an agent gets from an input tool while fast touch isn't ready: each missing step and how to fix it.
    public var agentMessage: String {
        let device = facts.family.name
        let os = facts.family == .iphone ? "iOS" : "iPadOS"
        guard !facts.ready else { return "Fast touch is ready on \(device)." }
        var parts: [String] = []
        for step in missing {
            switch step.kind {
            case .paired:
                parts.append("This Mac isn't paired with the \(device). Connect the \(device) to this Mac with a cable once and tap Trust on it.")
                if steps[1].state == .unknown {
                    parts.append("Then turn on Developer Mode in Settings, Privacy & Security, Developer Mode, and restart the \(device).")
                }
            case .developerMode:
                parts.append("Developer Mode is off. Turn it on in Settings, Privacy & Security, Developer Mode, then restart the \(device) and tap Turn On.")
            case .osVersion:
                parts.append("The \(device) has \(os) \(facts.osVersion ?? "older than \(Self.minimumMajorVersion)"); fast touch needs \(os) \(Self.minimumMajorVersion) or later (Settings, General, Software Update).")
            case .ready:
                let status = facts.status.isEmpty || facts.status == "Not set up" ? "it is not connected yet" : facts.status
                parts.append("Fast touch isn't connected: \(status.hasSuffix(".") ? String(status.dropLast()) : status). Try again in a few seconds, or ask the user to click Retry in Settings, Control in the Mac app.")
            }
        }
        if parts.isEmpty { parts.append(facts.status.isEmpty ? "Fast touch isn't ready yet." : facts.status) }
        return "Control needs fast touch on \(device): " + parts.joined(separator: " ")
            + " Screenshots and get_ui_tree still work."
    }
}
