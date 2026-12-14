//
//  CGMServerViewModel.swift
//  LoopDeviceSimulator
//
//  Created by Nathaniel Hamming on 2026-10-01.
//  Copyright © 2026 Tidepool Project. All rights reserved.
//

import Foundation
import CoreBluetooth
import BluetoothCommonKit
import ContinuousGlucoseMonitorServiceKit

/// Measurement cadences offered to the tester; the same setting the collector changes with
/// Set CGM Communication Interval, so the two pickers mirror each other (Fastest = 5 s). Time Offset only has
/// one-minute resolution, so 5 s readings share an offset. Off stops periodic readings and notifications.
enum MeasurementIntervalOption: TimeInterval, CaseIterable, Hashable, CustomStringConvertible {
    case off = 0
    case fiveSeconds = 5
    case oneMinute = 60
    case fiveMinutes = 300

    var description: String {
        switch self {
        case .off: return "Off"
        case .fiveSeconds: return "5 s"
        case .oneMinute: return "1 min"
        case .fiveMinutes: return "5 min"
        }
    }
}

/// Spans of unattended running a tester can add to the record database in one tap.
enum BackfillDurationOption: TimeInterval, CaseIterable, Hashable, CustomStringConvertible {
    case fifteenMinutes = 900
    case oneHour = 3600
    case threeHours = 10800
    case eightHours = 28800
    case oneDay = 86400

    /// The spans offered on the HUD, where a tap tops the database up to that much history.
    static let hudOptions: [BackfillDurationOption] = [.oneHour, .threeHours, .oneDay]

    var description: String {
        switch self {
        case .fifteenMinutes: return "15 min"
        case .oneHour: return "1 h"
        case .threeHours: return "3 h"
        case .eightHours: return "8 h"
        case .oneDay: return "24 h"
        }
    }
}

/// Records packed into one CGM Measurement notification during an RACP report. Eight of the largest
/// record (15 octets) stays under any ATT MTU a collector negotiates; Core Bluetooth truncates oversize notifications.
enum RecordsPerNotificationOption: Int, CaseIterable, Hashable, CustomStringConvertible {
    case one = 1
    case two = 2
    case four = 4
    case eight = 8

    var description: String { String(rawValue) }
}

/// One point of the HUD sparkline: a stored reading by Time Offset. NaN glucose (impaired sensor) is skipped by the chart.
struct CGMReadingPoint: Identifiable, Hashable {
    /// Position in the record store. Time Offset has one-minute resolution, so at the 5 s cadence a dozen
    /// readings share one offset and it cannot serve as the identity.
    let id: Int
    let timeOffset: Int
    /// Session start plus the Time Offset, in device time; the chart's x axis.
    let date: Date
    let glucose: Double
}

/// Warm-up after Start Session before readings begin (default 1 min, adjustable while in progress).
enum WarmupDurationOption: TimeInterval, CaseIterable, Hashable, CustomStringConvertible {
    case off = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case twoHours = 7200

    var description: String {
        switch self {
        case .off: return "Off"
        case .oneMinute: return "1 min"
        case .fiveMinutes: return "5 min"
        case .twoHours: return "2 h"
        }
    }
}

/// How often the sensor asks the collector for a calibration (CGMS §3.7.2.2 Next Calibration Time).
enum CalibrationScheduleOption: CaseIterable, Hashable, Codable, CustomStringConvertible {
    case never
    case oncePerSession
    case tenMinutes
    case daily
    case immediately

    var schedule: CGMCalibrationSchedule {
        switch self {
        case .never: return .never
        case .oncePerSession: return .oncePerSession
        case .tenMinutes: return .every(minutes: 10)
        case .daily: return .every(minutes: 1440)
        case .immediately: return .immediately
        }
    }

    init?(schedule: CGMCalibrationSchedule) {
        guard let option = Self.allCases.first(where: { $0.schedule == schedule }) else { return nil }
        self = option
    }

    var description: String {
        switch self {
        case .never: return "Never"
        case .oncePerSession: return "Once"
        case .tenMinutes: return "10 min"
        case .daily: return "24 h"
        case .immediately: return "Now"
        }
    }
}

/// What drives the simulated glucose values.
enum GlucoseSourceOption: Hashable, CustomStringConvertible {
    case sineWave
    case constant
    case scenario(name: String)

    var description: String {
        switch self {
        case .sineWave: return "Sine Wave"
        case .constant: return "Constant"
        case .scenario(let name): return name
        }
    }
}

/// One-shot corruption of the next CGMS payload; `none` once the sensor has used it.
enum IntegrityFaultOption: CaseIterable, Hashable, CustomStringConvertible {
    case none, omitCRC, corruptCRC, truncate

    init(fault: CGMIntegrityFault?) {
        switch fault {
        case nil: self = .none
        case .omitCRC: self = .omitCRC
        case .corruptCRC: self = .corruptCRC
        case .truncate: self = .truncate
        }
    }

    var fault: CGMIntegrityFault? {
        switch self {
        case .none: return nil
        case .omitCRC: return .omitCRC
        case .corruptCRC: return .corruptCRC
        case .truncate: return .truncate
        }
    }

    var description: String { fault?.description ?? "None" }
}

@Observable
class CGMServerViewModel {

    /// The tester's configuration, kept across relaunches: the sensor-side values a restart preserves plus the
    /// pickers. Pairing and the measurement database have their own stores.
    struct Settings: Codable, Equatable {
        /// `CGMGlucoseTrace` is not Codable; a bundled scenario is stored by name and looked up again.
        enum Trace: Codable, Equatable {
            case constant(mgdl: Double)
            case sineCurve(base: Double, amplitude: Double, period: TimeInterval)
            case scenario(name: String)

            init(_ trace: CGMGlucoseTrace) {
                switch trace {
                case .constant(let mgdl): self = .constant(mgdl: mgdl)
                case let .sineCurve(base, amplitude, period): self = .sineCurve(base: base, amplitude: amplitude, period: period)
                case .scenario(let scenario): self = .scenario(name: scenario.name)
                }
            }

            /// nil for a scenario no longer bundled; the caller keeps its default.
            var trace: CGMGlucoseTrace? {
                switch self {
                case .constant(let mgdl): return .constant(mgdl: mgdl)
                case let .sineCurve(base, amplitude, period): return .sineCurve(base: base, amplitude: amplitude, period: period)
                case .scenario(let name): return CGMScenarioLibrary.bundled.first { $0.name == name }.map(CGMGlucoseTrace.scenario)
                }
            }
        }

        /// `CGMAlertLevels` is not Codable; the six levels are stored by name.
        struct AlertLevels: Codable, Equatable {
            var patientHigh, patientLow, hypo, hyper, rateOfDecrease, rateOfIncrease: Double

            init(_ levels: CGMAlertLevels) {
                patientHigh = levels.patientHigh; patientLow = levels.patientLow
                hypo = levels.hypo; hyper = levels.hyper
                rateOfDecrease = levels.rateOfDecrease; rateOfIncrease = levels.rateOfIncrease
            }

            var levels: CGMAlertLevels {
                CGMAlertLevels(patientHigh: patientHigh, patientLow: patientLow, hypo: hypo, hyper: hyper, rateOfDecrease: rateOfDecrease, rateOfIncrease: rateOfIncrease)
            }
        }

        var requiresEncryption = false
        var measurementInterval = MeasurementIntervalOption.fiveMinutes.rawValue
        var recordsPerNotification = RecordsPerNotificationOption.eight.rawValue
        var backfillDuration = BackfillDurationOption.oneHour.rawValue
        var calibrationSchedule = CalibrationScheduleOption.oncePerSession
        var warmupDuration = WarmupDurationOption.oneMinute.rawValue
        var commandResponseOverride = CGMCommandResponseOverride.normal.rawValue
        var feature = CGMServerViewModel.defaultFeature
        var manualSensorStatus = CGMSensorStatusAnnunciation()
        var sessionRunTime = CGMSessionRunTime(hours: 240)
        var trace = Trace.scenario(name: CGMServerViewModel.defaultScenarioName)
        var recordCapacity = CGMRecordStore.defaultCapacity
        var alertLevels = AlertLevels(CGMAlertLevels())
        var sensorRangeLow: Double = 40
        var sensorRangeHigh: Double = 400
        var traceEffects = CGMTraceEffects.none
        var clockOffset: TimeInterval = 0

        static let defaults = Settings()
    }

    init() {
        restoreSettings()
    }

    @ObservationIgnored private var server: GATTServer?
    @ObservationIgnored private var sensor: MockCGMSensor?

    var numberOfSubscribedDevices: Int = 0
    /// Octets per ACS segment the sensor sends, sized to the collector's ATT MTU once it subscribes.
    var secureSegmentString = GATTServer.describeSecureSegment(GATTServer.defaultSecureSegmentSize)
    var procedureAlreadyInProgress = false {
        didSet { if oldValue != procedureAlreadyInProgress { stimulus("Procedure Already In Progress → \(procedureAlreadyInProgress ? "on" : "off")") } }
    }
    var outOfRangeSchedule = false {
        didSet { if oldValue != outOfRangeSchedule { stimulus("Out of Range Schedule → \(outOfRangeSchedule ? "on" : "off")") } }
    }
    /// Armed here, consumed by the sensor's next CGMS payload; the mirror drops back to `none` with it.
    var integrityFault: IntegrityFaultOption = .none {
        didSet {
            guard oldValue != integrityFault else { return }
            if integrityFault != .none { stimulus("Next Payload Fault armed: \(integrityFault)") }
            if let sensor {
                sensor.pendingIntegrityFault = integrityFault.fault
            } else {
                preservedIntegrityFault = integrityFault.fault   // armed while powered off: the next start carries it
            }
        }
    }
    var lastInjectedFaultString: String = "none"
    /// A glucose the tester wants sent as is, past the sensor range; the entry stays for the next use.
    var outOfRangeGlucoseEntry: String = "700"
    /// How far back the sent reading is dated, in minutes of session time; 0 sends it as current.
    var staleMinutesEntry: String = "0"
    var outOfRangeMessage: String? = nil

    /// Reset to Defaults puts power back to on without starting a server the root screen is not showing.
    @ObservationIgnored private var isResetting = false
    var isSensorPoweredOn = true {
        didSet {
            guard oldValue != isSensorPoweredOn, !isResetting else { return }
            stimulus("Power On Sensor → \(isSensorPoweredOn ? "on" : "off")")
            if isSensorPoweredOn {
                startServer()
            } else {
                stopServer()
            }
        }
    }

    /// Characteristic permissions are fixed at creation, so flipping this recreates the server. Off by default:
    /// a bond is not needed for testing, and ACS will provide the application-layer channel.
    var requiresEncryption = false {
        didSet {
            guard oldValue != requiresEncryption else { return }
            stimulus("Require Encrypted Link → \(requiresEncryption ? "on" : "off")")
            if server != nil { restart() }
            persistSettings()
        }
    }

    /// ACS gate: when on, the CGM characteristics are protected resources and the collector must complete
    /// the key exchange and use AC Data In / Out. Flips live on the sensor; survives a restart.
    var isAuthorizationControlEnabled = SecurityStateStore.shared.isAuthorizationControlEnabled(for: .cgmServer) {
        didSet {
            guard oldValue != isAuthorizationControlEnabled else { return }
            stimulus("Authorization Control → \(isAuthorizationControlEnabled ? "on" : "off")")
            // Kept across relaunches with the pairing, so the sensor comes back gated the way Loop last saw it.
            securityStore.setAuthorizationControlEnabled(isAuthorizationControlEnabled, for: .cgmServer)
            sensor?.isAuthorizationControlEnabled = isAuthorizationControlEnabled
        }
    }
    var isSecurityEstablished = false
    var oobRandomNumberString: String = ""

    /// The queue the running sensor sends through; nil while powered off. Faults are session stimuli, not settings.
    var faultQueue: FaultInjectingMessageQueue? = nil
    var faultMessage: String? = nil

    var measurementInterval: MeasurementIntervalOption = .fiveMinutes {
        didSet {
            guard oldValue != measurementInterval else { return }
            stimulus("Communication Interval → \(measurementInterval)")
            applyMeasurementInterval(to: sensor)
            persistSettings()
        }
    }

    /// Holds until the tester changes it; shown on the HUD while anything but Normal is selected.
    var commandResponseOverride: CGMCommandResponseOverride = .normal {
        didSet {
            guard oldValue != commandResponseOverride else { return }
            stimulus("Command Response → \(commandResponseOverride)")
            sensor?.commandResponseOverride = commandResponseOverride
            persistSettings()
        }
    }

    /// True while the sensor's state is being mirrored into these properties (delegate updates, stop), so the
    /// didSet handlers do not log a collector's write or a teardown reset as something the tester did.
    @ObservationIgnored private var isMirroring = false

    private func stimulus(_ detail: String) {
        guard !isMirroring else { return }
        SessionLog.shared.stimulus(detail)
    }

    // Record database (CGMS §3.6): what the collector can backfill through RACP.
    var storedRecordCount: Int = 0
    /// How far back stored history reaches: oldest record to now, plus the interval that record covers. What a
    /// HUD backfill tops up.
    var storedRecordSpan: TimeInterval = 0
    var recordCapacityEntry: String = String(CGMRecordStore.defaultCapacity)
    /// Applies at once; while powered off the next start picks it up.
    var recordsPerNotification: RecordsPerNotificationOption = .eight {
        didSet {
            guard oldValue != recordsPerNotification else { return }
            stimulus("Records per Notification → \(recordsPerNotification.rawValue)")
            sensor?.recordsPerNotification = recordsPerNotification.rawValue
            persistSettings()
        }
    }
    var recordSettingsMessage: String? = nil
    var backfillDuration: BackfillDurationOption = .oneHour {
        didSet { if oldValue != backfillDuration { persistSettings() } }
    }

    // CGM Specific Ops state (CGMS §3.7): set by the collector, mirrored here so a tester can confirm it landed.
    /// The sensor's cadence when a collector wrote an interval the picker cannot show (e.g. 10 min).
    var measurementIntervalNote: String? = nil
    var alertLevels = CGMAlertLevels()
    var alertStatusString: String = "none"
    var calibrationCount: Int = 0
    var lastCalibrationString: String = "none"
    /// Applies at once; while powered off the next start picks it up.
    var calibrationSchedule: CalibrationScheduleOption = .oncePerSession {
        didSet {
            guard oldValue != calibrationSchedule else { return }
            stimulus("Calibration Schedule → \(calibrationSchedule)")
            sensor?.calibrationSchedule = calibrationSchedule.schedule
            persistSettings()
        }
    }
    var calibrationStatusString: String = "none"
    var specificOpsMessage: String? = nil

    // Lifecycle (CGM-DESIGN §Lifecycle)
    /// Applies at once, including mid warm-up; while powered off the next start picks it up.
    var warmupDuration: WarmupDurationOption = .oneMinute {
        didSet {
            guard oldValue != warmupDuration else { return }
            stimulus("Warm-up Duration → \(warmupDuration)")
            sensor?.warmupDuration = warmupDuration.rawValue
            persistSettings()
        }
    }
    var warmupEndDate: Date?
    /// The sensor's physical condition; nil while powered off. The strings and flags below derive from it.
    var condition: CGMSensorCondition? = nil
    var conditionString: String { condition.map { String(describing: $0) } ?? "" }
    var isImpaired: Bool { condition == .impaired }
    var isFailed: Bool { condition == .failed }
    var sensorRangeLowEntry: String = "40"
    var sensorRangeHighEntry: String = "400"
    var lifecycleMessage: String? = nil
    /// Newest first, for the Lifecycle card.
    var lifecycleEventStrings: [String] = []

    // HUD page (CGMSensorHUDView): the latest reading in numbers, the recent trace, and the status bits by name.
    var lastGlucose: Double? = nil
    var lastTrend: Double? = nil
    var isSessionRunning = false
    var timeOffsetMinutes = 0
    /// Stored readings from the last hour of session time, for the HUD chart's fixed 60 min window.
    var recentReadings: [CGMReadingPoint] = []
    static let chartWindowMinutes = 60
    /// The chart's right edge: session start plus the current Time Offset, so the newest reading sits on the
    /// "now" rule and a stopped session freezes with its offset.
    var chartNow = Date()
    var activeStatusBitNames: [String] = []

    // Mirrors of sensor state for display
    var sessionStateString: String = ""
    var sessionStartTimeString: String = ""
    var timeOffsetString: String = ""
    var sessionRunTimeString: String = ""
    /// What a collector derives from Session Run Time and Time Offset; shown so a tester can check the arithmetic.
    var remainingLifeString: String = ""
    var sensorStatusString: String = ""
    var lastGlucoseString: String = ""
    var measurementCount: Int = 0
    var nextMeasurementDate: Date?
    var featureFlags: CGMFeatureFlags = []
    var manualSensorStatus: CGMSensorStatusAnnunciation = []

    // Glucose source. Picking a source applies it at once (the checkmark is the active source); the numeric
    // entries are text so the tester can type freely and are applied with the Apply Parameters button.
    /// The bundled trace the sensor plays until the tester picks something else (Nate, 2026-10-15).
    static let defaultScenarioName = "Normal Trace"

    var glucoseSource: GlucoseSourceOption = .scenario(name: CGMServerViewModel.defaultScenarioName) {
        didSet {
            guard oldValue != glucoseSource, !isSyncingGlucoseSource else { return }
            applyGlucoseSource()
        }
    }
    @ObservationIgnored private var isSyncingGlucoseSource = false
    var sineStartEntry: String = "120"
    var sineAmplitudeEntry: String = "40"
    var sinePeriodMinutesEntry: String = "360"
    var constantEntry: String = "120"
    var glucoseSourceMessage: String? = nil

    // Trace effects (CGM-DESIGN §Glucose trace): entries are text, applied with Apply Effects.
    var traceEffects: CGMTraceEffects = .none
    var noiseEntry: String = "0"
    var outlierChanceEntry: String = "0"
    var outlierSizeEntry: String = "60"
    var failedReadingChanceEntry: String = "0"
    var effectsSeedEntry: String = "1"
    var traceEffectsMessage: String? = nil

    // Sensor clock skew: Session Start Time is written as host clock plus this, in minutes on screen.
    var clockOffset: TimeInterval = 0
    var clockOffsetMinutesEntry: String = "0"
    var clockOffsetMessage: String? = nil
    let scenarios: [CGMGlucoseScenario] = CGMScenarioLibrary.bundled

    var glucoseSourceOptions: [GlucoseSourceOption] {
        [.sineWave, .constant] + scenarios.map { .scenario(name: $0.name) }
    }

    /// Text field contents; only reset when the server starts or the value is applied, never by refreshes.
    var sessionRunTimeHoursEntry: String = "240"

    /// The kit's sensor out of the box plus E2E-CRC, so a collector exercises the CRC path by default.
    static let defaultFeature: CGMFeature = {
        var feature = CGMFeature.simulatorDefault
        feature.flags.insert(.e2eCRC)
        return feature
    }()

    // Tester settings survive a restart (power cycle, encryption toggle).
    @ObservationIgnored private var preservedFeature: CGMFeature = CGMServerViewModel.defaultFeature
    @ObservationIgnored private var preservedManualStatus: CGMSensorStatusAnnunciation = []
    @ObservationIgnored private var preservedRunTime = CGMSessionRunTime(hours: 240)
    /// The bundled default scenario, or the kit's own trace if the bundle ever loses it.
    static let defaultTrace: CGMGlucoseTrace = CGMScenarioLibrary.bundled
        .first { $0.name == CGMServerViewModel.defaultScenarioName }
        .map(CGMGlucoseTrace.scenario) ?? .simulatorDefault
    @ObservationIgnored private var preservedTrace: CGMGlucoseTrace = CGMServerViewModel.defaultTrace
    @ObservationIgnored private var preservedRecordCapacity = CGMRecordStore.defaultCapacity
    @ObservationIgnored private var preservedAlertLevels = CGMAlertLevels()
    @ObservationIgnored private var preservedSensorRange: ClosedRange<Double> = 40...400
    @ObservationIgnored private var preservedTraceEffects: CGMTraceEffects = .none
    @ObservationIgnored private var preservedClockOffset: TimeInterval = 0
    @ObservationIgnored private var preservedIntegrityFault: CGMIntegrityFault? = nil

    @ObservationIgnored private var serverName: String?
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private let securityStore = SecurityStateStore.shared
    @ObservationIgnored private let historyStore = DeviceHistoryStore.shared
    @ObservationIgnored private let settingsStore = TesterSettingsStore.shared

    // MARK: - Tester settings

    /// From the live sensor while one runs, otherwise from what the last stop preserved.
    private var currentSettings: Settings {
        var settings = Settings(requiresEncryption: requiresEncryption,
                                measurementInterval: measurementInterval.rawValue,
                                recordsPerNotification: recordsPerNotification.rawValue,
                                backfillDuration: backfillDuration.rawValue,
                                calibrationSchedule: calibrationSchedule,
                                warmupDuration: warmupDuration.rawValue,
                                commandResponseOverride: commandResponseOverride.rawValue,
                                feature: preservedFeature,
                                manualSensorStatus: preservedManualStatus,
                                sessionRunTime: preservedRunTime,
                                trace: Settings.Trace(preservedTrace),
                                recordCapacity: preservedRecordCapacity,
                                alertLevels: Settings.AlertLevels(preservedAlertLevels),
                                sensorRangeLow: preservedSensorRange.lowerBound,
                                sensorRangeHigh: preservedSensorRange.upperBound,
                                traceEffects: preservedTraceEffects,
                                clockOffset: preservedClockOffset)
        if let sensor {
            settings.feature = sensor.feature
            settings.manualSensorStatus = sensor.manualSensorStatus
            settings.sessionRunTime = sensor.sessionRunTime
            settings.trace = Settings.Trace(sensor.trace)
            settings.recordCapacity = sensor.recordStore.capacity
            settings.alertLevels = Settings.AlertLevels(sensor.alertLevels)
            settings.sensorRangeLow = sensor.sensorRange.lowerBound
            settings.sensorRangeHigh = sensor.sensorRange.upperBound
            settings.traceEffects = sensor.traceEffects
            settings.clockOffset = sensor.clockOffset
        }
        return settings
    }

    private func persistSettings() {
        guard !isMirroring else { return }   // a restore or a teardown is not a change to keep
        settingsStore.save(currentSettings, for: .cgmServer)
    }

    /// Applies a snapshot without logging it as tester actions. Meant for a stopped sensor: the preserved values
    /// reach the next sensor in `startServer`, the pickers through their didSets.
    private func apply(_ settings: Settings) {
        isMirroring = true
        defer { isMirroring = false }
        requiresEncryption = settings.requiresEncryption
        measurementInterval = MeasurementIntervalOption(rawValue: settings.measurementInterval) ?? .fiveMinutes
        recordsPerNotification = RecordsPerNotificationOption(rawValue: settings.recordsPerNotification) ?? .eight
        backfillDuration = BackfillDurationOption(rawValue: settings.backfillDuration) ?? .oneHour
        calibrationSchedule = settings.calibrationSchedule
        warmupDuration = WarmupDurationOption(rawValue: settings.warmupDuration) ?? .oneMinute
        commandResponseOverride = CGMCommandResponseOverride(rawValue: settings.commandResponseOverride) ?? .normal
        preservedFeature = settings.feature
        preservedManualStatus = settings.manualSensorStatus
        preservedRunTime = settings.sessionRunTime
        preservedTrace = settings.trace.trace ?? Self.defaultTrace
        preservedRecordCapacity = settings.recordCapacity
        preservedAlertLevels = settings.alertLevels.levels
        if settings.sensorRangeLow < settings.sensorRangeHigh {
            preservedSensorRange = settings.sensorRangeLow...settings.sensorRangeHigh
        }
        preservedTraceEffects = settings.traceEffects
        preservedClockOffset = settings.clockOffset
        alertLevels = preservedAlertLevels
        recordCapacityEntry = String(preservedRecordCapacity)
        sessionRunTimeHoursEntry = String(preservedRunTime.hours)
        syncGlucoseSourceEntries(from: preservedTrace)
        sensorRangeLowEntry = Self.format(preservedSensorRange.lowerBound)
        sensorRangeHighEntry = Self.format(preservedSensorRange.upperBound)
        syncTraceEffectsEntries(from: preservedTraceEffects)
        clockOffsetMinutesEntry = Self.format(preservedClockOffset / 60)
        // The displays the powered-off paths keep in step, so the screen shows what the next start will apply.
        featureFlags = preservedFeature.flags
        manualSensorStatus = preservedManualStatus
        traceEffects = preservedTraceEffects
        clockOffset = preservedClockOffset
    }

    private func restoreSettings() {
        guard let stored = settingsStore.load(Settings.self, for: .cgmServer) else { return }
        apply(stored)
    }

    /// The documented default state for everything this screen owns: settings, power, Authorization Control
    /// gate, pairing and the measurement database. A running server (the iPad shows one beside the root list)
    /// is stopped first, so it cannot write the old state back, and started again on the defaults.
    func resetToDefaults() {
        let wasRunning = server != nil
        if wasRunning { stopServer() }

        settingsStore.forget(.cgmServer)
        securityStore.forget(.cgmServer)
        securityStore.setAuthorizationControlEnabled(true, for: .cgmServer)
        historyStore.forget(.cgmServer)

        apply(.defaults)
        isMirroring = true
        isResetting = true
        isAuthorizationControlEnabled = true   // a reset sensor still protects itself, like a new one out of the box
        integrityFault = .none
        isSensorPoweredOn = true
        isResetting = false
        isMirroring = false
        preservedIntegrityFault = nil
        procedureAlreadyInProgress = false
        outOfRangeSchedule = false

        if wasRunning { startServer() }
    }

    func startServer(serverName: String? = nil) {
        if server != nil {
            stopServer()
        }
        // Before the GATT server exists, so its first console lines already carry the mode; the glucose
        // source is filled in once the sensor is built.
        SessionLog.shared.context = SessionLog.Context(mode: .cgm, role: .server)
        // nil keeps the current name (restart); an empty string falls back to the CGM default.
        if let serverName {
            self.serverName = serverName.isEmpty ? nil : serverName
        }
        
        let server = GATTServer(
            advertisedName: self.serverName ?? CGMConstants.serverName,
            advertisedServices: [CGMCharacteristicUUID.service.cbUUID, ACCharacteristicUUID.service.cbUUID]
        )
        self.server = server
        server.delegate = self

        // Every notification and indication the sensor sends passes through here, so the tester can fault it.
        let messageQueue = FaultInjectingMessageQueue(wrapping: MessageQueue(gattService: server))
        faultQueue = messageQueue
        let sensor = MockCGMSensor(
            gattServer: server,
            messageQueue: messageQueue,
            requiresEncryption: requiresEncryption,
            feature: preservedFeature
        )
        messageQueue.hasE2ECRC = { [weak sensor] in sensor?.isE2EProtectionSupported ?? false }
        sensor.manualSensorStatus = preservedManualStatus
        sensor.sessionRunTime = preservedRunTime
        applyMeasurementInterval(to: sensor)
        sensor.trace = preservedTrace
        sensor.isAuthorizationControlEnabled = isAuthorizationControlEnabled
        sensor.commandResponseOverride = commandResponseOverride   // the override outlives a restart
        sensor.recordStore.capacity = preservedRecordCapacity
        sensor.recordsPerNotification = recordsPerNotification.rawValue
        sensor.alertLevels = preservedAlertLevels
        sensor.calibrationSchedule = calibrationSchedule.schedule
        sensor.warmupDuration = warmupDuration.rawValue
        sensor.sensorRange = preservedSensorRange
        sensor.traceEffects = preservedTraceEffects
        sensor.clockOffset = preservedClockOffset
        sensor.pendingIntegrityFault = preservedIntegrityFault   // a fault armed while powered off or across a restart
        preservedIntegrityFault = nil
        restoreSecurity(on: sensor)   // before the first collector packet
        restoreHistory(on: sensor)    // before the delegate, so the restore itself is not persisted half-way
        sensor.delegate = self
        self.sensor = sensor
        applyNegotiatedSecureSegmentSize()   // a collector may still be subscribed across a replacement
        mockSensorDidUpdate(sensor)
        sessionRunTimeHoursEntry = String(sensor.sessionRunTime.hours)
        syncGlucoseSourceEntries(from: sensor.trace)
        syncSensorRangeEntries(from: sensor)
        syncTraceEffectsEntries(from: sensor.traceEffects)
        syncClockOffsetEntry(from: sensor.clockOffset)
        SessionLog.shared.context = logContext(for: sensor)
        SessionLog.shared.log(.lifecycle, "CGM server started, advertising \(self.serverName ?? CGMConstants.serverName), simulator \(Bundle.main.fullVersionString)")

        // Time Offset is clock-derived, so refresh the display once a minute. Common modes keep it ticking
        // while the tester scrolls.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let sensor = self.sensor else { return }
            self.mockSensorDidUpdate(sensor)
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func stopServer() {
        // Resets below are teardown, not tester actions; the context stays until the last kit line is out.
        isMirroring = true
        defer {
            isMirroring = false
            SessionLog.shared.context = SessionLog.Context()
        }
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let sensor {
            SessionLog.shared.log(.lifecycle, "CGM server stopped")
            persistHistory(from: sensor)
            preservedIntegrityFault = sensor.pendingIntegrityFault
            preservedFeature = sensor.feature
            preservedManualStatus = sensor.manualSensorStatus
            preservedRunTime = sensor.sessionRunTime
            preservedTrace = sensor.trace
            preservedRecordCapacity = sensor.recordStore.capacity
            preservedAlertLevels = sensor.alertLevels
            preservedSensorRange = sensor.sensorRange
            preservedTraceEffects = sensor.traceEffects
            preservedClockOffset = sensor.clockOffset
            settingsStore.save(currentSettings, for: .cgmServer)
        }
        server?.disconnect()
        server = nil
        sensor = nil
        faultQueue = nil
        faultMessage = nil
        numberOfSubscribedDevices = 0
        procedureAlreadyInProgress = false
        outOfRangeSchedule = false
        sessionStateString = ""
        warmupEndDate = nil
        condition = nil
        lifecycleEventStrings = []
        sessionStartTimeString = ""
        timeOffsetString = ""
        sessionRunTimeString = ""
        remainingLifeString = ""
        sensorStatusString = ""
        lastGlucoseString = ""
        lastGlucose = nil
        lastTrend = nil
        isSessionRunning = false
        timeOffsetMinutes = 0
        recentReadings = []
        activeStatusBitNames = []
        measurementCount = 0
        nextMeasurementDate = nil
        isSecurityEstablished = false
        storedRecordCount = 0
        measurementIntervalNote = nil
        alertStatusString = "none"
        calibrationCount = 0
        lastCalibrationString = "none"
        calibrationStatusString = "none"
    }

    /// Run time minus Time Offset, the way a collector works it out from the two values it can read. A stopped
    /// session keeps the remainder it had at the stop, since its offset is frozen there.
    static func remainingLife(runTimeHours: UInt16, timeOffset: UInt16, state: CGMSessionState) -> String {
        guard state != .notStarted else { return "session not started" }
        let remainingMinutes = Int(runTimeHours) * 60 - Int(timeOffset)
        guard remainingMinutes > 0 else { return "expired" }
        let text = remainingMinutes >= 60 ? "\(remainingMinutes / 60) h \(remainingMinutes % 60) min" : "\(remainingMinutes) min"
        return state == .stopped ? "\(text) (stopped)" : text
    }

    /// Mode, role and the glucose source the log stamps on every line while this server runs.
    private func logContext(for sensor: MockCGMSensor) -> SessionLog.Context {
        let scenario: String
        switch sensor.trace {
        case .scenario(let traceScenario):
            scenario = traceScenario.name
        case .constant(let mgdl):
            scenario = "Constant \(mgdl.compactDescription) mg/dL"
        case let .sineCurve(base, amplitude, period):
            scenario = "Sine \(base.compactDescription) ± \(amplitude.compactDescription) mg/dL over \((period / 60).compactDescription) min"
        }
        let effects = sensor.traceEffects
        return SessionLog.Context(mode: .cgm, role: .server, scenario: scenario,
                                  scenarioVersion: effects.isActive ? "effects seed \(effects.seed)" : nil)
    }

    // MARK: - CGM Specific Ops

    /// Forgets the stored calibrations so a Get answers the record 0 placeholder again.
    func clearCalibrations() {
        stimulus("Clear Calibrations")
        sensor?.calibrationStore.removeAll()
    }

    /// The HUD chip's tap: recommended → required → calibrated → recommended, overriding the schedule until
    /// the collector calibrates or a session starts.
    func cycleCalibrationStatus() {
        guard let sensor else { return }
        let next: CGMSensorStatusAnnunciation
        switch sensor.calibrationStatus {
        case .calibrationRecommended: next = .calibrationRequired
        case .calibrationRequired: next = []
        default: next = .calibrationRecommended
        }
        stimulus("Calibration → \(next.isEmpty ? "calibrated" : String(describing: next))")
        sensor.calibrationStatusOverride = next
    }

    /// Puts the alert levels back to the sensor defaults, e.g. after a tester drove them somewhere odd.
    func resetAlertLevels() {
        stimulus("Reset Alert Levels")
        if let sensor {
            sensor.alertLevels = CGMAlertLevels()
        } else {
            preservedAlertLevels = CGMAlertLevels()
            alertLevels = preservedAlertLevels
        }
    }

    /// Off stops the periodic readings; any other option sets the cadence and makes sure they run.
    private func applyMeasurementInterval(to sensor: MockCGMSensor?) {
        guard let sensor else { return }
        if measurementInterval == .off {
            sensor.isPeriodicCommunicationEnabled = false
        } else {
            sensor.measurementInterval = measurementInterval.rawValue
            sensor.isPeriodicCommunicationEnabled = true
        }
    }

    /// Moves the picker to the sensor's cadence when it is one of the options (a collector can set any
    /// whole number of minutes); otherwise the actual value is shown as a note.
    private func syncMeasurementInterval(from sensor: MockCGMSensor) {
        if !sensor.isPeriodicCommunicationEnabled {
            measurementInterval = .off
            measurementIntervalNote = nil
        } else if let option = MeasurementIntervalOption(rawValue: sensor.measurementInterval) {
            measurementInterval = option
            measurementIntervalNote = nil
        } else {
            measurementIntervalNote = "\(sensor.communicationInterval) min (written by collector)"
        }
    }

    // MARK: - Record database

    /// Applies the capacity entry; a bad entry is reported, not applied.
    func applyRecordSettings() {
        guard let sensor else { return }
        guard let capacity = Int(recordCapacityEntry), capacity >= 1 else {
            recordSettingsMessage = "Capacity must be a whole number of at least 1"
            return
        }
        sensor.recordStore.capacity = capacity
        recordSettingsMessage = nil
        stimulus("Record capacity → \(capacity)")
        mockSensorDidUpdate(sensor)
    }

    /// Empties the database without touching the session, so a tester can re-run a backfill from scratch.
    func clearRecords() {
        stimulus("Clear Records")
        sensor?.recordStore.removeAll()
    }

    /// Prepends the selected span of history from the active glucose source, before the oldest stored record.
    func backfill() {
        guard let sensor else { return }
        guard sensor.sessionState == .running else {
            recordSettingsMessage = "Start a session before backfilling"
            return
        }
        let added = sensor.backfill(duration: backfillDuration.rawValue)
        stimulus("Backfill \(backfillDuration): \(added) records added")
        recordSettingsMessage = added > 0
            ? "Added \(added) records before the oldest stored one; time offset is now \(sensor.timeOffset) min"
            : "Nothing added: the measurement interval is longer than \(backfillDuration)"
        mockSensorDidUpdate(sensor)
    }

    /// Tops the database up so it covers `option` of history from the active glucose source: only the span
    /// beyond what is already stored is added, so 1 h followed by 3 h ends at 3 h, not 4. Whole intervals only,
    /// so the session start moves back by exactly what the new records cover.
    func backfill(toCover option: BackfillDurationOption) {
        guard let sensor, sensor.sessionState == .running else { return }
        let interval = sensor.measurementInterval
        let duration = floor((option.rawValue - storedRecordSpan) / interval) * interval
        guard duration > 0 else {
            stimulus("Backfill to \(option): already covered")
            return
        }
        let added = sensor.backfill(duration: duration)
        stimulus("Backfill to \(option): \(added) records added")
        mockSensorDidUpdate(sensor)
    }

    /// Oldest Time Offset to the current one, plus the interval the oldest record covers, so an hour of 5 min
    /// records taken up to now reads as 60 min, not 55. Nothing stored is no history, however old the session.
    private static func storedSpan(of sensor: MockCGMSensor) -> TimeInterval {
        guard let first = sensor.recordStore.first else { return 0 }
        return TimeInterval(max(0, Int(sensor.timeOffset) - Int(first.timeOffset))) * 60 + sensor.measurementInterval
    }

    /// The stored span for the HUD: "none", "45 min", "1 h", "1 h 5 min".
    var storedHistoryString: String {
        let minutes = Int(storedRecordSpan / 60)
        guard minutes > 0 else { return "none" }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours == 0 { return "\(remainder) min" }
        return remainder == 0 ? "\(hours) h" : "\(hours) h \(remainder) min"
    }

    /// Recreates the server only when the sensor is meant to be on; otherwise the radio stays silent.
    func restartServer() {
        stimulus("Restart Server")
        restart()
    }

    /// Recreates the server only when the sensor is meant to be on; otherwise the radio stays silent.
    private func restart() {
        stopServer()
        if isSensorPoweredOn {
            startServer()
        }
    }

    // MARK: - Session and measurements

    func startSession() {
        stimulus("Start Session")
        sensor?.startSession()
    }

    func stopSession() {
        stimulus("Stop Session")
        sensor?.stopSession()
    }

    func takeMeasurement() {
        stimulus("Measure Now")
        sensor?.takeMeasurement()
    }

    /// Sends one reading with the entered glucose exactly as typed, past the sensor range and without the
    /// range bits, so a collector's own validation is what gets tested.
    func sendOutOfRangeReading() {
        guard let glucose = outOfRangeGlucoseEntry.parsedDouble, glucose.isFinite else {
            outOfRangeMessage = "Enter a numeric mg/dL value"
            return
        }
        guard let minutesOld = Int(staleMinutesEntry.trimmingCharacters(in: .whitespaces)), minutesOld >= 0 else {
            outOfRangeMessage = "Minutes old must be a whole number, 0 or more"
            return
        }
        // The stimulus is logged only for a reading that went out; a refusal is its own line.
        guard let sensor, sensor.reportReading(glucose: glucose, minutesOld: minutesOld) != nil else {
            outOfRangeMessage = "No reading sent: the session must be running and past warm-up on a healthy sensor"
            SessionLog.shared.log(.lifecycle, "Send Reading Now refused: the sensor cannot read")
            return
        }
        stimulus("Send Reading Now: \(glucose.compactDescription) mg/dL unclamped" + (minutesOld > 0 ? ", dated \(minutesOld) min back" : ""))
        outOfRangeMessage = nil
    }

    // MARK: - Lifecycle

    func replaceSensor() {
        stimulus("Replace Sensor")
        sensor?.replaceSensor()
    }

    func failSensor() {
        stimulus("Fail Sensor")
        sensor?.failSensor()
    }

    /// One button: begins a temporary issue, or resolves the one in progress.
    func toggleTemporaryIssue() {
        guard let sensor else { return }
        if sensor.condition == .impaired {
            stimulus("Resolve Issue")
            sensor.resolveTemporaryIssue()
        } else {
            stimulus("Temporary Issue")
            sensor.beginTemporaryIssue()
        }
    }

    /// Applies the sensor range entries; a bad entry is reported, not applied.
    func applySensorRange() {
        guard let low = sensorRangeLowEntry.parsedDouble, let high = sensorRangeHighEntry.parsedDouble, low.isFinite, high.isFinite, low < high else {
            lifecycleMessage = "Sensor range needs numeric low < high"
            return
        }
        lifecycleMessage = nil
        stimulus("Sensor range → \(low.compactDescription)…\(high.compactDescription) mg/dL")
        if let sensor {
            sensor.sensorRange = low...high
        } else {
            preservedSensorRange = low...high
        }
    }

    /// The entries show the range the sensor is actually using, so unapplied typing does not survive a restart.
    private func syncSensorRangeEntries(from sensor: MockCGMSensor) {
        sensorRangeLowEntry = sensor.sensorRange.lowerBound.compactDescription
        sensorRangeHighEntry = sensor.sensorRange.upperBound.compactDescription
    }

    // MARK: - Trace effects

    /// Applies the effect entries (percentages on screen, probabilities on the sensor); a bad entry is reported.
    func applyTraceEffects() {
        guard let noise = noiseEntry.parsedDouble, let outlierPercent = outlierChanceEntry.parsedDouble,
              let outlierSize = outlierSizeEntry.parsedDouble, let failedPercent = failedReadingChanceEntry.parsedDouble,
              let seed = UInt64(effectsSeedEntry.trimmingCharacters(in: .whitespaces)),
              noise.isFinite, noise >= 0, outlierSize.isFinite, outlierSize >= 0,
              (0...100).contains(outlierPercent), (0...100).contains(failedPercent)
        else {
            traceEffectsMessage = "Effects need noise ≥ 0, chances 0–100 %, outlier size ≥ 0 and a whole-number seed"
            return
        }
        traceEffectsMessage = nil
        let effects = CGMTraceEffects(noiseStandardDeviation: noise, outlierProbability: outlierPercent / 100, outlierMagnitude: outlierSize, errorProbability: failedPercent / 100, seed: seed)
        stimulus("Apply Effects: noise σ \(Self.format(noise)), outliers \(Self.format(outlierPercent)) % ±\(Self.format(outlierSize)), failed readings \(Self.format(failedPercent)) %, seed \(seed)")
        if let sensor {
            sensor.traceEffects = effects
        } else {
            preservedTraceEffects = effects
            traceEffects = effects   // the summary row shows what the next start will apply
        }
    }

    private func syncTraceEffectsEntries(from effects: CGMTraceEffects) {
        noiseEntry = Self.format(effects.noiseStandardDeviation)
        outlierChanceEntry = Self.percent(effects.outlierProbability)
        outlierSizeEntry = Self.format(effects.outlierMagnitude)
        failedReadingChanceEntry = Self.percent(effects.errorProbability)
        effectsSeedEntry = String(effects.seed)
        traceEffectsMessage = nil
    }

    /// A probability as a percentage with at most one decimal, so 0.07 reads "7" and not "7.000000000000001".
    private static func percent(_ probability: Double) -> String {
        format((probability * 1000).rounded() / 10)
    }

    /// One line for the Glucose Source card: what the sensor is applying right now.
    var traceEffectsSummary: String {
        guard traceEffects.isActive else { return "off" }
        var parts: [String] = []
        if traceEffects.noiseStandardDeviation > 0 { parts.append("noise σ \(Self.format(traceEffects.noiseStandardDeviation))") }
        if traceEffects.outlierProbability > 0 { parts.append("outliers \(Self.percent(traceEffects.outlierProbability)) % ±\(Self.format(traceEffects.outlierMagnitude))") }
        if traceEffects.errorProbability > 0 { parts.append("failed readings \(Self.percent(traceEffects.errorProbability)) %") }
        return parts.joined(separator: ", ") + ", seed \(traceEffects.seed)"
    }

    // MARK: - Device clock

    /// Applies the clock skew entry in minutes (negative allowed); the sensor uses it at the next Start Session.
    func applyClockOffset() {
        guard let minutes = clockOffsetMinutesEntry.parsedDouble, minutes.isFinite, abs(minutes) <= 7 * 24 * 60 else {
            clockOffsetMessage = "Clock offset needs a number of minutes within ±7 days"
            return
        }
        clockOffsetMessage = nil
        stimulus("Clock Skew → \(Self.format(minutes)) min (next session)")
        if let sensor {
            sensor.clockOffset = minutes * 60
        } else {
            preservedClockOffset = minutes * 60
            clockOffset = minutes * 60
        }
    }

    private func syncClockOffsetEntry(from offset: TimeInterval) {
        clockOffsetMinutesEntry = Self.format(offset / 60)
        clockOffsetMessage = nil
    }

    func applySessionRunTime() {
        guard let sensor else { return }
        guard let hours = UInt16(sessionRunTimeHoursEntry) else {
            sessionRunTimeHoursEntry = String(sensor.sessionRunTime.hours)
            return
        }
        sensor.sessionRunTime = CGMSessionRunTime(hours: hours)
        stimulus("Session Run Time → \(hours) h")
    }

    // MARK: - Glucose source

    /// Builds the trace from the selected source and its entries and hands it to the sensor; takes effect at
    /// the next sample. Only validation problems produce a message.
    func applyGlucoseSource() {
        guard let sensor else { return }
        switch glucoseSource {
        case .sineWave:
            guard let start = sineStartEntry.parsedDouble, let amplitude = sineAmplitudeEntry.parsedDouble,
                  let minutes = sinePeriodMinutesEntry.parsedDouble, minutes > 0,
                  start.isFinite, amplitude.isFinite, minutes.isFinite
            else {
                glucoseSourceMessage = "Sine wave needs numeric start, amplitude and a period above 0 minutes"
                return
            }
            sensor.trace = .sineCurve(base: start, amplitude: amplitude, period: minutes * 60)
        case .constant:
            guard let mgdl = constantEntry.parsedDouble, mgdl.isFinite else {
                glucoseSourceMessage = "Constant needs a numeric mg/dL value"
                return
            }
            sensor.trace = .constant(mgdl: mgdl)
        case .scenario(let name):
            guard let scenario = scenarios.first(where: { $0.name == name }) else {
                glucoseSourceMessage = "Scenario \(name) is not bundled"
                return
            }
            sensor.trace = .scenario(scenario)
        }
        glucoseSourceMessage = nil
        stimulus("Glucose Source → \(glucoseSource)")
    }

    /// Scenario details for the selected scenario, shown under the picker.
    var selectedScenarioSummary: String? {
        guard case .scenario(let name) = glucoseSource,
              let scenario = scenarios.first(where: { $0.name == name })
        else { return nil }
        return "\(scenario.values.count) values recorded \(Self.format(scenario.sampleInterval / 60)) min apart, one per measurement, \(scenario.repeats ? "repeats at the end" : "holds the last value")"
    }

    /// Reflects the sensor's trace in the picker and entries without re-applying it.
    private func syncGlucoseSourceEntries(from trace: CGMGlucoseTrace) {
        isSyncingGlucoseSource = true
        defer { isSyncingGlucoseSource = false }
        switch trace {
        case let .sineCurve(base, amplitude, period):
            glucoseSource = .sineWave
            sineStartEntry = Self.format(base)
            sineAmplitudeEntry = Self.format(amplitude)
            sinePeriodMinutesEntry = Self.format(period / 60)
        case .constant(let mgdl):
            glucoseSource = .constant
            constantEntry = Self.format(mgdl)
        case .scenario(let scenario):
            glucoseSource = .scenario(name: scenario.name)
        }
        glucoseSourceMessage = nil
    }

    private static func format(_ value: Double) -> String {
        value.compactDescription
    }

    // MARK: - Feature and status bits

    func isFeatureEnabled(_ flag: CGMFeatureFlags) -> Bool {
        featureFlags.contains(flag)
    }

    /// While the sensor is powered off the toggles edit the preserved value, which the next start applies.
    func setFeature(_ flag: CGMFeatureFlags, enabled: Bool) {
        stimulus("Feature \(CGMFeatureFlags.named.first { $0.flag == flag }?.name ?? "\(flag.rawValue)") → \(enabled ? "on" : "off")")
        if let sensor {
            if enabled {
                sensor.feature.flags.insert(flag)
            } else {
                sensor.feature.flags.remove(flag)
            }
        } else {
            if enabled {
                preservedFeature.flags.insert(flag)
            } else {
                preservedFeature.flags.remove(flag)
            }
            featureFlags = preservedFeature.flags
        }
    }

    func isStatusBitSet(_ bit: CGMSensorStatusAnnunciation) -> Bool {
        manualSensorStatus.contains(bit)
    }

    func setStatusBit(_ bit: CGMSensorStatusAnnunciation, enabled: Bool) {
        stimulus("Status bit \(CGMSensorStatusAnnunciation.named.first { $0.flag == bit }?.name ?? "\(bit.rawValue)") → \(enabled ? "on" : "off")")
        if let sensor {
            if enabled {
                sensor.manualSensorStatus.insert(bit)
            } else {
                sensor.manualSensorStatus.remove(bit)
            }
        } else {
            if enabled {
                preservedManualStatus.insert(bit)
            } else {
                preservedManualStatus.remove(bit)
            }
            manualSensorStatus = preservedManualStatus
        }
    }

    /// Tester-settable annunciation bits; only the session-stopped bit is derived by the sensor.
    static let manualStatusBits: [(flag: CGMSensorStatusAnnunciation, name: String)] = CGMSensorStatusAnnunciation.named.filter {
        $0.flag != .sessionStopped
    }
}

// MARK: - GATT Service Delegate

extension CGMServerViewModel: GATTServiceDelegate {
    func centralDidSubscribe(characteristicUUID: CBUUID) {
        numberOfSubscribedDevices = server?.subscribedCentrals.count ?? 0
        SessionLog.shared.log(.connection, "central subscribed to \(characteristicUUID.uuidString) (\(numberOfSubscribedDevices) subscribed)")
        applyNegotiatedSecureSegmentSize()
    }

    func centralDidUnsubscribe(characteristicUUID: CBUUID) {
        numberOfSubscribedDevices = server?.subscribedCentrals.count ?? 0
        SessionLog.shared.log(.connection, "central unsubscribed from \(characteristicUUID.uuidString) (\(numberOfSubscribedDevices) subscribed)")
        applyNegotiatedSecureSegmentSize()
    }

    /// Secure notifications are cut to what every subscribed collector can take in one ATT packet, so a history
    /// report goes out in a few large segments rather than many 20-octet ones. The collector subscribes to the
    /// AC Control Point before it writes anything, so the size is in place before the first secure byte, and
    /// the Get ATT MTU answer carries it too. Back to the ACS default once nobody is subscribed.
    private func applyNegotiatedSecureSegmentSize() {
        guard let sensor else { return }
        let size = server?.negotiatedSecureSegmentSize ?? GATTServer.defaultSecureSegmentSize
        secureSegmentString = GATTServer.describeSecureSegment(size)
        guard sensor.authorizationDataCharacteristic.maxRequestSize != size else { return }
        sensor.authorizationControlPoint.maxRequestSize = size
        sensor.authorizationDataCharacteristic.maxRequestSize = size
        SessionLog.shared.log(.connection, "secure segments → \(secureSegmentString)")
    }

    func isProcedureAlreadyInProgress() -> Bool {
        procedureAlreadyInProgress
    }

    func isOutOfRange() -> Bool {
        outOfRangeSchedule
    }
}

// MARK: - Settings decoding

extension CGMServerViewModel.Settings {
    /// Keys added since a build was installed decode to their defaults, so an upgrade keeps what the tester had
    /// instead of resetting everything because one key is missing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        requiresEncryption = try c.decodeIfPresent(Bool.self, forKey: .requiresEncryption) ?? d.requiresEncryption
        measurementInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .measurementInterval) ?? d.measurementInterval
        recordsPerNotification = try c.decodeIfPresent(Int.self, forKey: .recordsPerNotification) ?? d.recordsPerNotification
        backfillDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .backfillDuration) ?? d.backfillDuration
        calibrationSchedule = try c.decodeIfPresent(CalibrationScheduleOption.self, forKey: .calibrationSchedule) ?? d.calibrationSchedule
        warmupDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .warmupDuration) ?? d.warmupDuration
        commandResponseOverride = try c.decodeIfPresent(String.self, forKey: .commandResponseOverride) ?? d.commandResponseOverride
        feature = try c.decodeIfPresent(CGMFeature.self, forKey: .feature) ?? d.feature
        manualSensorStatus = try c.decodeIfPresent(CGMSensorStatusAnnunciation.self, forKey: .manualSensorStatus) ?? d.manualSensorStatus
        sessionRunTime = try c.decodeIfPresent(CGMSessionRunTime.self, forKey: .sessionRunTime) ?? d.sessionRunTime
        trace = try c.decodeIfPresent(Trace.self, forKey: .trace) ?? d.trace
        recordCapacity = try c.decodeIfPresent(Int.self, forKey: .recordCapacity) ?? d.recordCapacity
        alertLevels = try c.decodeIfPresent(AlertLevels.self, forKey: .alertLevels) ?? d.alertLevels
        sensorRangeLow = try c.decodeIfPresent(Double.self, forKey: .sensorRangeLow) ?? d.sensorRangeLow
        sensorRangeHigh = try c.decodeIfPresent(Double.self, forKey: .sensorRangeHigh) ?? d.sensorRangeHigh
        traceEffects = try c.decodeIfPresent(CGMTraceEffects.self, forKey: .traceEffects) ?? d.traceEffects
        clockOffset = try c.decodeIfPresent(TimeInterval.self, forKey: .clockOffset) ?? d.clockOffset
    }
}

// MARK: - Fault Injection

extension CGMServerViewModel: FaultInjectionHost {
    static let faultTargets: [FaultInjectingMessageQueue.Target] = [
        .any,
        .init(name: "Measurement", uuid: CGMCharacteristicUUID.measurement.cbUUID),
        .init(name: "Feature", uuid: CGMCharacteristicUUID.feature.cbUUID),
        .init(name: "Record Access Control Point", uuid: CGMCharacteristicUUID.recordAccessControlPoint.cbUUID),
        .init(name: "Specific Ops Control Point", uuid: CGMCharacteristicUUID.specificOpsControlPoint.cbUUID),
        .init(name: "AC Data Out (secure)", uuid: ACCharacteristicUUID.dataOutIndicate.cbUUID),
    ]

    func armFault(_ fault: FaultInjectingMessageQueue.Fault, on target: FaultInjectingMessageQueue.Target) {
        stimulus("Fault armed: \(fault) on \(target.name.lowercased())")
        faultMessage = nil
        faultQueue?.arm(fault, on: target)
    }

    func disarmFault() {
        stimulus("Fault disarmed")
        faultQueue?.disarm()
    }

    func replayLastMessage(on target: FaultInjectingMessageQueue.Target) {
        stimulus("Replay last message on \(target.name.lowercased())")
        faultMessage = faultQueue?.replayLast(on: target) == true ? nil : "Nothing has been sent on \(target.name.lowercased()) yet"
    }
}

// MARK: - Authorization Control

extension CGMServerViewModel {
    /// Drops the stored pairing so the next collector starts a fresh key exchange; Loop's own copy of the
    /// key is untouched, so it has to invalidate or re-pair on its side.
    func forgetPairing() {
        stimulus("Forget Pairing")
        sensor?.invalidateKey()   // drops the key, resets the nonce sequence, indicates AC Status
        securityStore.forget(.cgmServer)
        // The measurement database lives as long as the pairing; the delegate persists the
        // emptied store as the new file.
        historyStore.forget(.cgmServer)
        sensor?.recordStore.removeAll()
        SessionLog.shared.log(.lifecycle, "CGM pairing and stored records forgotten")
    }

    /// Puts the persisted measurement database back on a fresh sensor.
    private func restoreHistory(on sensor: MockCGMSensor) {
        guard let stored = historyStore.load(CGMSensorHistory.self, for: .cgmServer) else { return }
        sensor.restoreHistory(stored)
        SessionLog.shared.log(.lifecycle, "CGM history restored: \(stored.records.count) records, session \(sensor.sessionState), time offset \(sensor.timeOffset) min")
    }

    private func persistHistory(from sensor: MockCGMSensor) {
        historyStore.save(sensor.history, for: .cgmServer)
    }

    /// Puts the stored configuration (incl. the nonce sequence number) and session key back on a fresh sensor.
    private func restoreSecurity(on sensor: MockCGMSensor) {
        guard let stored = securityStore.load(.cgmServer) else { return }
        sensor.securityManager.configuration = stored.configuration
        sensor.sharedKeyData = stored.sharedKeyData
        sensor.authorizationStatusCharacteristic.isSecurityEstablished = stored.isSecurityEstablished
        SessionLog.shared.log(.lifecycle, "CGM security restored: \(stored.isSecurityEstablished ? "secure session established" : "no session key")")
    }

    private func persistSecurity(from sensor: MockCGMSensor) {
        securityStore.save(SecurityState(configuration: sensor.securityManager.configuration, sharedKeyData: sensor.sharedKeyData), for: .cgmServer)
    }
}

// MARK: - Mock Sensor Delegate

extension CGMServerViewModel: MockCGMSensorDelegate {
    func mockSensorDidUpdate(_ sensor: MockCGMSensor) {
        isMirroring = true
        defer { isMirroring = false }
        let context = logContext(for: sensor)
        if SessionLog.shared.context != context { SessionLog.shared.context = context }
        sessionStateString = sensor.isWarmingUp ? "running (warming up)" : String(describing: sensor.sessionState)
        warmupEndDate = sensor.warmupEndDate
        if let option = WarmupDurationOption(rawValue: sensor.warmupDuration) {
            warmupDuration = option
        }
        condition = sensor.condition
        traceEffects = sensor.traceEffects
        clockOffset = sensor.clockOffset
        integrityFault = IntegrityFaultOption(fault: sensor.pendingIntegrityFault)
        lastInjectedFaultString = sensor.lastInjectedFault.map { injected in
            "\(injected.fault) on \(injected.characteristic.name) at \(injected.date.formatted(date: .omitted, time: .standard))\(injected.applied ? "" : " (no CRC to corrupt, sent intact)")"
        } ?? "none"
        lifecycleEventStrings = sensor.lifecycleEvents.suffix(20).reversed().map { String(describing: $0) }
        if let startTime = sensor.sessionStartTime {
            sessionStartTimeString = "\(startTime)\(sensor.sessionStartTimeSetByCollector ? " (written by collector)" : "")"
        } else {
            sessionStartTimeString = "session not started"
        }
        timeOffsetString = "\(sensor.timeOffset) min"
        sessionRunTimeString = String(describing: sensor.sessionRunTime)
        remainingLifeString = Self.remainingLife(runTimeHours: sensor.sessionRunTime.hours, timeOffset: sensor.timeOffset, state: sensor.sessionState)
        sensorStatusString = String(describing: sensor.sensorStatus)
        lastGlucoseString = sensor.lastMeasurement.map { String(describing: $0) } ?? "no measurement yet"
        lastGlucose = sensor.lastMeasurement?.glucoseConcentration
        lastTrend = sensor.lastMeasurement?.trend
        isSessionRunning = sensor.sessionState == .running
        timeOffsetMinutes = Int(sensor.timeOffset)
        // Records are chronological, so the window is a suffix: walk back from the newest and stop at the
        // first record older than the window rather than scanning the whole store on every update.
        let windowStart = timeOffsetMinutes - Self.chartWindowMinutes
        let records = sensor.recordStore.records
        let windowIndices = records.indices.reversed().prefix { Int(records[$0].timeOffset) >= windowStart }
        chartNow = sensor.sessionStartedAt.addingTimeInterval(TimeInterval(timeOffsetMinutes) * 60)
        recentReadings = windowIndices.reversed().map { index in
            let offset = Int(records[index].timeOffset)
            return CGMReadingPoint(id: index,
                                   timeOffset: offset,
                                   date: sensor.sessionStartedAt.addingTimeInterval(TimeInterval(offset) * 60),
                                   glucose: records[index].glucoseConcentration)
        }
        activeStatusBitNames = CGMSensorStatusAnnunciation.named.filter { sensor.sensorStatus.contains($0.flag) }.map(\.name)
        measurementCount = sensor.measurementCount
        nextMeasurementDate = sensor.nextMeasurementDate
        featureFlags = sensor.feature.flags
        manualSensorStatus = sensor.manualSensorStatus
        syncMeasurementInterval(from: sensor)
        storedRecordCount = sensor.recordStore.count
        storedRecordSpan = Self.storedSpan(of: sensor)
        alertLevels = sensor.alertLevels
        alertStatusString = sensor.alertStatus.isEmpty ? "none" : String(describing: sensor.alertStatus)
        calibrationCount = sensor.calibrationStore.count
        lastCalibrationString = sensor.calibrationStore.last.map { String(describing: $0) } ?? "none"
        // No bits reads as "calibrated" once a calibration (real or tester-overridden) has happened.
        let calibrationStatus = sensor.calibrationStatus
        if !calibrationStatus.isEmpty {
            calibrationStatusString = String(describing: calibrationStatus)
        } else if sensor.calibrationStatusOverride != nil || sensor.calibrationStore.count > 0 {
            calibrationStatusString = "calibrated"
        } else {
            calibrationStatusString = "none"
        }
        if let option = CalibrationScheduleOption(schedule: sensor.calibrationSchedule) {
            calibrationSchedule = option
        }
        isAuthorizationControlEnabled = sensor.isAuthorizationControlEnabled
        commandResponseOverride = sensor.commandResponseOverride
        // A session needs a key: the kit's invalidateKey clears the key before the flag and notifies in between.
        isSecurityEstablished = sensor.isSecurityEstablished && sensor.sharedKeyData != nil
        oobRandomNumberString = String(data: sensor.securityManager.configuration.oobRandomNumber, encoding: .utf8) ?? ""
        persistSecurity(from: sensor)
        persistHistory(from: sensor)
        settingsStore.save(currentSettings, for: .cgmServer)
    }
}
