#if DEBUG || LUMI_LIVE

import Foundation
import LumiApplication
import LumiDomain
import LumiInfrastructure
import LumiPresentation
import OSLog
import UIKit

/// Lazy Application-port boundary for the DEBUG identity calibration tool.
///
/// The App owns composition, but the port still owns camera, Vision, Core ML,
/// and SQLite details. Camera start, member-count selection, and photo import
/// lazily load the graph; none of the latter operations starts the camera.
actor AppIdentityCalibrationPortProxy: IdentityCalibrationPort {
    typealias Loader = @Sendable () async throws -> any IdentityCalibrationPort

    private let loader: Loader
    private var cachedPort: (any IdentityCalibrationPort)?
    private var loadingTask: Task<any IdentityCalibrationPort, Error>?

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    func startCamera() async throws {
        let port = try await loadPort()
        try await port.startCamera()
    }

    func stopCamera() async {
        guard let cachedPort else { return }
        await cachedPort.stopCamera()
    }

    /// Preview access never widens the lazy-load boundary. The camera start
    /// operation must have populated the cached port before a preview can be
    /// observed; a pre-start request therefore returns an immediately finished
    /// stream.
    func previewFrames() async -> AsyncStream<IdentityCalibrationPreviewFrame> {
        guard let cachedPort else {
            return AsyncStream { continuation in
                continuation.finish()
            }
        }
        return await cachedPort.previewFrames()
    }

    func captureEnrollmentSample(
        for temporaryMemberID: MemberID,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        guard let cachedPort else { throw IdentityCalibrationError.failed }
        return try await cachedPort.captureEnrollmentSample(
            for: temporaryMemberID,
            at: createdAt
        )
    }

    func captureReturnVisit() async throws -> IdentityCalibrationReturnResult {
        guard let cachedPort else { throw IdentityCalibrationError.failed }
        return try await cachedPort.captureReturnVisit()
    }

    func captureEnrollmentPhoto(
        for temporaryMemberID: MemberID,
        from imageURL: URL,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        let port = try await loadPort()
        return try await port.captureEnrollmentPhoto(
            for: temporaryMemberID,
            from: imageURL,
            at: createdAt
        )
    }

    func captureEnrollmentPhoto(
        for temporaryMemberID: MemberID,
        from photo: IdentityCalibrationPhoto,
        at createdAt: Date
    ) async throws -> IdentityCalibrationCaptureResult {
        let port = try await loadPort()
        return try await port.captureEnrollmentPhoto(
            for: temporaryMemberID,
            from: photo,
            at: createdAt
        )
    }

    func captureReturnVisitPhoto(
        from imageURL: URL
    ) async throws -> IdentityCalibrationReturnResult {
        let port = try await loadPort()
        return try await port.captureReturnVisitPhoto(from: imageURL)
    }

    func captureReturnVisitPhoto(
        from photo: IdentityCalibrationPhoto
    ) async throws -> IdentityCalibrationReturnResult {
        let port = try await loadPort()
        return try await port.captureReturnVisitPhoto(from: photo)
    }

    func sampleCount(for temporaryMemberID: MemberID) async throws -> Int {
        let port = try await loadPort()
        return try await port.sampleCount(for: temporaryMemberID)
    }

    func reset(for temporaryMemberID: MemberID) async throws {
        guard let cachedPort else { throw IdentityCalibrationError.failed }
        try await cachedPort.reset(for: temporaryMemberID)
    }

    private func loadPort() async throws -> any IdentityCalibrationPort {
        if let cachedPort { return cachedPort }
        if let loadingTask { return try await loadingTask.value }

        let task = Task<any IdentityCalibrationPort, Error> {
            try await loader()
        }
        loadingTask = task

        do {
            let port = try await task.value
            loadingTask = nil
            cachedPort = port
            return port
        } catch {
            loadingTask = nil
            throw error
        }
    }
}

/// Lazy DEBUG bridge for the session Simulator's 44B recognition action.
///
/// App composition owns resource/database discovery. The cached value remains
/// the narrow Application port, so camera, Vision, Core ML, and SQLite values
/// never reach the UI model.
actor AppPilotIdentityRecognitionPortProxy: IdentityRecognitionPort {
    typealias Loader = @Sendable () async throws -> any IdentityRecognitionPort

    private let loader: Loader
    private var cachedPort: (any IdentityRecognitionPort)?
    private var loadingTask: Task<any IdentityRecognitionPort, Error>?

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    func recognizeCurrentVisitor() async throws -> RecognitionResult {
        do {
            try Task.checkCancellation()
            let port = try await loadPort()
            try Task.checkCancellation()
            let result = try await port.recognizeCurrentVisitor()
            try Task.checkCancellation()
            return result
        } catch let error as IdentityRecognitionError {
            guard !Task.isCancelled else { throw CancellationError() }
            throw error
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw PilotIdentityRecognitionError.failed
        }
    }

    private func loadPort() async throws -> any IdentityRecognitionPort {
        if let cachedPort { return cachedPort }
        if let loadingTask { return try await loadingTask.value }

        let task = Task<any IdentityRecognitionPort, Error> {
            try await loader()
        }
        loadingTask = task

        do {
            let port = try await task.value
            loadingTask = nil
            cachedPort = port
            return port
        } catch {
            loadingTask = nil
            throw error
        }
    }
}

/// Lazy DEBUG-Live bridge for the continuous visitor-presence loop.
/// Loading begins only when the ready Avatar asks for its first visitor.
actor AppVisitorPresenceMonitoringPortProxy: VisitorPresenceMonitoringPort {
    typealias Loader = @Sendable () async throws -> any VisitorPresenceMonitoringPort

    private let loader: Loader
    private var cachedPort: (any VisitorPresenceMonitoringPort)?
    private var loadingTask: Task<any VisitorPresenceMonitoringPort, Error>?

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    func waitForVisitor() async throws {
        try await loadPort().waitForVisitor()
    }

    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void
    ) async throws {
        try await loadPort().waitForVisitor(onGuidanceChange: onGuidanceChange)
    }

    func waitForDeparture() async throws {
        try await loadPort().waitForDeparture()
    }

    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool
    ) async throws {
        try await loadPort().waitForDeparture(
            allowsPersonChangeDetection: allowsPersonChangeDetection
        )
    }

    func waitForVisitor(
        onGuidanceChange: @escaping @Sendable (VisitorPresenceGuidance) async -> Void,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        try await loadPort().waitForVisitor(
            onGuidanceChange: onGuidanceChange,
            onFramesFlowing: onFramesFlowing
        )
    }

    func waitForDeparture(
        allowsPersonChangeDetection: @escaping @Sendable () async -> Bool,
        onFramesFlowing: @escaping @Sendable () async -> Void
    ) async throws {
        try await loadPort().waitForDeparture(
            allowsPersonChangeDetection: allowsPersonChangeDetection,
            onFramesFlowing: onFramesFlowing
        )
    }

    func stop() async {
        guard let cachedPort else { return }
        await cachedPort.stop()
    }

    private func loadPort() async throws -> any VisitorPresenceMonitoringPort {
        if let cachedPort { return cachedPort }
        if let loadingTask { return try await loadingTask.value }

        let task = Task<any VisitorPresenceMonitoringPort, Error> {
            try await loader()
        }
        loadingTask = task
        do {
            let port = try await task.value
            loadingTask = nil
            cachedPort = port
            return port
        } catch {
            loadingTask = nil
            throw error
        }
    }
}

/// One lazy Debug-Live bridge shared by conversational enrollment and the
/// subsequent local spoken-name lookup.
actor AppVisitorEnrollmentPortProxy:
    VisitorEnrollmentPort,
    VoiceMemberAddressRepository
{
    typealias Service = any VisitorEnrollmentPort & VoiceMemberAddressRepository
    typealias Loader = @Sendable () async throws -> Service

    private let loader: Loader
    private var cachedService: Service?
    private var loadingTask: Task<Service, Error>?

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    func begin(consentedAt: Date) async throws -> VisitorEnrollmentBeginResult {
        try await loadService().begin(consentedAt: consentedAt)
    }

    func complete(
        memberID: MemberID,
        address: VoiceMemberAddress,
        completedAt: Date
    ) async throws {
        try await loadService().complete(
            memberID: memberID,
            address: address,
            completedAt: completedAt
        )
    }

    func cancel() async {
        guard let cachedService else { return }
        await cachedService.cancel()
    }

    func address(for memberID: MemberID) async throws -> VoiceMemberAddress? {
        try await loadService().address(for: memberID)
    }

    private func loadService() async throws -> Service {
        if let cachedService { return cachedService }
        if let loadingTask { return try await loadingTask.value }

        let task = Task<Service, Error> { try await loader() }
        loadingTask = task
        do {
            let service = try await task.value
            loadingTask = nil
            cachedService = service
            return service
        } catch {
            loadingTask = nil
            throw error
        }
    }
}

/// Ensures recognition, enrollment, and address lookup use one in-memory
/// camera/model service while still sharing the same durable SQLite file with
/// the calibration tool.
actor AppCoreMLIdentityServiceLoader {
    typealias Loader = @Sendable () async throws -> CoreMLIdentityCalibrationService

    private let loader: Loader
    private var cachedService: CoreMLIdentityCalibrationService?
    private var loadingTask: Task<CoreMLIdentityCalibrationService, Error>?

    init(loader: @escaping Loader = {
        try await AppIdentityCalibrationComposition.loadProductionService(
            cameraStopGracePeriod: .seconds(2)
        )
    }) {
        self.loader = loader
    }

    func load() async throws -> CoreMLIdentityCalibrationService {
        if let cachedService { return cachedService }
        if let loadingTask { return try await loadingTask.value }

        let task = Task<CoreMLIdentityCalibrationService, Error> {
            try await loader()
        }
        loadingTask = task
        do {
            let service = try await task.value
            loadingTask = nil
            cachedService = service
            return service
        } catch {
            loadingTask = nil
            throw error
        }
    }
}

extension AppCoreMLIdentityServiceLoader: IdentityEnrollmentSummaryPort {
    func enrolledMemberCount() async throws -> Int {
        try await load().enrolledMemberCount()
    }
}

extension AppCoreMLIdentityServiceLoader: MemberMemoryProfileDirectory {
    func memberMemoryProfiles() async throws -> [MemberMemoryProfile] {
        try await load().memberMemoryProfiles()
    }
}

extension AppCoreMLIdentityServiceLoader: LocalMemberIdentityManagementPort {
    func updateSpokenLabel(
        for memberID: MemberID,
        address: VoiceMemberAddress
    ) async throws {
        try await load().updateSpokenLabel(for: memberID, address: address)
    }

    func updateMemberProfile(
        for memberID: MemberID,
        address: VoiceMemberAddress,
        details: MemberProfileDetails
    ) async throws {
        try await load().updateMemberProfile(
            for: memberID,
            address: address,
            details: details
        )
    }

    func deleteEnrolledMember(for memberID: MemberID) async throws {
        try await load().deleteEnrolledMember(for: memberID)
    }
}

/// App-only composition for the DEBUG calibration graph.
enum AppIdentityCalibrationComposition {
    static let databaseDirectoryName = "Lumi"
    static let databaseFileName = "IdentityCalibration.sqlite"
    static let cloudKitSyncStateFileName = "CloudKitAutoBackupState.json"
    static let memberMemoryDirectoryName = "MemberInteractionMemory"
    static let memberMemoryDatabaseFileName = "MemberInteractionMemory.sqlite"

#if DEBUG
    @MainActor
    static func makeModel(
        loader: @escaping AppIdentityCalibrationPortProxy.Loader
    ) -> DebugIdentityCalibrationModel {
        DebugIdentityCalibrationModel(
            port: AppIdentityCalibrationPortProxy(loader: loader)
        )
    }

    /// Production composition is shared by Mock Debug and Debug-Live.  The
    /// loader remains lazy so App launch never loads a model or opens SQLite.
    @MainActor
    static func makeModel() -> DebugIdentityCalibrationModel {
        makeModel(loader: productionLoader)
    }
#endif

    /// Pure path derivation used by the loader and by App tests.  It does not
    /// create directories or touch the filesystem.
    static func databaseURL(applicationSupportURL: URL) -> URL {
        applicationSupportURL
            .appendingPathComponent(databaseDirectoryName, isDirectory: true)
            .appendingPathComponent(databaseFileName, isDirectory: false)
    }

    static func cloudKitSyncStateURL(applicationSupportURL: URL) -> URL {
        applicationSupportURL
            .appendingPathComponent(databaseDirectoryName, isDirectory: true)
            .appendingPathComponent(cloudKitSyncStateFileName, isDirectory: false)
    }

    /// Pure path derivation for the independent interaction-memory store.
    /// Keeping this one level below `Lumi` gives backup exclusion a directory
    /// boundary that does not include the identity calibration database.
    static func memberMemoryDirectoryURL(applicationSupportURL: URL) -> URL {
        applicationSupportURL
            .appendingPathComponent(databaseDirectoryName, isDirectory: true)
            .appendingPathComponent(memberMemoryDirectoryName, isDirectory: true)
    }

    /// Pure path derivation for the independent interaction-memory SQLite DB.
    static func memberMemoryDatabaseURL(applicationSupportURL: URL) -> URL {
        memberMemoryDirectoryURL(applicationSupportURL: applicationSupportURL)
            .appendingPathComponent(memberMemoryDatabaseFileName, isDirectory: false)
    }

    /// Prepares the exact local directory chain needed by the calibration DB.
    ///
    /// The fresh iOS container may not contain Application Support yet, so
    /// each missing directory is created explicitly without asking Foundation
    /// to create unrelated intermediate paths.
    static func prepareDatabaseURL(
        applicationSupportURL: URL,
        fileManager: FileManager
    ) throws -> URL {
        if !fileManager.fileExists(atPath: applicationSupportURL.path) {
            try fileManager.createDirectory(
                at: applicationSupportURL,
                withIntermediateDirectories: false
            )
        }

        let derivedDatabaseURL = databaseURL(
            applicationSupportURL: applicationSupportURL
        )
        let databaseDirectoryURL = derivedDatabaseURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: databaseDirectoryURL.path) {
            try fileManager.createDirectory(
                at: databaseDirectoryURL,
                withIntermediateDirectories: false
            )
        }

        return derivedDatabaseURL
    }

    /// Prepares only the directory chain owned by interaction memory. The
    /// identity database remains outside this directory and keeps its current
    /// backup policy.
    static func prepareMemberMemoryDatabaseURL(
        applicationSupportURL: URL,
        fileManager: FileManager
    ) throws -> URL {
        if !fileManager.fileExists(atPath: applicationSupportURL.path) {
            try fileManager.createDirectory(
                at: applicationSupportURL,
                withIntermediateDirectories: true
            )
        }

        let lumiDirectoryURL = applicationSupportURL
            .appendingPathComponent(databaseDirectoryName, isDirectory: true)
        if !fileManager.fileExists(atPath: lumiDirectoryURL.path) {
            try fileManager.createDirectory(
                at: lumiDirectoryURL,
                withIntermediateDirectories: false
            )
        }

        let memberMemoryDirectoryURL = lumiDirectoryURL
            .appendingPathComponent(memberMemoryDirectoryName, isDirectory: true)
        if !fileManager.fileExists(atPath: memberMemoryDirectoryURL.path) {
            try fileManager.createDirectory(
                at: memberMemoryDirectoryURL,
                withIntermediateDirectories: false
            )
        }

        return memberMemoryDirectoryURL
            .appendingPathComponent(memberMemoryDatabaseFileName, isDirectory: false)
    }

    /// Builds the single concrete DEBUG identity graph used by either the
    /// calibration tool or the 44B session pilot. Callers keep this lazy.
    static func loadProductionService(
        cameraStopGracePeriod: Duration = .zero,
        identityMutationObserver: (@Sendable (MemberID, BackupMutationKind) async -> Void)? = nil
    ) async throws
        -> CoreMLIdentityCalibrationService
    {
        try Task.checkCancellation()

        // Resolve every bundled resource before creating a database directory.
        // Missing models therefore leave no partial calibration store behind.
        let resources = try AppIdentityModelResources.resolve(using: Bundle.main)
        guard let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw IdentityCalibrationError.failed
        }
        let derivedDatabaseURL = try prepareDatabaseURL(
            applicationSupportURL: applicationSupportURL,
            fileManager: .default
        )

        let service = try await CoreMLIdentityCalibrationFactory.load(
            sFaceModelURL: resources.sFaceModelURL,
            yuNetModelURL: resources.yuNetModelURL,
            faceMaskModelURL: resources.faceMaskModelURL,
            databaseURL: derivedDatabaseURL,
            cameraStopGracePeriod: cameraStopGracePeriod
        )
        if let identityMutationObserver {
            await service.setIdentityMutationObserver(identityMutationObserver)
        }
        return service
    }

    private static let productionLoader:
        AppIdentityCalibrationPortProxy.Loader = {
            try await loadProductionService()
        }
}

/// Session composition for live on-device identity recognition.
enum AppPilotIdentityRecognitionComposition {
#if DEBUG
    private static let validationLogger = Logger(
        subsystem: "com.curves.lumi", category: "recognition-v2-validation"
    )

    static func makeShadowEvaluator() -> any RecognitionShadowEvaluationPort {
        makeShadowEvaluator(
            validationTrial: validationTrial(environment: ProcessInfo.processInfo.environment),
            liveQueryCapture: nil
        )
    }

    static func makeShadowEvaluator(
        validationTrial requested: RecognitionValidationTrial?,
        liveQueryCapture: LiveQueryCaptureController?
    ) -> any RecognitionShadowEvaluationPort {
        var telemetry: any RecognitionShadowTelemetryPort =
            OSLogRecognitionShadowTelemetryAdapter()
        let trial = requested
        if let requested,
           let support = FileManager.default.urls(
               for: .applicationSupportDirectory, in: .userDomainMask
           ).first,
           let recorder = try? RecognitionValidationJSONLRecorder(
               directoryURL: support.appendingPathComponent("RecognitionValidation")
           ) {
            telemetry = CombinedRecognitionShadowTelemetry(ports: [telemetry, recorder])
            validationLogger.info(
                "event=validation-armed session=\(requested.session.sessionID, privacy: .public) trial=\(requested.trialID, privacy: .public) scenario=\(requested.scenario.rawValue, privacy: .public) truth=\(requested.groundTruthToken, privacy: .public) planned=\(requested.session.plannedEvents, privacy: .public)"
            )
        }
        if let liveQueryCapture {
            telemetry = CombinedRecognitionShadowTelemetry(
                ports: [telemetry, liveQueryCapture]
            )
        }
        return EvaluateRecognitionShadowUseCase(
            policy: LocalIdentityDecisionPolicy(
                configuration: .phase3Shadow
            ),
            telemetry: telemetry,
            validationTrial: trial
        )
    }

    static func makeLiveQueryCaptureController(
        validationTrial trial: RecognitionValidationTrial?,
        environment: [String: String]
    ) -> LiveQueryCaptureController? {
        guard environment["LUMI_LIVE_QUERY_CAPTURE_ENABLED"] == "1" else {
            return nil
        }
        guard let trial,
              let rawTarget = environment["LUMI_LIVE_QUERY_TARGET_VALID_QUERIES"],
              let target = Int(rawTarget),
              target == trial.session.plannedEvents,
              let support = FileManager.default.urls(
                  for: .applicationSupportDirectory, in: .userDomainMask
              ).first,
              let controller = try? LiveQueryCaptureController(
                  directoryURL: support.appendingPathComponent("RecognitionValidation"),
                  trial: trial,
                  targetValidQueries: target
              ) else {
            validationLogger.error("event=LIVE-QUERY-CAPTURE-NOT-ARMED")
            return nil
        }
        validationLogger.info(
            "event=LIVE-QUERY-CAPTURE-ARMED token=\(trial.groundTruthToken, privacy: .public) target=\(target)"
        )
        return controller
    }

    static func validationTrial(
        environment: [String: String]
    ) -> RecognitionValidationTrial? {
        guard environment["LUMI_VALIDATION_ENABLED"] == "1",
              let sessionID = environment["LUMI_VALIDATION_SESSION_ID"],
              let trialID = environment["LUMI_VALIDATION_TRIAL_ID"],
              let rawScenario = environment["LUMI_VALIDATION_SCENARIO"],
              let scenario = RecognitionValidationCondition(rawValue: rawScenario),
              let rawTruthToken = environment["LUMI_VALIDATION_GROUND_TRUTH_TOKEN"],
              let rawMap = environment["LUMI_VALIDATION_IDENTITY_MAP"],
              let rawGallerySize = environment["LUMI_VALIDATION_EXPECTED_GALLERY_SAMPLES"],
              let expectedGallerySamples = Int(rawGallerySize),
              let rawPlannedEvents = environment["LUMI_VALIDATION_PLANNED_EVENTS"],
              let plannedEvents = Int(rawPlannedEvents),
              let identityTokens = validationIdentityMap(rawMap)
        else { return nil }
        let truth: RecognitionValidationGroundTruth
        if rawTruthToken == "UNKNOWN" || rawTruthToken.hasPrefix("U") {
            truth = .unknown
        } else if let token = try? RecognitionValidationIdentityToken(
                      rawValue: rawTruthToken
                  ), let memberID = identityTokens[token] {
            truth = .known(memberID)
        } else {
            return nil
        }
        guard scenario != .unknownPerson || truth == .unknown else {
            return nil
        }
        guard let session = try? RecognitionValidationSession(
            sessionID: sessionID,
            deviceModel: UIDevice.current.model + " " + validationMachineIdentifier(),
            osVersion: UIDevice.current.systemVersion,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "unavailable",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
                as? String ?? "unavailable",
            modelIdentifier: CoreMLIdentityCalibrationService.validationModelIdentifier,
            expectedGallerySamples: expectedGallerySamples,
            notesCode: environment["LUMI_VALIDATION_NOTES_CODE"],
            startedAt: Date(), plannedEvents: plannedEvents
        ) else { return nil }
        return try? RecognitionValidationTrial(
            trialID: trialID, scenario: scenario, groundTruth: truth,
            identityTokens: identityTokens, session: session,
            groundTruthToken: rawTruthToken
        )
    }

    private static func validationIdentityMap(
        _ raw: String
    ) -> [RecognitionValidationIdentityToken: MemberID]? {
        let pairs = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard !pairs.isEmpty, pairs.count <= 100 else { return nil }
        var result: [RecognitionValidationIdentityToken: MemberID] = [:]
        for pair in pairs {
            let parts = pair.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let token = try? RecognitionValidationIdentityToken(
                      rawValue: String(parts[0])
                  ),
                  let memberID = try? MemberID(rawValue: String(parts[1])),
                  result[token] == nil else { return nil }
            result[token] = memberID
        }
        return result
    }

    private static func validationMachineIdentifier() -> String {
        var system = utsname()
        guard uname(&system) == 0 else { return "unavailable" }
        return withUnsafeBytes(of: system.machine) { bytes in
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            let raw = String(decoding: bytes.prefix(end), as: UTF8.self)
            return raw.replacingOccurrences(of: ",", with: "-")
        }
    }
#endif

    /// Live bridge: a safe enrollment identifier may be spoken as a temporary
    /// address until the member system supplies a name.
    /// Invalid/free-form identifiers remain anonymous.
    static func voiceMemberAddress(
        for memberID: MemberID
    ) -> VoiceMemberAddress? {
        try? VoiceMemberAddress(spokenLabel: memberID.rawValue)
    }

    static func makePort(
        loader: @escaping AppPilotIdentityRecognitionPortProxy.Loader
    ) -> any IdentityRecognitionPort {
        AppPilotIdentityRecognitionPortProxy(loader: loader)
    }

#if DEBUG
    static func makePort() -> any IdentityRecognitionPort {
        let shadowEvaluator = makeShadowEvaluator()
        return makePort {
            let service = try await AppIdentityCalibrationComposition
                .loadProductionService()
            return PilotIdentityRecognitionAdapter(
                source: service,
                shadowEvaluator: shadowEvaluator
            )
        }
    }
#endif
}

#endif
