import Foundation

public enum TurtleSleepPolicy {
    public static func isAsleep(
        isWorking: Bool, manuallyInNest: Bool, idleSeconds: TimeInterval, idleThreshold: TimeInterval
    ) -> Bool {
        !isWorking && (manuallyInNest || idleSeconds > idleThreshold)
    }
}

public enum TurtleNestPresentation: Equatable, Sendable {
    case egg
    case workingAtHome
    case sleeping
    case resting

    public static func resolve(tucked: Bool, isWorking: Bool, isAsleep: Bool) -> Self {
        if tucked { return .egg }
        if isWorking { return .workingAtHome }
        return isAsleep ? .sleeping : .resting
    }
}

/// Display-only snapshot of a turtle written to `live-state.json` for the Screen Saver and Lock Screen HUD.
/// Never includes tokens, cookies, credentials, or raw account secrets.
public struct LiveTurtleSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var providerID: String
    public var title: String
    public var windowName: String
    public var remainingPercent: Double?
    public var resetsAt: Date?
    public var stale: Bool
    public var tucked: Bool
    public var unconfigured: Bool
    public var shellRed: Double
    public var shellGreen: Double
    public var shellBlue: Double
    public var workLevel: Int
    public var workIntensity: Double
    public var workLabel: String
    public var asleep: Bool
    public var workingAtHome: Bool?
    public var activeTask: String?
    public var modelSlices: [ModelQuotaSlice]?

    public init(
        id: String,
        providerID: String,
        title: String,
        windowName: String,
        remainingPercent: Double?,
        resetsAt: Date?,
        stale: Bool,
        tucked: Bool,
        unconfigured: Bool,
        shellRed: Double,
        shellGreen: Double,
        shellBlue: Double,
        workLevel: Int,
        workIntensity: Double,
        workLabel: String,
        asleep: Bool,
        workingAtHome: Bool? = nil,
        activeTask: String? = nil,
        modelSlices: [ModelQuotaSlice]? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.title = title
        self.windowName = windowName
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.stale = stale
        self.tucked = tucked
        self.unconfigured = unconfigured
        self.shellRed = shellRed
        self.shellGreen = shellGreen
        self.shellBlue = shellBlue
        self.workLevel = workLevel
        self.workIntensity = workIntensity
        self.workLabel = workLabel
        self.asleep = asleep
        self.workingAtHome = workingAtHome
        self.activeTask = activeTask
        self.modelSlices = modelSlices
    }
}

public struct LiveSkySnapshot: Codable, Equatable, Sendable {
    public var weather: String
    public var temperature: Double?
    public var place: String
    public var isDay: Bool
    public var known: Bool

    public init(weather: String = "partly", temperature: Double? = nil, place: String = "", isDay: Bool = true, known: Bool = false) {
        self.weather = weather
        self.temperature = temperature
        self.place = place
        self.isDay = isDay
        self.known = known
    }
}

public struct LiveStateSnapshot: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var uiLanguage: String
    public var isEnglish: Bool
    public var turtles: [LiveTurtleSnapshot]
    public var sky: LiveSkySnapshot

    public init(
        updatedAt: Date,
        uiLanguage: String,
        isEnglish: Bool,
        turtles: [LiveTurtleSnapshot],
        sky: LiveSkySnapshot
    ) {
        self.updatedAt = updatedAt
        self.uiLanguage = uiLanguage
        self.isEnglish = isEnglish
        self.turtles = turtles
        self.sky = sky
    }

    public static func encodeJSON(_ snapshot: LiveStateSnapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(snapshot)
    }

    public static func decodeJSON(_ data: Data) -> LiveStateSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(LiveStateSnapshot.self, from: data)
    }
}

public enum WallpaperSafety {
    public static func isDynamicOrProtected(url: URL?, isDirectory: Bool, imageFrameCount: Int?) -> Bool {
        guard let url else { return true }
        if isDirectory { return true }
        let ext = url.pathExtension.lowercased()
        if ["mov", "mp4", "m4v", "saver"].contains(ext) { return true }
        if (imageFrameCount ?? 1) > 1 { return true }
        let path = url.path
        if path.contains("/System/Library/Desktop Pictures")
            || path.contains("/Library/Application Support/com.apple.idleassetsd") {
            return true
        }
        return false
    }
}
