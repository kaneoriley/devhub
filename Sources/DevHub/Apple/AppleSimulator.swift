import AppKit
import AVFoundation
import CoreImage
import Observation
import SimulatorBridge

struct AppleSimulator: Hashable {
    let udid: String
    let state: String
    let runtime: String
    let version: String
    let type: String
    let family: String
    var isBooted: Bool { state == "Booted" }
    var prefersLegacyInput: Bool {
        guard let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return false }
        return major < 26
    }
    var isFoldable: Bool { type.localizedCaseInsensitiveContains("Duo") }
    var kind: DeviceKind {
        if isFoldable { return .foldable }
        switch family { case "iPad": return .tablet; case "Apple Watch": return .watch; case "Apple TV": return .tv; case "Apple Vision": return .desktop; default: return .phone }
    }

    static func parse(_ data: Data, visibleDeviceIDs: Set<String>? = nil, defaultDeviceIDs: Set<String> = [], includedDeviceIDs: Set<String> = []) throws -> [Device] {
        struct Inventory: Decodable {
            struct Runtime: Decodable { let identifier: String; let name: String; let version: String; let isAvailable: Bool }
            struct Kind: Decodable { let identifier: String; let name: String; let productFamily: String? }
            struct Entry: Decodable { let udid: String; let name: String; let state: String; let deviceTypeIdentifier: String; let isAvailable: Bool; let lastUsedAt: String?; let lastBootedAt: String? }
            let devices: [String: [Entry]]
            let runtimes: [Runtime]
            let devicetypes: [Kind]
        }
        let inventory = try JSONDecoder().decode(Inventory.self, from: data)
        return inventory.devices.flatMap { runtimeID, entries -> [Device] in
            guard let runtime = inventory.runtimes.first(where: { $0.identifier == runtimeID && $0.isAvailable }) else { return [] }
            return entries.filter { entry in
                guard entry.isAvailable else { return false }
                if includedDeviceIDs.contains(entry.udid) { return true }
                if let visibleDeviceIDs { return visibleDeviceIDs.contains(entry.udid) }
                // Older toolchains lack CoreDevice's simulator inventory. Hide only
                // unused auto-created defaults; explicitly created devices remain visible.
                return !defaultDeviceIDs.contains(entry.udid) || entry.lastUsedAt != nil || entry.lastBootedAt != nil || ["Booted", "Booting"].contains(entry.state)
            }.map { entry in
                let type = inventory.devicetypes.first { $0.identifier == entry.deviceTypeIdentifier }
                let simulator = AppleSimulator(udid: entry.udid, state: entry.state, runtime: runtime.name, version: runtime.version,
                                               type: type?.name ?? entry.deviceTypeIdentifier, family: type?.productFamily ?? "iPhone")
                return Device(id: "simulator:\(entry.udid)", name: entry.name, detail: "Simulator", model: simulator.type,
                              release: runtime.version, api: runtime.version, kind: simulator.kind, simulator: simulator,
                              lastUsedAt: DeviceList.systemDate(entry.lastUsedAt ?? entry.lastBootedAt))
            }
        }.sorted { ($0.name, $0.api, $0.id) < ($1.name, $1.api, $1.id) }
    }

    static func list(including createdIDs: Set<String> = []) async -> [Device] {
        async let discovery = AppleDevice.inventory()
        let result = try? await Simctl.run(["list", "--json"])
        let data = await discovery
        let physical = data.flatMap { try? AppleDevice.parse($0) } ?? []
        guard let result, result.status == 0 else { return physical }
        let visible = data.flatMap { try? publishedIDs($0) }.map { $0.union(createdIDs) }
        return ((try? parse(Data(result.output.utf8), visibleDeviceIDs: visible, defaultDeviceIDs: defaultDeviceIDs(), includedDeviceIDs: createdIDs)) ?? []) + physical
    }

    static func publishedIDs(_ data: Data) throws -> Set<String>? {
        struct Discovery: Decodable {
            struct Result: Decodable {
                struct Entry: Decodable {
                    struct Properties: Decodable {
                        struct State: Decodable { let visibilityClass: String? }
                        let state: State?
                    }
                    let identifier: String
                    let properties: Properties?
                }
                let devices: [Entry]
            }
            let result: Result
        }
        let devices = try JSONDecoder().decode(Discovery.self, from: data).result.devices
        // Missing classification means an older devicectl schema, not an empty list.
        let simulators = devices.filter { $0.properties?.state?.visibilityClass == "simulators" }
        guard !simulators.isEmpty else { return nil }
        return Set(simulators.map(\.identifier))
    }

    static func defaultDeviceIDs() -> Set<String> {
        // CoreSimulator's default-device registry backs isDefaultCreatedDevice.
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Developer/CoreSimulator/Devices/device_set.plist")
        guard let data = try? Data(contentsOf: path) else { return [] }
        return defaultDeviceIDs(in: data)
    }

    static func defaultDeviceIDs(in data: Data) -> Set<String> {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let defaults = root["DefaultDevices"] as? [String: Any] else { return [] }
        // The dictionary also contains a numeric schema version.
        return Set(defaults.values.compactMap { $0 as? [String: String] }.flatMap(\.values))
    }
}

enum Simctl {
    static func deleteSimulator(_ udid: String, run: ([String]) async throws -> ToolResult = { try await Simctl.run($0) }) async throws {
        guard UUID(uuidString: udid) != nil else { throw MirrorError("Invalid simulator identifier.") }
        struct Inventory: Decodable {
            struct Entry: Decodable { let udid: String; let state: String }
            let devices: [String: [Entry]]
        }
        // Recheck instead of trusting the sidebar's polling snapshot: another app
        // can boot the simulator while the confirmation dialog is open.
        let result = try await run(["list", "devices", "--json"])
        try result.checked()
        let inventory = try JSONDecoder().decode(Inventory.self, from: Data(result.output.utf8))
        guard let device = inventory.devices.values.flatMap({ $0 }).first(where: { $0.udid == udid }) else {
            throw MirrorError("This simulator no longer exists.")
        }
        guard device.state == "Shutdown" else { throw MirrorError("Shut down the simulator before deleting it. Its current state is \(device.state).") }
        try await run(["delete", udid]).checked()
    }

    static func run(_ args: [String], input: Data? = nil) async throws -> ToolResult {
        try await runTool("simctl", args, input: input)
    }

    static func runTool(_ tool: String, _ args: [String], input: Data? = nil) async throws -> ToolResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                process.arguments = [tool] + args
                process.standardOutput = output; process.standardError = output
                let stdin = input.map { _ in Pipe() }
                process.standardInput = stdin ?? FileHandle.nullDevice
                do {
                    try process.run()
                    if let input, let stdin { stdin.fileHandleForWriting.write(input); try? stdin.fileHandleForWriting.close() }
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: ToolResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self)))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func developerDirectory() async throws -> String {
        let configured = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        let path: String
        if let configured { path = configured }
        else { path = String(decoding: await exec("/usr/bin/xcode-select", ["-p"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !path.isEmpty else { throw MirrorError("Install Xcode and select it with xcode-select to use Apple simulators.") }
        return path.hasSuffix(".app") ? path + "/Contents/Developer" : path
    }

    static func transfer(_ urls: [URL], udid: String) async throws -> String {
        try await SimulatorFileTransfer().transfer(urls, udid: udid)
    }
}

@Observable @MainActor final class SimulatorMirror: DeviceSession {
    let simulator: AppleSimulator
    let layer = AVSampleBufferDisplayLayer()
    var size = CGSize(width: 1080, height: 2400)
    private var rotation = SimulatorRotation()
    var orientation: QuarterTurn { rotation.orientation }
    var contour = SimulatorContour.rectangle
    var selectedScreen = 0
    var screenMask: CGImage?
    var failure: String?
    var isConnected = false
    var hasFrame: Bool { receivedFrame }
    private let foldController = FoldController(initial: .opened)
    var folded: Bool { foldController.selected == .closed }
    var foldFailure: String? { foldController.failure }
    @ObservationIgnored private var foldCompletion: (id: UUID, target: FoldState, continuation: CheckedContinuation<Void, Error>)?
    @ObservationIgnored private var foldTimeout: Task<Void, Never>?
    private var bridge: DHSimulatorBridge?
    private var receivedFrame = false
    private var closed = false
    private var active = false
    private var connection: Task<Void, Error>?
    private var format: CMVideoFormatDescription?
    private var textWorker: Task<Void, Never>?
    private var pendingText: [(text: String, paste: Bool)] = []

    init(simulator: AppleSimulator) {
        self.simulator = simulator
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
        if simulator.kind == .tablet { size = CGSize(width: 2048, height: 2732) }
    }

    func start() async throws {
        if let connection { try await connection.value; return }
        let task = Task { @MainActor in try await connect() }
        connection = task
        try await task.value
    }

    private func connect() async throws {
        let directory = try await Simctl.developerDirectory()
        let native = try await Task.detached {
            do { return try DHSimulatorBridge(deviceID: self.simulator.udid, developerDirectory: directory) }
            catch { throw MirrorError(error.localizedDescription) }
        }.value
        guard !closed, !Task.isCancelled else { return }
        bridge = native
        native.prefersLegacyInput = simulator.prefersLegacyInput
        native.isPaused = !active
        native.followsActiveDisplays = simulator.isFoldable
        native.frameHandler = { [weak self] buffer, orientation, screen in
            Task { @MainActor in self?.display(buffer, orientation: orientation, screen: screen) }
        }
        native.errorHandler = { [weak self] message in Task { @MainActor in
            self?.failure = message
            self?.finishFold(error: MirrorError(message))
        } }
        try await Task.detached { try native.start() }.value
        guard !closed, !Task.isCancelled else { native.stop(); return }
        selectedScreen = native.selectedScreen
        isConnected = true
    }

    private func display(_ buffer: CVPixelBuffer, orientation reported: Int, screen: Int) {
        guard !closed, active else { return }
        let nextSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let changedScreen = selectedScreen != screen
        rotation.receive(reported, screen: screen)
        receivedFrame = true
        selectedScreen = screen
        if simulator.isFoldable {
            let state: FoldState = screen == 1 ? .closed : .opened
            if foldCompletion?.target == state { finishFold() }
            foldController.synchronize(state, revision: foldController.revision)
        }
        if size != nextSize || format == nil {
            size = nextSize
            var description: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &description)
            format = description
            layer.sampleBufferRenderer.flush()
        }
        if changedScreen || screenMask == nil || screenMask?.width != Int(nextSize.width) || screenMask?.height != Int(nextSize.height) {
            screenMask = Self.alphaMask(buffer)
            contour = SimulatorContour(buffer: buffer)
        }
        guard let format else { return }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format,
                                                     sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush() }
        layer.sampleBufferRenderer.enqueue(sample)
    }

    private static let maskContext = CIContext(options: [.cacheIntermediates: false])
    private static func alphaMask(_ buffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer)
        return maskContext.createCGImage(image, from: image.extent)
    }

    func activate() {
        guard !closed else { return }
        active = true
        bridge?.isPaused = false
    }
    func deactivate() {
        active = false
        bridge?.isPaused = true
    }
    func stop() {
        finishFold(error: CancellationError())
        closed = true; active = false; connection?.cancel(); connection = nil; textWorker?.cancel()
        bridge?.stop(); bridge = nil; isConnected = false
        layer.sampleBufferRenderer.flush()
    }
    func touch(_ point: CGPoint, phase: Int, edge: SimulatorTouchEdge = .none, second: CGPoint? = nil) {
        bridge?.touch(at: point, phase: phase, edge: edge.rawValue, secondPoint: second.map { NSValue(point: $0) })
    }
    func key(_ usage: UInt32, pressed: Bool) { bridge?.key(usage, pressed: pressed) }
    func button(_ usage: UInt32) { bridge?.button(usage) }
    func home() { button(0x40) }
    func recents() { home(); Task { try? await Task.sleep(for: .milliseconds(120)); home() } }
    func rotate() {
        guard let bridge else { return }
        let native = QuarterTurn(bridge.nativeRotation(forScreen: selectedScreen) / 90)
        bridge.orient(rotation.requestNext(nativeRotation: native))
    }
    func fold(_ folded: Bool) {
        foldController.select(folded ? .closed : .opened) { [weak self] target in
            guard let self else { throw CancellationError() }
            try await self.applyFold(target)
        }
    }

    private func applyFold(_ target: FoldState) async throws {
        guard let bridge, !closed else { throw MirrorError("The simulator is disconnected.") }
        try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            foldCompletion = (id, target, continuation)
            bridge.setFolded(target == .closed)
            foldTimeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard foldCompletion?.id == id else { return }
                finishFold(error: MirrorError("The simulator didn't finish changing to \(target.title)."))
            }
        }
    }

    private func finishFold(error: Error? = nil) {
        guard let completion = foldCompletion else { return }
        foldCompletion = nil; foldTimeout?.cancel(); foldTimeout = nil
        if let error { completion.continuation.resume(throwing: error) }
        else { completion.continuation.resume() }
    }
    func screenshot() throws -> Data {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { throw MirrorError("Wait for the simulator's first frame, then try again.") }
        return try Screenshot.png(from: buffer, rotation: orientation)
    }
    func type(_ text: String) {
        enqueueText(text, paste: false)
    }
    func paste(_ text: String) { enqueueText(text, paste: true) }
    private func enqueueText(_ text: String, paste: Bool) {
        guard !text.isEmpty, !closed else { return }
        pendingText.append((text, paste))
        guard textWorker == nil else { return }
        textWorker = Task { @MainActor in
            defer { textWorker = nil }
            while !pendingText.isEmpty, !closed, !Task.isCancelled {
                let request = pendingText.removeFirst()
                if !request.paste, request.text.count <= 128, let strokes = SimulatorKeyboard.strokes(request.text) {
                    for stroke in strokes {
                        if stroke.shift { key(0xe1, pressed: true) }
                        key(stroke.usage, pressed: true); key(stroke.usage, pressed: false)
                        if stroke.shift { key(0xe1, pressed: false) }
                    }
                    continue
                }
                do {
                    try await Simctl.run(["pbcopy", simulator.udid], input: Data(request.text.utf8)).checked()
                    guard !closed else { return }
                    chord(0x19)
                    try await Task.sleep(for: .milliseconds(60))
                } catch { failure = String(describing: error) }
            }
        }
    }
    func chord(_ usage: UInt32) { key(0xe3, pressed: true); key(usage, pressed: true); key(usage, pressed: false); key(0xe3, pressed: false) }
    func copy(cut: Bool = false) {
        chord(cut ? 0x1b : 0x06)
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            if let value = try? await Simctl.run(["pbpaste", simulator.udid]), value.status == 0 {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value.output, forType: .string)
            }
        }
    }
}

enum SimulatorKeyboard {
    struct Stroke: Equatable { let usage: UInt32; let shift: Bool }
    static func strokes(_ text: String) -> [Stroke]? {
        let unshifted = Array("abcdefghijklmnopqrstuvwxyz1234567890\n\u{1b}\u{8}\t -=[]\\;\u{27}`,./")
        let shifted = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()\n\u{1b}\u{8}\t _+{}|:\"~<>?")
        let usages = Array(4..<50) + Array(51...56) // USB usage 50 is the non-US key.
        return text.reduce(into: Optional<[Stroke]>([])) { result, character in
            guard result != nil else { return }
            if let index = unshifted.firstIndex(of: character) { result!.append(Stroke(usage: UInt32(usages[index]), shift: false)) }
            else if let index = shifted.firstIndex(of: character) { result!.append(Stroke(usage: UInt32(usages[index]), shift: true)) }
            else { result = nil }
        }
    }
}

enum SimulatorOrientation {
    // The raw IOSurface stays in native coordinates. A landscape-right display
    // (reported as 3) needs a clockwise turn when presented in the host window.
    static func interface(_ value: Int) -> QuarterTurn { QuarterTurn([1: 0, 2: 2, 3: 1, 4: 3][value] ?? 0) }
    static func device(_ turn: QuarterTurn) -> Int { [1, 3, 2, 4][turn.value] }
}

/// The framebuffer's reported UI orientation controls rendering. Device input
/// uses the screen's native mounting rotation, which can differ on foldables.
struct SimulatorRotation {
    private(set) var orientation = QuarterTurn.zero
    private var requested: QuarterTurn?
    private var screen: Int?

    mutating func receive(_ reported: Int, screen: Int) {
        if self.screen != screen { requested = nil }
        self.screen = screen
        guard (1...4).contains(reported) else { return }
        orientation = SimulatorOrientation.interface(reported)
        if requested == orientation { requested = nil }
    }

    mutating func requestNext(nativeRotation: QuarterTurn) -> Int {
        let next = (requested ?? orientation).next
        requested = next
        return SimulatorOrientation.device(QuarterTurn(next.value + nativeRotation.value))
    }
}
