import Foundation

/// An installed app whose provisioning profile expires.
public struct SignedApp: Equatable, Sendable {
    public var bundleIdentifier: String
    public var name: String
    public var expiry: Date
    /// Harbor itself. If it expires nothing else can be refreshed, so it goes first.
    public var isHost: Bool

    public init(bundleIdentifier: String, name: String, expiry: Date, isHost: Bool = false) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.expiry = expiry
        self.isHost = isHost
    }
}

public struct RefreshPolicy: Equatable, Sendable {
    /// How long before expiry an app becomes due.
    public var leadTime: TimeInterval
    /// Reminders, as time before expiry. Harbor's own are scheduled by the
    /// app (`ExpiryReminder`), as notifications iOS delivers by itself.
    public var reminderOffsets: [TimeInterval]

    public init(leadTime: TimeInterval, reminderOffsets: [TimeInterval]) {
        self.leadTime = leadTime
        self.reminderOffsets = reminderOffsets
    }

    private static let hour: TimeInterval = 3600

    public static let standard = RefreshPolicy(
        leadTime: 48 * hour,
        reminderOffsets: [48 * hour, 24 * hour, 2 * hour]
    )
}

public struct RefreshPlan: Equatable, Sendable {
    /// Apps to refresh now, in the order to do it.
    public var due: [SignedApp]
    /// The subset of `due` that has already expired and will not launch.
    public var expired: [SignedApp]
    /// The earliest moment another app becomes due; `nil` when none will.
    /// This is what to ask iOS for as the next background run.
    public var nextCheck: Date?
}

/// Decides what to refresh and when. Pure: the same inputs give the same plan.
public struct RefreshPlanner: Sendable {
    public var policy: RefreshPolicy

    public init(policy: RefreshPolicy = .standard) {
        self.policy = policy
    }

    public func plan(apps: [SignedApp], now: Date) -> RefreshPlan {
        let dueThreshold = now.addingTimeInterval(policy.leadTime)

        let due = apps
            .filter { $0.expiry <= dueThreshold }
            .sorted { lhs, rhs in
                if lhs.isHost != rhs.isHost { return lhs.isHost }
                if lhs.expiry != rhs.expiry { return lhs.expiry < rhs.expiry }
                return lhs.bundleIdentifier < rhs.bundleIdentifier
            }

        let nextCheck = apps
            .filter { $0.expiry > dueThreshold }
            .map { $0.expiry.addingTimeInterval(-policy.leadTime) }
            .min()

        return RefreshPlan(due: due, expired: due.filter { $0.expiry <= now }, nextCheck: nextCheck)
    }
}
