import Foundation

extension Hub {
    func androidDevices() async -> [Device] {
        let serials = await adb("devices").split(separator: "\n").dropFirst().compactMap { line -> String? in
            let f = line.split(separator: "\t")
            return f.count == 2 && f[1] == "device" ? String(f[0]) : nil
        }
        props = props.filter { serials.contains($0.key) }
        for serial in serials where props[serial] == nil {
            let p = await Self.getprop(serial)
            if p["sys.boot_completed"] == "1" { props[serial] = p }
        }

        var list = Self.avds()
        for (serial, p) in props.sorted(by: { $0.key < $1.key }) {
            let model = p["ro.product.model"] ?? serial
            var d: Device
            // Older images (API 30 and below) publish ro.kernel.qemu.avd_name instead.
            if let avd = p["ro.boot.qemu.avd_name"] ?? p["ro.kernel.qemu.avd_name"], let i = list.firstIndex(where: { $0.avd == avd }) {
                d = list.remove(at: i)
            } else {
                d = Device(id: serial, name: model, detail: p["ro.product.manufacturer"] ?? "Android")
            }
            d.serial = serial
            d.model = model
            d.release = p["ro.build.version.release"] ?? ""
            let avdVersion = d.isEmulator && !d.api.isEmpty ? String(d.api.dropFirst(4)) : nil
            d.api = AndroidAPI.label(properties: p, avdVersion: avdVersion) ?? d.api
            list.append(d)
        }
        list.sort { ($0.isEmulator ? 1 : 0, $0.name) < ($1.isEmulator ? 1 : 0, $1.name) }
        return list
    }

    func bootEmulator(_ device: Device) {
        guard let avd = device.avd, !booting.contains(device.id), !configuring.contains(device.id) else { return }
        let config = Self.ini(SDK.avdDirectory(avd).appending(path: "config.ini"))
        let attempt = UUID()
        do {
            try DetachedProcess.launchCapturingOutput(
                SDK.emulator, arguments: Self.bootArguments(avd: avd, config: config),
                environmentOverrides: Self.bootEnvironmentOverrides(config: config)
            ) { status, output in
                Task { @MainActor in
                    guard self.emulatorBootAttempts[device.id] == attempt else { return }
                    self.emulatorBootAttempts.removeValue(forKey: device.id)
                    // Refresh clears the boot flag when Android reports a completed boot.
                    guard self.booting.remove(device.id) != nil else { return }
                    let detail = Self.emulatorBootDiagnostic(status: status, output: output, config: config)
                    self.failure = "\(device.name) couldn’t start.\n\n\(detail)"
                }
            }
            emulatorBootAttempts[device.id] = attempt
            booting.insert(device.id)
        } catch { failure = "\(device.name) couldn’t start.\n\n\(error)" }
    }

    nonisolated static func emulatorBootDiagnostic(status: Int32, output: String, config: [String: String] = [:]) -> String {
        let graphicsHint: String
        if config["hw.gpu.mode"] == "software" {
            graphicsHint = ""
        } else if EmulatorVulkanDriver.bootOverride(config: config) == .moltenVK {
            graphicsHint = " In Info → Edit Configuration, set Graphics Acceleration to Software."
        } else if config["hw.gpu.mode"] == "host", config["hw.gpu.enabled"] != "no" {
            graphicsHint = " In Info → Edit Configuration, try setting Vulkan Driver to MoltenVK or Graphics Acceleration to Software."
        } else {
            graphicsHint = " In Info → Edit Configuration, try Hardware graphics with Vulkan Driver set to MoltenVK, or set Graphics Acceleration to Software."
        }
        if output.split(whereSeparator: \.isNewline).contains(where: { $0.contains("vkQueueWaitIdle") && $0.contains("VK_TIMEOUT") }) {
            return "The emulator timed out while initializing Vulkan graphics (VK_TIMEOUT).\(graphicsHint)"
        }
        if output.contains("GPU emulation failed to initialize") || output.contains("VK_ERROR_INITIALIZATION_FAILED") {
            return "The emulator could not initialize graphics.\(graphicsHint)"
        }
        if output.contains("Cannot find AVD system path") || output.contains("Broken AVD system path") {
            return "The emulator could not find its Android system image. Check that the image is installed in the Android SDK."
        }
        if output.contains("Not enough space to create userdata partition") || output.contains("does not have enough disk space to run avd") {
            return "There isn’t enough disk space to start the emulator. Free up space on the drive that stores the virtual device."
        }
        if output.contains("Running multiple emulators with the same AVD") {
            return "This virtual device is already in use by another emulator process. Shut down that instance before retrying."
        }
        if output.contains("Unsupported snapshot version") {
            return "The Quick Boot snapshot is incompatible with this emulator version. In Info → Edit Configuration, set Default Boot to Cold."
        }
        // waitpid encodes the exit code in the high byte or the terminating signal in the low bits.
        if status == 0 || status == -1 { return "The emulator closed before Android finished starting." }
        let signal = status & 0x7f
        if signal != 0 { return "The emulator was terminated during startup (signal \(signal))." }
        return "The emulator exited before Android finished starting (exit code \(status >> 8))."
    }

    nonisolated static func bootArguments(avd: String, config: [String: String]) -> [String] {
        // The headless emulator's changeResizableDisplay agent is a stub returning false.
        // Keep Qt loaded but its window hidden for Resizable AVDs, as Studio does when embedded.
        let window = DisplayPreset.parse(config["hw.resizable.configs"] ?? "").isEmpty ? "-no-window" : "-qt-hide-window"
        var arguments = ["-avd", avd, window, "-no-boot-anim"]
        // A Quick Boot snapshot can carry graphics state from a different driver.
        if EmulatorVulkanDriver.bootOverride(config: config) != nil { arguments.append("-no-snapshot-load") }
        return arguments
    }

    nonisolated static func bootEnvironmentOverrides(config: [String: String]) -> [String: String] {
        guard let driver = EmulatorVulkanDriver.bootOverride(config: config) else { return [:] }
        return [EmulatorVulkanDriver.environmentKey: driver.rawValue]
    }

    func shutdownAndroid(_ device: Device) {
        guard let serial = device.serial else { return }
        Task { await adb("-s", serial, "emu", "kill") }
    }

    func deleteEmulator(_ avd: String) throws {
        guard !AVD.isRunning(avd) else { throw MirrorError("Shut down the emulator before deleting it.") }
        try AVD.delete(avd)
    }

    private static func getprop(_ serial: String) async -> [String: String] {
        var props: [String: String] = [:]
        for line in await adb("-s", serial, "shell", "getprop").split(separator: "\n") {
            let kv = line.split(separator: "]: [", maxSplits: 1)
            if kv.count == 2 { props[String(kv[0].dropFirst())] = String(kv[1].dropLast()) }
        }
        return props
    }

    private static func avds() -> [Device] {
        let files = (try? FileManager.default.contentsOfDirectory(at: SDK.avdHome, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "ini" }.map { url in
            let avd = url.deletingPathExtension().lastPathComponent
            let config = ini(SDK.avdDirectory(avd).appending(path: "config.ini"))
            let model = config["hw.device.name"] ?? ""
            let modelName = DeviceProfile.modelName(for: model) ?? model.replacingOccurrences(of: "_", with: " ")
            let sysdir = config["image.sysdir.1"] ?? ""
            let imageDirectory = sysdir.hasPrefix("/") ? URL(fileURLWithPath: sysdir) : SDK.root.appending(path: sysdir)
            let imageProperties = sysdir.isEmpty ? [:] : ini(imageDirectory.appending(path: "source.properties"))
            let api = AndroidAPI.imageVersion(path: sysdir, properties: imageProperties).map { "API \($0)" } ?? ""
            return Device(id: "avd:\(avd)", name: config["avd.ini.displayname"] ?? avd.replacingOccurrences(of: "_", with: " "), detail: "Emulator", model: model, modelName: modelName, api: api, kind: DeviceKind.from(config: config), avd: avd,
                          hasSystemImage: !sysdir.isEmpty && FileManager.default.fileExists(atPath: imageDirectory.path))
        }
    }

    nonisolated static func ini(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        let pairs = text.split(separator: "\n").compactMap { line -> (String, String)? in
            let kv = line.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (kv[0].trimmingCharacters(in: .whitespaces), kv[1].trimmingCharacters(in: .whitespaces)) : nil
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
}
