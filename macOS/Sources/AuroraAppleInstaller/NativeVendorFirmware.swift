#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import RecoveryAccountCore

  struct NativeVendorFirmware: Sendable {
    struct Receipt: Codable, Equatable, Sendable {
      let plan: String
      let groupUUID: String
      let espUUID: String
      let sourceBinding: String
      let files: [String: NativeStubFileIdentity]
      let installerData: [String: NativeStubFileIdentity]
      /// User-visible warning when speaker tuning was not packaged. Optional
      /// so existing receipts without it decode cleanly.
      let audioTuningWarning: String?

      init(
        plan: String,
        groupUUID: String,
        espUUID: String,
        sourceBinding: String,
        files: [String: NativeStubFileIdentity],
        installerData: [String: NativeStubFileIdentity],
        audioTuningWarning: String? = nil
      ) {
        self.plan = plan
        self.groupUUID = groupUUID
        self.espUUID = espUUID
        self.sourceBinding = sourceBinding
        self.files = files
        self.installerData = installerData
        self.audioTuningWarning = audioTuningWarning
      }
    }
    struct RemotePrefetch: Sendable {
      let board: String?
      let stubWiFi: Task<NativeSystemWiFiFirmware.Extracted?, any Error>
      let ispANE: Task<NativeISPANEInputs.Extracted?, any Error>
      let displayCal: Task<NativeDisplayCalibrationInputs.Extracted?, any Error>
      let audioTuning:
        Task<(tuning: NativeAudioTuningInputs.CollectionResult, build: String?), any Error>

      func cancel() {
        stubWiFi.cancel()
        ispANE.cancel()
        displayCal.cancel()
        audioTuning.cancel()
      }

      func cancelAndDrain() async {
        cancel()
        _ = try? await stubWiFi.value
        _ = try? await ispANE.value
        _ = try? await displayCal.value
        _ = try? await audioTuning.value
      }
    }
    let package: ImportedEngineHandoffPackage
    let approved: ValidatedEnginePlan
    let plan: NativeStubFilePlan
    let peripherals: PreparedNativePeripheralInputs?
    var owner: uid_t = 0
    var environment: NativeHandoffEnvironment = .live
    var disks: NativeAPFSPlatform = .live
    var ambientLight: @Sendable () throws -> Data? = { try NativeAmbientLightInputs.live() }
    var openImage: @Sendable (URL, URL) throws -> NativeFirmwareMountedImage = {
      try NativeFirmwareMountedImage.open(image: $0, parent: $1)
    }
    var factoryFiles: @Sendable (String) throws -> [String: Data] = {
      try NativeFactoryCalibrationInput.snapshot(storeIdentifier: $0)
    }
    var admitESPFilesystem: @Sendable (Int32) throws -> Void = NativeESPFileStore.requireFAT
    var wifiBoard: @Sendable () throws -> String? = { try NativeSystemWiFiFirmware.board() }
    /// This board's Wi-Fi files from the stub restore image's System volume:
    /// (owner, stub source, machine, board, working directory). Nil only when
    /// the stub's image is not one the sealed range recipes cover.
    typealias StubWiFi =
      @Sendable (uid_t, URL, String, String, URL) async throws ->
      NativeSystemWiFiFirmware.Extracted?
    var stubWiFi: StubWiFi = {
      try await NativeSystemWiFiFirmware.stub(
        source: $1, machine: $2, board: $3, owner: $0, workingDirectory: $4)
    }
    /// This Mac's camera ANE networks (`ispane.afpp`) from the stub restore
    /// image's System volume: (owner, stub source, machine, working directory).
    /// Nil when the image or board carries no camera ANE networks.
    typealias StubISPANE =
      @Sendable (uid_t, URL, String, URL) async throws -> NativeISPANEInputs.Extracted?
    var stubISPANE: StubISPANE = {
      try await NativeISPANEInputs.stub(
        source: $1, machine: $2, owner: $0, workingDirectory: $3)
    }
    /// This Mac's per-model display calibration tables
    /// (`System/Library/Display/<Model>/*.bin`) from the stub restore image's
    /// System volume: (owner, stub source, machine, working directory). Nil
    /// when the image or board carries no built-in display tables.
    typealias StubDisplayCalibration =
      @Sendable (uid_t, URL, String, URL) async throws -> NativeDisplayCalibrationInputs.Extracted?
    var stubDisplayCalibration: StubDisplayCalibration = {
      try await NativeDisplayCalibrationInputs.stub(
        source: $1, machine: $2, owner: $0, workingDirectory: $3)
    }
    /// This Mac's speaker tuning: the model's `AID<n>` files from the pinned
    /// restore image, extracted under the working directory, and this
    /// unit's `speaker-thiele-small`.
    var audioTuning: @Sendable (uid_t, URL) async throws -> NativeAudioTuningInputs.Snapshot? = {
      try await NativeAudioTuningInputs.live(owner: $0, workingDirectory: $1)
    }

    /// Starts the four independent Apple CDN firmware extractions (Wi-Fi,
    /// camera ANE, display calibration, and speaker tuning) ahead of `prepare`
    /// so they overlap with local partition creation, image streaming, and ESP
    /// publication. Returns nil when firmware is already recorded in `journal`
    /// or when pre-flight inputs need `prepare` to surface an error
    /// synchronously.
    func startRemotePrefetch(journal: URL) -> RemotePrefetch? {
      if let file = try? NativeInstallJournalFile(url: journal, package: package, owner: owner),
        (try? file.containsEvidence("native-vendor-firmware")) == true
      {
        return nil
      }
      guard let source = try? NativeFirmwareSourcePlan(manifest: plan.manifest),
        source.machine == String(package.deviceIdentifier.dropFirst(6))
      else {
        return nil
      }
      let usesPreparedPeripherals = NativePeripheralInputPath.needsPreparation(
        deviceIdentifier: package.deviceIdentifier)
      let board: String?
      if usesPreparedPeripherals {
        board = nil
      } else {
        guard let detected = try? wifiBoard() else { return nil }
        board = detected
      }
      return makeRemotePrefetch(board: board, machine: source.machine)
    }

    private func makeRemotePrefetch(board: String?, machine: String) -> RemotePrefetch {
      let workParent = package.packageURL.deletingLastPathComponent()
      let ownerID = owner
      let sourceURL = plan.source.sourceURL
      let stubWiFi = self.stubWiFi
      let stubISPANE = self.stubISPANE
      let stubDisplayCalibration = self.stubDisplayCalibration
      let audioTuning = self.audioTuning
      let stubWiFiTask = Task<NativeSystemWiFiFirmware.Extracted?, any Error> {
        guard let board else { return nil }
        return try await InstallerPerformance.measuring("vendor_stub_wifi") {
          try await stubWiFi(ownerID, sourceURL, machine, board, workParent)
        }
      }
      let ispANETask = Task<NativeISPANEInputs.Extracted?, any Error> {
        try await InstallerPerformance.measuring("vendor_isp_ane") {
          do {
            return try await stubISPANE(ownerID, sourceURL, machine, workParent)
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            InstallerLog.record(.error, "Camera ANE networks not collected: \(error)")
            return nil
          }
        }
      }
      let displayCalTask = Task<NativeDisplayCalibrationInputs.Extracted?, any Error> {
        try await InstallerPerformance.measuring("vendor_display_calibration") {
          do {
            return try await stubDisplayCalibration(ownerID, sourceURL, machine, workParent)
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            InstallerLog.record(.error, "Display calibration tables not collected: \(error)")
            return nil
          }
        }
      }
      let audioTuningTask =
        Task<(tuning: NativeAudioTuningInputs.CollectionResult, build: String?), any Error> {
          try await InstallerPerformance.measuring("vendor_audio_tuning") {
            let snapshot: Result<NativeAudioTuningInputs.Snapshot?, any Error>
            do {
              snapshot = .success(try await audioTuning(ownerID, workParent))
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              snapshot = .failure(error)
            }
            let collected = try NativeAudioTuningInputs.collect(
              { _ in try snapshot.get() }, owner: ownerID)
            return (collected, (try? snapshot.get())?.build)
          }
        }
      return RemotePrefetch(
        board: board, stubWiFi: stubWiFiTask, ispANE: ispANETask, displayCal: displayCalTask,
        audioTuning: audioTuningTask)
    }

    func prepare(
      journal: URL, authorization: MachineOwnerAuthorization, bootstrap: NativeSourceBootstrap,
      remotePrefetch: RemotePrefetch? = nil
    ) async throws -> Receipt {
      do {
        return try await prepareInternal(
          journal: journal, authorization: authorization, bootstrap: bootstrap,
          remotePrefetch: remotePrefetch)
      } catch {
        await remotePrefetch?.cancelAndDrain()
        throw error
      }
    }

    private func prepareInternal(
      journal: URL, authorization: MachineOwnerAuthorization, bootstrap: NativeSourceBootstrap,
      remotePrefetch: RemotePrefetch?
    ) async throws -> Receipt {
      let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
      let target = try NativeInstallationTarget(
        package: package, approved: approved, journal: file, authorization: authorization,
        bootstrap: bootstrap, owner: owner, environment: environment, disks: disks)
      let source = try NativeFirmwareSourcePlan(manifest: plan.manifest)
      guard source.machine == String(package.deviceIdentifier.dropFirst(6)) else {
        throw NativeFirmwareInputFailure.invalidSource
      }
      let usesPreparedPeripherals = NativePeripheralInputPath.needsPreparation(
        deviceIdentifier: package.deviceIdentifier)
      let binding = try file.readEvidence("native-stub-file-binding")
      let espStore = try NativeESPFileStore(
        root: target.espRoot(), volumeDevice: target.esp.identifier,
        namespace: approved.planDigest + "-firmware", verifyMount: environment.verifyMount,
        admitFilesystem: admitESPFilesystem)
      if try file.containsEvidence("native-vendor-firmware") {
        let receipt = try JSONDecoder().decode(
          Receipt.self, from: file.readEvidence("native-vendor-firmware"))
        guard receipt.plan == approved.planDigest, receipt.groupUUID == target.group,
          receipt.espUUID == target.esp.uuid,
          receipt.sourceBinding == NativeStubFileStore.hash(binding)
        else { throw NativeFirmwareInputFailure.invalidSource }
        for (name, identity) in receipt.files.merging(
          receipt.installerData,
          uniquingKeysWith: { _, _ in
            NativeStubFileIdentity(bytes: -1, sha256: "")
          })
        {
          guard try espStore.identity(name, maximum: 256 << 20) == identity else {
            throw NativeStubFileError.changedFile
          }
        }
        await remotePrefetch?.cancelAndDrain()
        return receipt
      }
      var outputs = [String: Data]()
      var sources = [String: String]()
      let usesPreparedCamera =
        peripherals?.sourceURL?.absoluteString == plan.source.sourceURL.absoluteString
      var lsci: Data?
      if usesPreparedPeripherals {
        guard let peripherals else { throw NativeFirmwareInputFailure.invalidSource }
        let tree = try NativeHandoffFileTree(peripherals.directory, protected: true, owner: owner)
        let peripheralManifest = try JSONDecoder().decode(
          NativeNeoPeripheralPreparer.Manifest.self,
          from: tree.read("manifest.json", maximum: 1 << 20))
        guard peripheralManifest.schema == 1, peripheralManifest.converter == "neo-v1",
          peripheralManifest.deviceIdentifier == package.deviceIdentifier,
          peripheralManifest.bindingDigest == package.bindingDigest,
          peripheralManifest.planDigest == approved.planDigest,
          peripheralManifest.metadataDigest == approved.metadataDigest,
          peripheralManifest.payloadDigest == approved.payloadDigest,
          peripheralManifest.recipeSHA256 == peripherals.recipeSHA256,
          peripheralManifest.files.count <= 4096
        else { throw NativeFirmwareInputFailure.invalidSource }
        for (name, record) in peripheralManifest.files {
          let data = try tree.read("files/" + name, maximum: 64 << 20)
          guard data.count == record.bytes, NativeStubFileStore.hash(data) == record.sha256 else {
            throw NativeFirmwareInputFailure.invalidSource
          }
          // Exclude every setfile from a different image, including
          // optional ones that Recovery may not supply.
          if !usesPreparedCamera && record.role == "camera" {
            continue
          }
          if name == "fallback/lsci.bin" {
            lsci = data
          } else {
            outputs[name] = data
            sources[name] = "peripherals:neo-v1"
          }
        }
        guard NeoFirmwareConversions.requiredRadioNames.isSubset(of: Set(outputs.keys)),
          lsci != nil
        else { throw NativeFirmwareInputFailure.invalidSource }
      } else if peripherals != nil {
        throw NativeFirmwareInputFailure.invalidSource
      }
      let work = package.packageURL.deletingLastPathComponent().appendingPathComponent(
        "vendor-firmware-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(
        at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let cleanup = try PreparedNativePeripheralInputs(
        directory: work,
        recipeSHA256: peripherals?.recipeSHA256 ?? NativeStubFileStore.hash(plan.manifest),
        owner: owner)
      return try await PreparedNativePeripheralInputs.withCleanup(cleanup) {
        let activePrefetch: RemotePrefetch
        if let remotePrefetch {
          activePrefetch = remotePrefetch
        } else {
          let board = usesPreparedPeripherals ? nil : try wifiBoard()
          activePrefetch = makeRemotePrefetch(board: board, machine: source.machine)
        }
        let board = activePrefetch.board
        do {
          let sourceRecords = try InstallerPerformance.measure("vendor_source_records") {
            try self.sourceRecords(file, binding: binding, target: target)
          }
          let preboot = try target.tree("Preboot")
          let recovery = try target.tree("Recovery")
          var fallback = [String: Data]()
          var radioLinks = [String: String]()
          func read(_ role: String, _ path: String, maximum: Int) throws -> Data {
            guard let record = sourceRecords.first(where: { $0.role == role && $0.path == path })
            else {
              throw NativeFirmwareInputFailure.invalidSource
            }
            return try NativeFirmwareInputFiles.read(
              role == "Preboot" ? preboot : recovery,
              path: path, maximum: maximum, owner: owner, expected: record.identity)
          }
          let restore = target.group + "/" + plan.restorePath + "/"
          var touchscreen: Data?
          for item in source.fud {
            let data: Data
            if let existing = fallback["fud_firmware/" + item.member] {
              data = existing
            } else {
              data = try read("Preboot", restore + item.member, maximum: 64 << 20)
              fallback["fud_firmware/" + item.member] = data
            }
            if item.component == "Multitouch" {
              let converted = try MultitouchFirmware.convert(data, machine: source.machine)
              guard !converted.isEmpty else { throw NativeFirmwareInputFailure.invalidSource }
              try merge(converted, source: "stub:preboot", into: &outputs, sources: &sources)
            }
            // The touchscreen firmware (the MTP's kiwi interface). It is
            // converted below, once this Mac's calibration has been read.
            if item.component == "Ap,TouchASICFW" {
              guard touchscreen == nil else { throw NativeFirmwareInputFailure.invalidSource }
              touchscreen = data
            }
          }
          if NativePeripheralInputPath.needsPreparation(machine: source.machine) {
            guard let trackpad = outputs[NeoFirmwareConversions.trackpadName], !trackpad.isEmpty
            else { throw NativeFirmwareInputFailure.invalidSource }
          }
          // The N1's Wi-Fi and Bluetooth firmware: the image this Mac's build
          // identity names, with its model's ticket. The fallback archive keeps
          // both inputs, so a later conversion on Linux makes the same file.
          let centauri = try InstallerPerformance.measure("vendor_centauri") {
            try NativeCentauriFirmware.prepare(source) { path, maximum in
              let copied = restore + path
              guard sourceRecords.contains(where: { $0.role == "Preboot" && $0.path == copied })
              else { return nil }
              return try read("Preboot", copied, maximum: maximum)
            }
          }
          if let centauri {
            try merge(centauri.package, source: "stub:preboot", into: &outputs, sources: &sources)
            try merge(centauri.fallback, into: &fallback)
          }
          if let dvenPath = source.displayVendorCalibration {
            let copied = restore + dvenPath
            if sourceRecords.contains(where: { $0.role == "Preboot" && $0.path == copied }) {
              do {
                let raw = try read(
                  "Preboot", copied, maximum: DisplayCalibrationFirmware.maximumRecordBytes)
                let dven = try NativeDisplayCalibrationInputs.vendorCalibration(
                  raw, machine: source.machine)
                try merge(
                  [dven.packageName: dven.payload], source: "stub:preboot", into: &outputs,
                  sources: &sources)
                try merge([dven.fallbackName: dven.raw], into: &fallback)
              } catch {
                InstallerLog.record(
                  .error, "Display vendor calibration not collected: \(error)")
              }
            }
          }
          try InstallerPerformance.measure("vendor_kernel") {
            let kernel = try read("Preboot", restore + source.kernel, maximum: 256 << 20)
            let decoded = try FirmwareImage.decode(kernel)
            guard decoded.type == "krnl" else { throw NativeFirmwareInputFailure.invalidSource }
            try merge(
              FirmwareImage.controllerFirmware(in: decoded.bytes), source: "stub:kernel",
              into: &outputs, sources: &sources)
            // The ProRes engine's power-up rows (chips with APRI firmware),
            // read from the stub's kernel like the rest and never shipped. A
            // kernel the reader does not understand leaves ProRes off.
            if let proresName = ProResInitFirmware.name(forChipID: source.chipID) {
              do {
                if let rows = try ProResInitFirmware.extract(
                  from: decoded.bytes, chipID: source.chipID)
                {
                  try merge(
                    [proresName: rows], source: "stub:kernel", into: &outputs,
                    sources: &sources)
                } else {
                  InstallerLog.record(.error, "ProRes initialization rows not in this kernel.")
                }
              } catch let failure as ProResInitFirmware.Failure {
                InstallerLog.record(.error, "ProRes initialization rows not collected: \(failure)")
              }
            }
            // The engine outside the SCODEC block has its own rows and file.
            if let standaloneName = ProResInitFirmware.name(
              forChipID: source.chipID, standalone: true)
            {
              do {
                if let rows = try ProResInitFirmware.extract(
                  from: decoded.bytes, chipID: source.chipID, standalone: true)
                {
                  try merge(
                    [standaloneName: rows], source: "stub:kernel", into: &outputs,
                    sources: &sources)
                } else {
                  InstallerLog.record(.error, "ProRes standalone engine rows not in this kernel.")
                }
              } catch let failure as ProResInitFirmware.Failure {
                InstallerLog.record(
                  .error, "ProRes standalone engine rows not collected: \(failure)")
              }
            }
          }
          let recoveryPath = target.group + "/usr/standalone/firmware/arm64eBaseSystem.dmg"
          guard
            let imageRecord = sourceRecords.first(where: {
              $0.role == "Recovery" && $0.path == recoveryPath
            })
          else { throw NativeFirmwareInputFailure.invalidSource }
          let recoveryStore = NativeStubFileStore(tree: recovery, owner: owner)
          guard try recoveryStore.identity(recoveryPath) == imageRecord.identity else {
            throw NativeFirmwareInputFailure.invalidSource
          }
          let image = try InstallerPerformance.measure("vendor_mount") {
            try openImage(
              target.root("Recovery").appendingPathComponent(recoveryPath),
              package.packageURL.deletingLastPathComponent())
          }
          let (radio, cameraBinaries) = try await NativeFirmwareMountedImage.withCleanup(image) {
            let imageTree = try InstallerPerformance.measure("vendor_image_tree") {
              try NativeHandoffFileTree(
                image.root, protected: true, owner: owner,
                volumeRoot: true, volumeDevice: image.device, readOnlyVolume: true,
                verifyMount: environment.verifyMount)
            }
            let radio = try InstallerPerformance.measure("vendor_radio_snapshot") {
              try NativeFirmwareInputFiles.snapshot(
                root: image.root, prefix: "usr/share/firmware", tree: imageTree, owner: owner)
            }
            var cameras = [(name: String, data: Data)]()
            try InstallerPerformance.measure("vendor_cameras") {
              for path in [
                "usr/sbin/appleh13camerad", "usr/sbin/appleh16camerad",
                "usr/libexec/appleh13camerad", "usr/libexec/appleh16camerad",
              ] {
                if try !imageTree.isAbsent(path) {
                  let data = try imageTree.read(path, maximum: 16 << 20)
                  let name = String(path.split(separator: "/").last!)
                  cameras.append((name: name, data: data))
                }
              }
            }
            return (radio, cameras)
          }
          for (name, data) in radio.files { fallback["firmware/" + name] = data }
          // The image's radio aliases stay links in the fallback archive.
          for (name, target) in radio.links {
            radioLinks["firmware/" + name] = String(target.split(separator: "/").last!)
          }
          var wifi = try BroadcomFirmware.wifi(
            subtree(radio.files, "wifi/"), links: sublinks(radio.links, "wifi/"))
          var wifiSource = "stub:recovery"
          let bluetoothFiles = subtree(radio.files, "bluetooth/")
          let bluetoothLinks = sublinks(radio.links, "bluetooth/")
          var bluetooth = try BroadcomFirmware.bluetooth(bluetoothFiles, links: bluetoothLinks)
          if let board {
            // Only this board's Bluetooth files are ever loaded. An image that
            // has none for it keeps its whole set, as before.
            let own = try BroadcomFirmware.bluetoothInputs(
              bluetoothFiles, links: bluetoothLinks, board: board)
            let converted = try BroadcomFirmware.bluetooth(own)
            if !converted.isEmpty {
              bluetooth = converted
              fallback = fallback.filter { !$0.key.hasPrefix("firmware/bluetooth/") }
              radioLinks = radioLinks.filter { !$0.key.hasPrefix("firmware/bluetooth/") }
              for (name, data) in own { fallback["firmware/bluetooth/" + name] = data }
            }
          }
          if !usesPreparedPeripherals {
            // For every covered IPSW (26B123, 25G83, ...), Wi-Fi firmware
            // comes exclusively from the IPSW System volume by its sealed
            // range recipe — never from the stub's Recovery volume or the
            // running macOS. Uncovered legacy stubs (plain 12.x/13.x disk
            // images) keep their own Recovery image's Wi-Fi set.
            if let board, let extracted = try await activePrefetch.stubWiFi.value {
              let system = extracted.snapshot
              let systemSet = try BroadcomFirmware.wifi(system.files, links: system.links)
              guard BroadcomFirmware.carriesWiFi(systemSet, board: board) else {
                InstallerLog.record(
                  .error,
                  "Stub System volume Wi-Fi extraction carried no firmware for board \(board).")
                throw NativeFirmwareInputFailure.invalidSource
              }
              wifi = try BroadcomFirmware.replacingWiFi([:], board: board, with: systemSet)
              wifiSource = "ipsw:" + extracted.build
              // Keep only the IPSW Wi-Fi inputs in the fallback archive so a
              // later rebuild on Linux reproduces the same IPSW-sourced set.
              fallback = fallback.filter { !$0.key.hasPrefix("firmware/wifi/") }
              radioLinks = radioLinks.filter { !$0.key.hasPrefix("firmware/wifi/") }
              for (name, data) in system.files { fallback["firmware/wifi/" + name] = data }
              for (name, target) in system.links {
                radioLinks["firmware/wifi/" + name] = String(target.split(separator: "/").last!)
              }
            }
            // An M4 Pro or M4 Max package must bring up its own board's radios.
            if let required = BroadcomFirmware.m4ProMaxWiFi[source.machine] {
              guard let board else {
                InstallerLog.record(
                  .error,
                  "No Wi-Fi board identified for \(source.machine) (\(required.chip)).")
                throw NativeFirmwareInputFailure.invalidSource
              }
              let missingWiFi = BroadcomFirmware.missingWiFi(
                wifi, chip: required.chip, board: board)
              let missingBT = BroadcomFirmware.missingBluetooth(
                bluetooth, chip: required.chip, board: board)
              guard missingWiFi.isEmpty && missingBT.isEmpty else {
                InstallerLog.record(
                  .error,
                  "Stub radio firmware for \(source.machine) (\(board)) is incomplete: "
                    + "missing Wi-Fi \(missingWiFi.count), Bluetooth \(missingBT.count).")
                throw NativeFirmwareInputFailure.invalidSource
              }
            }
          }
          guard usesPreparedPeripherals || centauri != nil || (!wifi.isEmpty && !bluetooth.isEmpty)
          else {
            InstallerLog.record(
              .error,
              "Stub radio firmware set is empty (wifi=\(wifi.count), bluetooth=\(bluetooth.count))."
            )
            throw NativeFirmwareInputFailure.invalidSource
          }
          try merge(wifi, source: wifiSource, into: &outputs, sources: &sources)
          try merge(bluetooth, source: "stub:recovery", into: &outputs, sources: &sources)
          for (name, data) in cameraBinaries {
            try merge([name: data], into: &fallback)
            if !usesPreparedCamera {
              try merge(
                NeoFirmwareConversions.camera(data, requireNeoSet: false),
                source: "stub:recovery", into: &outputs, sources: &sources)
            }
          }
          if usesPreparedPeripherals,
            !NeoFirmwareConversions.requiredCameraNames.isSubset(of: Set(outputs.keys))
          {
            throw NativeFirmwareInputFailure.invalidSource
          }
          let factory = try InstallerPerformance.measure("vendor_factory") {
            try factoryFiles(package.storeIdentifier)
          }
          for (name, data) in factory {
            fallback["com.apple.factorydata/" + name] = data
          }
          // A touch image this converter does not understand leaves the touch
          // screen off; the rest of the firmware is unaffected.
          if let touchscreen {
            do {
              let converted = try KiwiFirmware.convert(
                touchscreen, machine: source.machine, factory: factory)
              try merge(converted.files, source: "stub:preboot", into: &outputs, sources: &sources)
            } catch let failure as RestoreFailure {
              InstallerLog.record(.error, "Touch screen firmware not converted: \(failure.message)")
            }
          }
          if usesPreparedPeripherals {
            fallback[NeoFirmwareConversions.alsName] = outputs[NeoFirmwareConversions.alsName]
            fallback["j700-exbright-LSCI.bin"] = lsci
          } else {
            let calibration = try NativeAmbientLightInputs.files(
              calibration: ambientLight(), factory: factory)
            try merge(calibration, source: "machine:calibration", into: &outputs, sources: &sources)
            try merge(calibration, into: &fallback)
            try merge(
              NativeBluetoothCalibrationInputs.files(factory: factory),
              source: "machine:calibration", into: &outputs, sources: &sources)
          }
          try merge(
            NativeDisplayCalibrationInputs.factoryFiles(factory: factory),
            source: "machine:calibration", into: &outputs, sources: &sources)
          if let ispANE = try await activePrefetch.ispANE.value {
            try merge(
              [ispANE.packageName: ispANE.data], source: "ipsw:" + ispANE.build,
              into: &outputs, sources: &sources)
            try merge([ispANE.fallbackName: ispANE.data], into: &fallback)
          }
          if let displayCal = try await activePrefetch.displayCal.value {
            try merge(
              displayCal.packageFiles, source: "ipsw:" + displayCal.build, into: &outputs,
              sources: &sources)
            try merge(displayCal.fallbackFiles, into: &fallback)
          }
          // The speaker protection's parameters: the model's Apple tuning from
          // the pinned restore image and this unit's calibration, stored like
          // the other per-machine firmware and never shipped.
          let (tuning, audioBuild) = try await activePrefetch.audioTuning.value
          let audioSource = audioBuild.map { "ipsw:" + $0 } ?? "ipsw:speaker-tuning"
          let audioTuningWarning: String?
          if let reason = tuning.skippedReason {
            audioTuningWarning = NativeAudioTuningInputs.summaryWarning(reason: reason)
          } else if tuning.package.isEmpty {
            let reason = "no speaker tuning files were packaged"
            InstallerLog.record(.error, "Speaker tuning not collected: \(reason).")
            audioTuningWarning = NativeAudioTuningInputs.summaryWarning(reason: reason)
          } else {
            InstallerLog.record(
              .progress,
              "Speaker tuning collected: \(tuning.package.count) files from \(audioSource).")
            audioTuningWarning = nil
          }
          for (name, data) in tuning.package {
            let provenance =
              name == NativeAudioTuningInputs.packagePrefix
                + NativeAudioTuningInputs.thieleSmallName
              ? "machine:devicetree" : audioSource
            try merge([name: data], source: provenance, into: &outputs, sources: &sources)
          }
          try merge(tuning.fallback, into: &fallback)
          let archives = try InstallerPerformance.measure("vendor_package") {
            try FirmwarePackageBuilder.build(
              outputs.keys.sorted().map {
                FirmwarePackageInput(name: $0, bytes: outputs[$0]!, source: sources[$0])
              })
          }
          let published: [String: Data] = [
            "vendorfw/firmware.tar": archives.tar, "vendorfw/firmware.cpio": archives.cpio,
            "vendorfw/manifest.txt": archives.manifest,
            "vendorfw/u-boot/asmedia/asm2214a-apple.bin": outputs["asmedia/asm2214a-apple.bin"]!,
          ]
          let aliases = Dictionary(
            uniqueKeysWithValues: source.fud.map {
              ("fud_firmware/" + source.machine + "/" + $0.component + ".im4p", "../" + $0.member)
            }
          ).merging(radioLinks) { first, _ in first }
          let fallbackArchive = try InstallerPerformance.measure("vendor_fallback") {
            try FirmwarePackageBuilder.fallback(
              fallback.keys.sorted().map { FirmwarePackageInput(name: $0, bytes: fallback[$0]!) },
              symbolicLinks: aliases)
          }
          let stubInfoBytes = try InstallerPerformance.measure("vendor_stub_info") {
            let sourceReceipt =
              try JSONSerialization.jsonObject(
                with: file.readEvidence("native-stub-files")) as! [String: Any]
            return try JSONSerialization.data(
              withJSONObject: sourceReceipt["stub_info"]!, options: [.sortedKeys])
          }
          let installerDataRecords = try sourceRecords.compactMap {
            record -> (name: String, record: NativeStubFilesExecution.Installed)? in
            guard let name = record.installerDataName else { return nil }
            guard NativeHandoffEvidence.safeRelative(name), !name.utf8.contains(UInt8(ascii: "/"))
            else {
              throw NativeFirmwareInputFailure.invalidSource
            }
            return (name, record)
          }
          var files = [String: NativeStubFileIdentity]()
          var installerData = [String: NativeStubFileIdentity]()
          try await InstallerPerformance.measuring("vendor_esp_publish") {
            for name in published.keys.sorted() {
              files[name] = try await espStore.data(published[name]!, at: name, maximum: 256 << 20)
            }
            installerData["asahi/all_firmware.tar.gz"] = try await espStore.data(
              fallbackArchive, at: "asahi/all_firmware.tar.gz", maximum: 256 << 20)
            installerData["asahi/stub_info.json"] = try await espStore.data(
              stubInfoBytes, at: "asahi/stub_info.json", maximum: 1 << 20)
            for (name, record) in installerDataRecords {
              let inputTree = try target.tree(record.role)
              let identity = try await espStore.file(
                inputTree, path: record.path, identity: record.identity, owner: owner,
                at: "asahi/" + name)
              guard identity == record.identity else {
                throw NativeFirmwareInputFailure.invalidSource
              }
              installerData["asahi/" + name] = identity
            }
          }
          try InstallerPerformance.measure("vendor_verify") { try target.verifyUnchanged() }
          let receipt = Receipt(
            plan: approved.planDigest, groupUUID: target.group, espUUID: target.esp.uuid,
            sourceBinding: NativeStubFileStore.hash(binding), files: files,
            installerData: installerData, audioTuningWarning: audioTuningWarning)
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
          try file.publishEvidence(encoder.encode(receipt), identifier: "native-vendor-firmware")
          return receipt
        } catch {
          await activePrefetch.cancelAndDrain()
          throw error
        }
      }
    }

    private func sourceRecords(
      _ file: NativeInstallJournalFile, binding: Data, target: NativeInstallationTarget
    ) throws -> [NativeStubFilesExecution.Installed] {
      guard
        let receipt = try JSONSerialization.jsonObject(
          with: file.readEvidence("native-stub-files")) as? [String: Any],
        receipt["plan_digest"] as? String == approved.planDigest,
        receipt["binding_sha256"] as? String == NativeStubFileStore.hash(binding),
        receipt["group_uuid"] as? String == target.group,
        receipt["source_url"] as? String == plan.source.sourceURL.absoluteString,
        receipt["firmware_version"] as? String == plan.source.version,
        let records = receipt["files"]
      else { throw NativeFirmwareInputFailure.invalidSource }
      return try JSONDecoder().decode(
        [NativeStubFilesExecution.Installed].self,
        from: JSONSerialization.data(withJSONObject: records))
    }

    /// Links below `prefix`, with both names relative to it.
    private func sublinks(_ links: [String: String], _ prefix: String) -> [String: String] {
      Dictionary(
        uniqueKeysWithValues: links.filter {
          $0.key.hasPrefix(prefix) && $0.value.hasPrefix(prefix)
        }
        .map { (String($0.key.dropFirst(prefix.count)), String($0.value.dropFirst(prefix.count))) })
    }

    private func subtree(_ files: [String: Data], _ prefix: String) -> [String: Data] {
      Dictionary(
        uniqueKeysWithValues: files.filter { $0.key.hasPrefix(prefix) }.map {
          (String($0.key.dropFirst(prefix.count)), $0.value)
        })
    }

    private func merge(_ added: [String: Data], into outputs: inout [String: Data]) throws {
      for (name, data) in added {
        guard outputs[name] == nil || outputs[name] == data else {
          throw NativeFirmwareInputFailure.invalidSource
        }
        outputs[name] = data
      }
    }

    private func merge(
      _ added: [String: Data], source: String, into outputs: inout [String: Data],
      sources: inout [String: String]
    ) throws {
      for (name, data) in added {
        guard outputs[name] == nil || outputs[name] == data else {
          throw NativeFirmwareInputFailure.invalidSource
        }
        outputs[name] = data
        if sources[name] == nil { sources[name] = source }
      }
    }
  }
#endif
