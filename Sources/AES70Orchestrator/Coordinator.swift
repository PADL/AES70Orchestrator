//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an 'AS IS' BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import AES70OrchestratorClient
import Logging
@_spi(SwiftOCAPrivate) import SwiftOCA
import SwiftOCADevice

let PADLCompanyID = OcaOrganizationID((0x0A, 0xE9, 0x1B))

public let OcaCoordinatorONo = OcaONo(1024)
// locally created objects must use object numbers below this to avoid conflicting with device
// object numbers
let ReservedONoLimit = OcaMaximumReservedONo
// FIXME: in order to not conflict with device ONo space we are going to use the reserved ONos
let ProfilesContainerONo = OcaONo(1025)
let ProfileProxiesContainerONo = OcaONo(1026)
// per-schema blocks start at ProfileProxiesContainerONo + 1, with 2 blocks per schema
// (one for profiles, one for proxies), so the profile ONo range starts after those
let MaxProfiles = OcaONo(256)

/// Errors thrown by the orchestrator during profile management, device binding, and schema parsing.
public enum OcaCoordinatorError: Error {
  case profileONoAllocationExhausted
  case profileSchemaNotFound
  case profileNotFound
  case profileAlreadyExists
  case profileAlreadyBound
  case profileNotBound
  case profileAutomaticallyBound
  case deviceIndexExhausted
  case deviceIndexInvalid
  case persistenceError
  case schemaParseError(String)
}

/// Holds the per-schema profile and proxy block containers, along with device index tracking.
@OcaDevice
final class _SchemaEntry {
  let profiles: SwiftOCADevice.OcaBlock<OcaProfile>
  let proxies: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>
  var nextProfileIndex: OcaONo = 1
  var deviceIndices = [SwiftOCA.OcaConnectionBroker.DeviceIdentifier: Set<OcaONo>]()

  init(
    schema: OcaProfileSchema,
    index: Int,
    schemaCount: OcaONo,
    device: OcaDevice,
    profilesBlock: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>,
    profileProxiesBlock: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>
  ) async throws {
    let profilesONo = ProfileProxiesContainerONo + 1 + OcaONo(index)
    let proxiesONo = ProfileProxiesContainerONo + 1 + schemaCount + OcaONo(index)
    profiles = try await .init(
      objectNumber: profilesONo,
      lockable: false,
      role: schema.name,
      deviceDelegate: device,
      addToRootBlock: false
    )
    proxies = try await .init(
      objectNumber: proxiesONo,
      lockable: false,
      role: schema.name,
      deviceDelegate: device,
      addToRootBlock: false
    )
    try await profilesBlock.add(actionObject: profiles)
    try await profileProxiesBlock.add(actionObject: proxies)
  }

  func allocateProfileIndex() -> OcaONo {
    let index = nextProfileIndex
    nextProfileIndex += 1
    return index
  }
}

/// The central coordinator that manages profile lifecycle, device discovery, and binding.
/// It exposes an OCA manager interface and orchestrates connections between local proxy
/// objects and remote device objects according to the configured device schema.
@OcaDevice
@OcaDeviceClass
public final class OcaCoordinator: SwiftOCADevice.OcaManager, Sendable, OcaDeviceEventDelegate {
  override public class var classID: OcaClassID { OcaClassID(
    parent: super.classID,
    authority: PADLCompanyID,
    1
  ) }

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.1"),
    getMethodID: OcaMethodID("3.1")
  )
  public var currentDeviceIdentifiers = [OcaString]()

  @OcaDeviceProperty(
    propertyID: OcaPropertyID("3.2"),
    getMethodID: OcaMethodID("3.12")
  )
  public var mostRecentEventTime = OcaTime()

  private let events: AsyncStream<SwiftOCA.OcaEvent>

  public private(set) var persistenceURL: URL?
  public func setPersistenceURL(_ url: URL?) { persistenceURL = url }

  var device: OcaDevice {
    get throws {
      guard let device = deviceDelegate else { throw Ocp1Error.status(.deviceError) }
      return device
    }
  }

  nonisolated let logger: Logger

  private let connectionBroker: SwiftOCA.OcaConnectionBroker
  private let deviceSchema: OcaDeviceSchema

  private let _profilesBlock: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>
  private let _profileProxiesBlock: SwiftOCADevice.OcaBlock<SwiftOCADevice.OcaRoot>
  private(set) var _schemaEntries = [String: _SchemaEntry]()
  private var _nextProfileONo: OcaONo = 0
  private var _brokerEventTask: Task<(), Never>?
  private var _eventMonitorTask: Task<(), Never>?
  private let _eventsContinuation: AsyncStream<SwiftOCA.OcaEvent>.Continuation

  private func _schemaEntry(for schemaName: String) throws -> _SchemaEntry {
    guard let entry = _schemaEntries[schemaName] else {
      throw OcaCoordinatorError.profileSchemaNotFound
    }
    return entry
  }

  private var _profileONoLimit: OcaONo {
    min(_profileONoBase + MaxProfiles, ReservedONoLimit)
  }

  private var _profileONoBase: OcaONo = 0

  private func _allocateProfileONo() throws -> OcaONo {
    let oNo = _nextProfileONo
    guard oNo < _profileONoLimit else {
      throw OcaCoordinatorError.profileONoAllocationExhausted
    }
    _nextProfileONo += 1
    return oNo
  }

  /// Allocate an object number for a locally created object that does not have a
  /// `localObjectNumber` defined in the schema. These are allocated from the same
  /// profile ONo range to ensure they remain below `ReservedONoLimit`.
  func allocateLocalONo() throws -> OcaONo {
    try _allocateProfileONo()
  }

  @OcaDevice
  public init(
    connectionBroker: SwiftOCA.OcaConnectionBroker,
    deviceSchema: OcaDeviceSchema,
    deviceDelegate: OcaDevice? = nil,
    logger: Logger = Logger(label: "com.padl.AES70Orchestrator")
  ) async throws {
    self.deviceSchema = deviceSchema
    self.connectionBroker = connectionBroker
    self.logger = logger
    let (stream, continuation) = AsyncStream<SwiftOCA.OcaEvent>.makeStream(
      bufferingPolicy: .bufferingNewest(1)
    )
    events = stream
    _eventsContinuation = continuation
    _profilesBlock = try await .init(
      objectNumber: ProfilesContainerONo,
      lockable: false,
      role: "Profiles",
      deviceDelegate: deviceDelegate,
      addToRootBlock: true
    )
    _profileProxiesBlock = try await .init(
      objectNumber: ProfileProxiesContainerONo,
      lockable: false,
      role: "Profile Proxies",
      deviceDelegate: deviceDelegate,
      addToRootBlock: true
    )
    try await super.init(
      objectNumber: OcaCoordinatorONo,
      role: "Profile Manager",
      deviceDelegate: deviceDelegate
    )
    let device = try device
    let schemaCount = OcaONo(deviceSchema.profileSchemas.count)
    let deviceManager: SwiftOCADevice.OcaRoot = await device.deviceManager
    for (index, schema) in deviceSchema.profileSchemas.enumerated() {
      try await schema.validatePropertyIDs(deviceManager: deviceManager)
      _schemaEntries[schema.name] = try await _SchemaEntry(
        schema: schema,
        index: index,
        schemaCount: schemaCount,
        device: device,
        profilesBlock: _profilesBlock,
        profileProxiesBlock: _profileProxiesBlock
      )
    }
    let baseONo = ProfileProxiesContainerONo + 1 + schemaCount * 2
    _profileONoBase = baseONo
    _nextProfileONo = baseONo
    await device.setEventDelegate(self)
    _startEventMonitor()
    try await _ensureAutobindProfiles()
    logger.debug("Coordinator initialized with schemas: \(deviceSchema.profileSchemas.map(\.name))")
  }

  @OcaDevice
  public convenience init(
    connectionOptions: OcaConnectionOptions = .init(),
    serviceTypes: Set<OcaNetworkAdvertisingServiceType>? = nil,
    deviceSchema: OcaDeviceSchema,
    deviceDelegate: OcaDevice? = nil,
    logger: Logger = Logger(label: "com.padl.AES70Orchestrator")
  ) async throws {
    let broker = await OcaConnectionBroker(
      connectionOptions: connectionOptions,
      serviceTypes: serviceTypes,
      deviceModels: deviceSchema.models
    )
    try await self.init(
      connectionBroker: broker,
      deviceSchema: deviceSchema,
      deviceDelegate: deviceDelegate,
      logger: logger
    )
    _brokerEventTask = Task { [weak self] in
      guard let self else { return }
      for await event in await broker.events {
        await handleConnectionBrokerEvent(event)
      }
    }
  }

  public required init(from decoder: Decoder) throws {
    fatalError("not supported")
  }

  public required init(
    objectNumber: OcaONo? = nil,
    lockable: OcaBoolean = true,
    role: OcaString? = nil,
    deviceDelegate: OcaDevice? = nil,
    addToRootBlock: Bool = true
  ) async throws {
    fatalError("not supported")
  }

  deinit {
    _brokerEventTask?.cancel()
    _eventMonitorTask?.cancel()
    _eventsContinuation.finish()
  }

  private func _startEventMonitor(
    debounceInterval: Duration = .seconds(1)
  ) {
    _eventMonitorTask?.cancel()
    _eventMonitorTask = Task { [weak self] in
      guard let self else { return }
      for await _ in events.debounce(for: debounceInterval) {
        mostRecentEventTime = .now
        if let persistenceURL {
          do {
            try await export(to: persistenceURL)
          } catch {
            logger.warning("Event monitor: failed to save: \(error)")
          }
        }
      }
    }
  }

  private func _onDeviceAddedOrUpdated(
    _ deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async {
    if !currentDeviceIdentifiers.contains(deviceIdentifier.id) {
      currentDeviceIdentifiers.append(deviceIdentifier.id)
    }
    for entry in _schemaEntries.values {
      for profile in entry.profiles.actionObjects {
        if profile.isAutomaticallyBound,
           profile.deviceIndices[deviceIdentifier] == nil
        {
          try? _bindProfile(profile, to: deviceIdentifier)
        }
        guard profile.deviceIndices[deviceIdentifier] != nil else { continue }
        guard profile.remoteObjectCount(for: deviceIdentifier) == 0 else { continue }
        await _activateProfile(profile, to: deviceIdentifier)
      }
    }
  }

  private func _onDeviceRemoved(
    _ deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async {
    for entry in _schemaEntries.values {
      for profile in entry.profiles.actionObjects {
        guard profile.deviceIndices[deviceIdentifier] != nil else { continue }
        await _deactivateProfile(profile, from: deviceIdentifier)
        profile.forgetRemoteObjects(for: deviceIdentifier)
        if profile.isAutomaticallyBound {
          try? await _unbindProfile(profile, from: deviceIdentifier)
        }
      }
    }
    currentDeviceIdentifiers.removeAll { $0 == deviceIdentifier.id }
  }

  public func handleConnectionBrokerEvent(
    _ event: SwiftOCA.OcaConnectionBroker.Event
  ) async {
    switch event.eventType {
    case .deviceAdded, .deviceUpdated:
      logger.debug(
        "Device \(event.eventType == .deviceAdded ? "added" : "updated"): \(event.deviceIdentifier)"
      )
      await _onDeviceAddedOrUpdated(event.deviceIdentifier)
    case .deviceRemoved:
      logger.debug("Device removed: \(event.deviceIdentifier)")
      await _onDeviceRemoved(event.deviceIdentifier)
    default:
      break
    }
  }

  public func onEvent(_ event: SwiftOCA.OcaEvent, parameters: OcaEventParameters) async {
    // SwiftOCA now delivers event parameters lazily encoded; decode once.
    guard let encoded = try? parameters.encoded else { return }
    if event.emitterONo == objectNumber,
       let eventData = try? OcaPropertyChangedEventData<Data>(data: encoded),
       eventData.propertyID == OcaPropertyID("3.2")
    {
      return
    }
    logger.trace("onEvent: emitterONo=\(event.emitterONo.oNoString), eventID=\(event.eventID)")
    for entry in _schemaEntries.values {
      for profile in entry.profiles.actionObjects {
        await profile.handleLocalEvent(event, parameters: encoded)
      }
    }
    _eventsContinuation.yield(event)
  }

  public func onControllerExpiry(_ controller: any SwiftOCADevice.OcaController) async {}

  var paramSetInitialSync: Bool {
    deviceSchema.paramSetInitialSync
  }

  func profileSchema(named name: String) throws -> OcaProfileSchema {
    guard let schema = deviceSchema.profileSchemas.first(where: { $0.name == name }) else {
      throw OcaCoordinatorError.profileSchemaNotFound
    }
    return schema
  }

  /// Create a profile for a manually-managed schema. Profiles for `autobind`
  /// schemas are created and managed automatically and cannot be added this way.
  @discardableResult
  public func addProfile(
    schema: String,
    name: String? = nil,
    uuid: UUID? = nil
  ) async throws -> OcaONo {
    guard try !profileSchema(named: schema).autobind else {
      throw OcaCoordinatorError.profileAutomaticallyBound
    }
    return try await _addProfile(schema: schema, name: name, uuid: uuid)
  }

  @discardableResult
  func _addProfile(
    schema: String,
    name: String? = nil,
    uuid: UUID? = nil,
    allowDuplicateName: Bool = false
  ) async throws -> OcaONo {
    let entry = try _schemaEntry(for: schema)
    if !allowDuplicateName, let name, entry.profiles.actionObjects.contains(where: { $0.label == name }) {
      throw OcaCoordinatorError.profileAlreadyExists
    }
    if let uuid, (try? findProfile(uuid: uuid)) != nil {
      throw OcaCoordinatorError.profileAlreadyExists
    }
    let profile = try await OcaProfile(
      role: uuid ?? UUID(),
      objectNumber: _allocateProfileONo(),
      proxyBlockObjectNumber: _allocateProfileONo(),
      profileIndex: entry.allocateProfileIndex(),
      schema: schema,
      name: name,
      entry: entry,
      coordinator: self
    )
    logger.debug("Added \(profile)")
    return profile.objectNumber
  }

  /// Ensure every `autobind` schema has its single automatically-bound profile.
  /// Called after initialization and after importing state. Idempotent: a schema
  /// that already has a profile is left untouched.
  func _ensureAutobindProfiles() async throws {
    for schema in deviceSchema.profileSchemas where schema.autobind {
      let entry = try _schemaEntry(for: schema.name)
      guard entry.profiles.actionObjects.isEmpty else { continue }
      // reuse the zero-UUID mechanism: a profile with the automatic-binding UUID
      // is bound to every discovered device (see OcaProfile.isAutomaticallyBound)
      _ = try await _addProfile(schema: schema.name, uuid: OcaProfile.automaticBindingUUID)
      logger.debug("Created automatically-bound profile for schema \(schema.name)")
    }
  }

  /// Delete every profile across all schemas, unbinding and deregistering their
  /// local objects. Used by `import(clearExisting:)` for replace-all semantics.
  func _deleteAllProfiles() async throws {
    for entry in _schemaEntries.values {
      for profile in Array(entry.profiles.actionObjects) {
        try await _deleteProfile(profile)
      }
    }
  }

  func _findProfile(oNo: OcaONo) throws -> OcaProfile {
    for entry in _schemaEntries.values {
      if let profile = entry.profiles.actionObjects
        .first(where: { $0.objectNumber == oNo })
      {
        return profile
      }
    }
    throw OcaCoordinatorError.profileNotFound
  }

  // MARK: - Profile relations

  /// Every profile, across all schemas, currently bound to `deviceIdentifier`.
  public func profiles(
    boundTo deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) -> [OcaProfile] {
    _schemaEntries.values
      .flatMap { $0.profiles.actionObjects }
      .filter { $0.deviceIndices[deviceIdentifier] != nil }
      .sorted { $0.objectNumber < $1.objectNumber }
  }

  /// `profile` together with every profile that shares a bound device with it.
  ///
  /// Profiles are related through the devices they are bound to: given a profile
  /// bound to devices *D*, the related set is every profile bound to any device
  /// in *D*. This is schema-agnostic — it is the general form of "this profile
  /// and everything else configured on the same hardware".
  ///
  /// When `transitive` is `false` (the default) the relation is followed one hop
  /// from `profile` only. When `true` it is followed to closure, so profiles
  /// reachable through a shared device of a *related* profile are also included.
  ///
  /// The result is ordered by object number and always contains `profile`.
  public func profiles(
    relatedTo profile: OcaProfile,
    transitive: Bool = false
  ) -> [OcaProfile] {
    var selected = [OcaONo: OcaProfile]()
    var visitedDevices = Set<SwiftOCA.OcaConnectionBroker.DeviceIdentifier>()
    var pending = [profile]

    while !pending.isEmpty {
      let next = pending.removeFirst()
      guard selected.updateValue(next, forKey: next.objectNumber) == nil else { continue }
      // without `transitive`, only the seed profile's devices are expanded
      guard transitive || next.objectNumber == profile.objectNumber else { continue }
      for deviceIdentifier in next.deviceIndices.keys
        where visitedDevices.insert(deviceIdentifier).inserted
      {
        pending.append(contentsOf: profiles(boundTo: deviceIdentifier))
      }
    }

    return selected.values.sorted { $0.objectNumber < $1.objectNumber }
  }

  private func _allocateDeviceIndex(
    entry: _SchemaEntry,
    for deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier,
    requestedIndex: OcaONo?,
    maxInstances: Int
  ) throws -> OcaONo {
    let used = entry.deviceIndices[deviceIdentifier, default: []]
    if let requestedIndex {
      guard requestedIndex < OcaONo(maxInstances) else {
        throw OcaCoordinatorError.deviceIndexInvalid
      }
      guard !used.contains(requestedIndex) else {
        throw OcaCoordinatorError.deviceIndexExhausted
      }
      entry.deviceIndices[deviceIdentifier, default: []].insert(requestedIndex)
      return requestedIndex
    }
    for index in OcaONo(0)..<OcaONo(maxInstances) {
      if !used.contains(index) {
        entry.deviceIndices[deviceIdentifier, default: []].insert(index)
        return index
      }
    }
    throw OcaCoordinatorError.deviceIndexExhausted
  }

  private func _releaseDeviceIndex(
    entry: _SchemaEntry,
    _ index: OcaONo,
    for deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) {
    entry.deviceIndices[deviceIdentifier]?.remove(index)
    if entry.deviceIndices[deviceIdentifier]?.isEmpty == true {
      entry.deviceIndices.removeValue(forKey: deviceIdentifier)
    }
  }

  private func _connection(
    for deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async throws -> OcaConnection {
    try await connectionBroker
      .withDeviceConnection(deviceIdentifier) { @Sendable connection in connection }
  }

  func _bindProfile(
    _ profile: OcaProfile,
    to deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier,
    deviceIndex: OcaONo? = nil
  ) throws {
    guard profile.deviceIndices[deviceIdentifier] == nil else {
      throw OcaCoordinatorError.profileAlreadyBound
    }
    let maxInstances = try profile.profileSchema.blocks.map { try $0.remoteObjectCount }.min() ?? 0
    let index = try _allocateDeviceIndex(
      entry: _schemaEntry(for: profile.schema),
      for: deviceIdentifier, requestedIndex: deviceIndex, maxInstances: maxInstances
    )
    profile.bindDevice(deviceIdentifier, index: index)
    logger.debug("Bound \(profile) to \(deviceIdentifier) at index \(index)")
  }

  public func bindProfile(
    _ profile: OcaProfile,
    to deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier,
    deviceIndex: OcaONo? = nil
  ) async throws {
    guard !profile.isAutomaticallyBound else {
      throw OcaCoordinatorError.profileAutomaticallyBound
    }
    try _bindProfile(profile, to: deviceIdentifier, deviceIndex: deviceIndex)
    // Activate immediately if the device is already connected, so that the
    // caller can use the proxy objects without polling.
    if profile.remoteObjectCount(for: deviceIdentifier) == 0 {
      await _activateProfile(profile, to: deviceIdentifier)
    }
  }

  private func _unbindProfile(
    _ profile: OcaProfile,
    from deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async throws {
    let entry = try _schemaEntry(for: profile.schema)
    guard let index = profile.deviceIndices[deviceIdentifier] else {
      throw OcaCoordinatorError.profileNotBound
    }
    await _deactivateProfile(profile, from: deviceIdentifier)
    _releaseDeviceIndex(entry: entry, index, for: deviceIdentifier)
    profile.unbindDevice(deviceIdentifier)
    logger.debug("Unbound \(profile) from \(deviceIdentifier)")
  }

  public func unbindProfile(
    _ profile: OcaProfile,
    from deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async throws {
    guard !profile.isAutomaticallyBound else {
      throw OcaCoordinatorError.profileAutomaticallyBound
    }
    try await _unbindProfile(profile, from: deviceIdentifier)
  }

  func _activateProfile(
    _ profile: OcaProfile,
    to deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async {
    guard let index = profile.deviceIndices[deviceIdentifier] else { return }
    logger.trace("Activating \(profile) for \(deviceIdentifier)")
    do {
      try await connectionBroker.connect(device: deviceIdentifier)
      let connection = try await _connection(for: deviceIdentifier)
      let schema = try profile.profileSchema
      logger.debug(
        "activate: profileONo=\(profile.objectNumber.oNoString) schema=\(profile.schemaName) device=\(deviceIdentifier.id) index=\(index) blocks=\(schema.blocks.map(\.role))"
      )
      do {
        profile.activatingDevices.insert(deviceIdentifier)
        defer { profile.activatingDevices.remove(deviceIdentifier) }

        // try applying all blocks as a single param-set blob first
        var usedWholeProfile = false
        if paramSetInitialSync, schema.blocks.count > 1 {
          usedWholeProfile = try await profile.bindAllRemoteObjects(
            to: deviceIdentifier, deviceIndex: index,
            connection: connection
          )
        }

        if !usedWholeProfile {
          for block in schema.blocks {
            try await profile.bindRemoteObjects(
              to: deviceIdentifier, deviceIndex: index,
              connection: connection, schema: block
            )
          }
        }
        try await profile.bindDeviceManager(to: deviceIdentifier, connection: connection)

        logger.trace("Activated \(profile) for \(deviceIdentifier)")
      } catch {
        logger.warning("Failed to activate \(profile) for \(deviceIdentifier): \(error)")
        await profile.unbindAllRemoteObjects(from: deviceIdentifier)
      }
    } catch {
      logger.warning("Failed to connect to \(deviceIdentifier) for activation: \(error)")
    }
  }

  private func _deactivateProfile(
    _ profile: OcaProfile,
    from deviceIdentifier: SwiftOCA.OcaConnectionBroker.DeviceIdentifier
  ) async {
    guard profile.deviceIndices[deviceIdentifier] != nil else { return }
    logger.trace("Deactivating \(profile) from \(deviceIdentifier)")
    await profile.unbindAllRemoteObjects(from: deviceIdentifier)
    logger.trace("Deactivated \(profile) from \(deviceIdentifier)")
  }

  private func _deleteProfile(_ profile: OcaProfile) async throws {
    let entry = try _schemaEntry(for: profile.schema)
    for (deviceIdentifier, _) in profile.deviceIndices {
      try? await _unbindProfile(profile, from: deviceIdentifier)
    }
    try await profile.deleteLocalObjects()
    if let proxyBlock = profile.proxyBlock {
      try await entry.proxies.delete(actionObject: proxyBlock)
      try await device.deregister(objectNumber: proxyBlock.objectNumber)
      profile.proxyBlock = nil
    }
    try await entry.profiles.delete(actionObject: profile)
    logger.debug("Deleted \(profile)")
  }

  public func deleteProfile(uuid: UUID) async throws {
    try await _deleteProfile(findProfile(uuid: uuid))
  }

  public func deleteProfile(named name: String, schema: String) async throws {
    try await _deleteProfile(findProfile(named: name, schema: schema))
  }

  public func findProfile(named name: String, schema: String) throws -> OcaProfile {
    let entry = try _schemaEntry(for: schema)
    guard let profile = entry.profiles.actionObjects.first(where: { $0.label == name }) else {
      throw OcaCoordinatorError.profileNotFound
    }
    return profile
  }

  public func findProfile(uuid: UUID) throws -> OcaProfile {
    for entry in _schemaEntries.values {
      if let profile = entry.profiles.actionObjects.first(where: { $0.uuid == uuid }) {
        return profile
      }
    }
    throw OcaCoordinatorError.profileNotFound
  }

  // MARK: - OCP.1 command handling

  typealias AddProfileParameters =
    AES70OrchestratorClient.OcaCoordinator.AddProfileParameters
  typealias BindProfileParameters =
    AES70OrchestratorClient.OcaCoordinator.BindProfileParameters
  typealias UnbindProfileParameters =
    AES70OrchestratorClient.OcaCoordinator.UnbindProfileParameters
  typealias FindOrDeleteProfileByNameParameters =
    AES70OrchestratorClient.OcaCoordinator.FindOrDeleteProfileByNameParameters
  typealias ExportRelatedProfilesParameters =
    AES70OrchestratorClient.OcaCoordinator.ExportRelatedProfilesParameters
  typealias ImportProfilesParameters =
    AES70OrchestratorClient.OcaCoordinator.ImportProfilesParameters

  private static func _mapError(_ error: OcaCoordinatorError) -> OcaStatus {
    switch error {
    case .profileAlreadyExists, .profileAlreadyBound, .profileAutomaticallyBound:
      .invalidRequest
    case .profileNotFound, .profileNotBound, .profileSchemaNotFound:
      .parameterError
    case .profileONoAllocationExhausted, .deviceIndexExhausted:
      .processingFailed
    case .deviceIndexInvalid:
      .parameterOutOfRange
    case .persistenceError, .schemaParseError:
      .deviceError
    }
  }

  override public func handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    do {
      return try await _handleCommand(command, from: controller)
    } catch let error as OcaCoordinatorError {
      throw Ocp1Error.status(Self._mapError(error))
    }
  }

  private func _handleCommand(
    _ command: Ocp1Command,
    from controller: any OcaController
  ) async throws -> Ocp1Response {
    switch command.methodID {
    case OcaMethodID("3.2"): // AddProfile(schema, name?) → ONo
      let params: AddProfileParameters = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      let oNo = try await addProfile(schema: params.schema, name: params.name)
      return try controller.encodeResponse(oNo)
    case OcaMethodID("3.3"): // BindProfile(oNo, deviceId, index)
      let params: BindProfileParameters = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      guard let deviceIdentifier = OcaConnectionBroker.DeviceIdentifier(params.deviceIdentifier)
      else {
        throw Ocp1Error.status(.parameterError)
      }
      try await bindProfile(
        _findProfile(oNo: params.profileONo),
        to: deviceIdentifier,
        deviceIndex: params.deviceIndex ==
          AES70OrchestratorClient.OcaCoordinator.AutoDeviceIndex
          ? nil : OcaONo(params.deviceIndex)
      )
      return Ocp1Response()
    case OcaMethodID("3.4"): // UnbindProfile(oNo, deviceId)
      let params: UnbindProfileParameters = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      guard let deviceIdentifier = OcaConnectionBroker.DeviceIdentifier(params.deviceIdentifier)
      else {
        throw Ocp1Error.status(.parameterError)
      }
      try await unbindProfile(_findProfile(oNo: params.profileONo), from: deviceIdentifier)
      return Ocp1Response()
    case OcaMethodID("3.5"): // DeleteProfileByName(name, schema)
      let params: FindOrDeleteProfileByNameParameters = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      try await deleteProfile(named: params.name, schema: params.schema)
      return Ocp1Response()
    case OcaMethodID("3.6"): // DeleteProfileByUUID(uuid)
      let uuid: OcaString = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      guard let uuid = UUID(uuidString: uuid) else {
        throw Ocp1Error.status(.parameterError)
      }
      try await deleteProfile(uuid: uuid)
      return Ocp1Response()
    case OcaMethodID("3.7"): // FindProfileByName(name, schema) → ONo
      let params: FindOrDeleteProfileByNameParameters = try decodeCommand(command)
      try await ensureReadable(by: controller, command: command)
      return try controller.encodeResponse(findProfile(named: params.name, schema: params.schema).objectNumber)
    case OcaMethodID("3.8"): // FindProfileByUUID(uuid) → ONo
      let uuid: OcaString = try decodeCommand(command)
      try await ensureReadable(by: controller, command: command)
      guard let uuid = UUID(uuidString: uuid) else {
        throw Ocp1Error.status(.parameterError)
      }
      return try controller.encodeResponse(findProfile(uuid: uuid).objectNumber)
    case OcaMethodID("3.11"): // DeleteProfileByONo(oNo)
      let oNo: OcaONo = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      try await _deleteProfile(_findProfile(oNo: oNo))
      return Ocp1Response()
    case OcaMethodID("3.9"): // Export() → OcaLongBlob
      try decodeNullCommand(command)
      try await ensureReadable(by: controller, command: command)
      return try await controller.encodeResponse(export())
    case OcaMethodID("3.10"): // Import(OcaLongBlob)
      let blob: OcaLongBlob = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      try await `import`(from: blob)
      return Ocp1Response()
    case OcaMethodID("3.13"): // ExportRelatedProfiles(uuid, transitive) → OcaLongBlob
      let params: ExportRelatedProfilesParameters = try decodeCommand(command)
      try await ensureReadable(by: controller, command: command)
      guard let uuid = UUID(uuidString: params.uuid) else {
        throw Ocp1Error.status(.parameterError)
      }
      return try await controller.encodeResponse(export(
        relatedTo: findProfile(uuid: uuid),
        transitive: params.transitive
      ))
    case OcaMethodID("3.14"): // ImportProfiles(blob, clearExisting)
      let params: ImportProfilesParameters = try decodeCommand(command)
      try await ensureWritable(by: controller, command: command)
      try await `import`(from: params.blob, clearExisting: params.clearExisting)
      return Ocp1Response()
    default:
      return try await super.handleCommand(command, from: controller)
    }
  }
}
