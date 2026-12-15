import ArgumentParser
import Foundation

// LocalVM: commands that let AI agents see and drive a running VM.

struct Screenshot: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Capture a running VM's screen as PNG (for AI agents)"
    )

    @Argument(help: "Name of the virtual machine", completion: .custom(completeVMName))
    var name: String

    @Option(name: [.short, .long], help: "Output PNG path (default: <name>-screen.png)")
    var output: String?

    @Option(name: .customLong("max-width"), help: "Downscale to at most this width")
    var maxWidth: Int?

    @Option(help: "JPEG quality 0.1-1.0 (default: PNG; also implied by a .jpg output name)")
    var quality: Double?

    @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
    var storage: String?

    @MainActor
    func run() async throws {
        let jpg = output.map { $0.lowercased().hasSuffix(".jpg") || $0.lowercased().hasSuffix(".jpeg") } ?? false
        let shot = try await VMControl.screenshot(
            name: name, storage: storage, maxWidth: maxWidth, jpegQuality: quality ?? (jpg ? 0.8 : nil))
        let path = output ?? "\(name)-screen.png"
        try shot.png.write(to: URL(fileURLWithPath: path))
        print("{\"path\":\"\(path)\",\"width\":\(shot.width),\"height\":\(shot.height)}")
    }
}

struct Input: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Send mouse/keyboard input to a running VM (for AI agents)",
        discussion: """
            Coordinates are framebuffer pixels (see `lume screenshot`).
            Examples:
              lume input myvm click 640 400
              lume input myvm double-click 100 200
              lume input myvm type "hello world"
              lume input myvm key cmd+space
              lume input myvm scroll down 5 --at 640,400
              lume input myvm drag 10,10 300,300
              lume input myvm --json '[{"action":"key","keys":"cmd+space"},{"action":"type","text":"Terminal\\n"}]'
            """
    )

    @Argument(help: "Name of the virtual machine", completion: .custom(completeVMName))
    var name: String

    @Argument(help: "Action: click|double-click|right-click|move|drag|scroll|type|key|wait, then its arguments")
    var args: [String] = []

    @Option(name: .customLong("json"), help: "JSON array of actions instead of positional args")
    var json: String?

    @Option(name: .customLong("at"), help: "x,y position for scroll")
    var at: String?

    @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
    var storage: String?

    func xy(_ s: String) throws -> (Int, Int) {
        let p = s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard p.count == 2 else { throw ValidationError("expected x,y but got '\(s)'") }
        return (p[0], p[1])
    }

    func parseActions() throws -> [VMInputAction] {
        if let json {
            return try JSONDecoder().decode([VMInputAction].self, from: Data(json.utf8))
        }
        guard let verb = args.first else { throw ValidationError("missing action") }
        let rest = Array(args.dropFirst())
        let action = verb.replacingOccurrences(of: "-", with: "_")
        func num(_ i: Int) throws -> Int {
            guard i < rest.count, let v = Int(rest[i]) else { throw ValidationError("\(verb) needs x y") }
            return v
        }
        switch action {
        case "click", "double_click", "right_click", "move":
            if rest.count == 1 { let (x, y) = try xy(rest[0]); return [VMInputAction(action: action, x: x, y: y)] }
            return [VMInputAction(action: action, x: try num(0), y: try num(1))]
        case "drag":
            guard rest.count == 2 else { throw ValidationError("drag needs x1,y1 x2,y2") }
            let (x, y) = try xy(rest[0]); let (tx, ty) = try xy(rest[1])
            return [VMInputAction(action: "drag", x: x, y: y, toX: tx, toY: ty)]
        case "scroll":
            let (x, y) = try at.map(xy) ?? (0, 0)
            return [VMInputAction(action: "scroll", x: x, y: y, direction: rest.first ?? "down",
                                  amount: rest.count > 1 ? Int(rest[1]) : 3)]
        case "type":
            return [VMInputAction(action: "type", text: rest.joined(separator: " "))]
        case "key", "hotkey":
            return rest.map { VMInputAction(action: "key", keys: $0) }
        case "wait":
            return [VMInputAction(action: "wait", milliseconds: rest.first.flatMap(Int.init) ?? 500)]
        default:
            throw ValidationError("unknown action '\(verb)'")
        }
    }

    @MainActor
    func run() async throws {
        let log = try await VMControl.perform(name: name, storage: storage, actions: try parseActions())
        for line in log { print(line) }
    }
}

struct ImportUTM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import-utm",
        abstract: "Import an Apple-virtualization macOS VM from a UTM bundle (.utm)",
        discussion: """
            Copies the boot disk, auxiliary storage (NVRAM), hardware model and machine
            identifier into a new VM. On the same APFS volume the disk is cloned
            (copy-on-write, instant, no extra space); the UTM bundle is never modified.
            A fresh MAC address is generated so both VMs can coexist.
            """
    )

    @Argument(help: "Path to the .utm bundle")
    var utmPath: String

    @Option(help: "Name for the new VM (default: UTM VM name)")
    var name: String?

    @Option(name: .customLong("storage"), help: "VM storage location to use")
    var storage: String?

    @Option(help: "CPU count (default: host-friendly 4)")
    var cpu: Int = 4

    @Option(help: "Memory, e.g. 8GB (default: UTM setting)")
    var memory: String?

    @MainActor
    func run() async throws {
        let bundle = URL(fileURLWithPath: (utmPath as NSString).expandingTildeInPath)
        let plistURL = bundle.appendingPathComponent("config.plist")
        guard let plistData = FileManager.default.contents(atPath: plistURL.path),
              let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else { throw ValidationError("cannot read \(plistURL.path)") }
        guard (plist["Backend"] as? String) == "Apple" else {
            throw ValidationError("only UTM VMs with the Apple virtualization backend can be imported")
        }
        let system = plist["System"] as? [String: Any] ?? [:]
        let boot = system["Boot"] as? [String: Any] ?? [:]
        let osName = (boot["OperatingSystem"] as? String ?? "macOS").lowercased()
        guard osName == "macos" else { throw ValidationError("only macOS guests are supported (found \(osName))") }
        let mac = system["MacPlatform"] as? [String: Any] ?? [:]
        guard let hw = mac["HardwareModel"] as? Data, let mid = mac["MachineIdentifier"] as? Data else {
            throw ValidationError("UTM config has no HardwareModel/MachineIdentifier")
        }
        let auxName = mac["AuxiliaryStoragePath"] as? String ?? "AuxiliaryStorage"
        let drives = plist["Drive"] as? [[String: Any]] ?? []
        guard let bootImage = drives.first?["ImageName"] as? String else { throw ValidationError("no drives in UTM config") }
        let dataDir = bundle.appendingPathComponent("Data")
        let diskSrc = dataDir.appendingPathComponent(bootImage)
        let auxSrc = dataDir.appendingPathComponent(auxName)
        let info = plist["Information"] as? [String: Any] ?? [:]
        let vmName = name ?? (info["Name"] as? String ?? bundle.deletingPathExtension().lastPathComponent)

        var display = "1920x1200"
        if let d = (plist["Display"] as? [[String: Any]])?.first,
           let w = d["WidthPixels"] as? Int, let h = d["HeightPixels"] as? Int { display = "\(w)x\(h)" }
        var memBytes = UInt64((system["MemorySize"] as? Int ?? 8192)) * 1024 * 1024
        if let memory { memBytes = try parseSize(memory) }

        let home = Home()
        let vmDir = try home.getVMDirectory(vmName, storage: storage)
        guard !vmDir.exists() else { throw ValidationError("VM '\(vmName)' already exists") }
        try FileManager.default.createDirectory(atPath: vmDir.dir.path, withIntermediateDirectories: true)
        do {
            print("Cloning disk \(diskSrc.lastPathComponent) -> \(vmDir.diskPath.path)")
            try cloneOrCopy(diskSrc.path, vmDir.diskPath.path)
            try cloneOrCopy(auxSrc.path, vmDir.nvramPath.path)
            let diskSize = (try FileManager.default.attributesOfItem(atPath: vmDir.diskPath.path)[.size] as? UInt64) ?? 0
            var config = try VMConfig(
                os: "macOS", cpuCount: cpu, memorySize: memBytes, diskSize: diskSize,
                macAddress: VZMACAddressHelper.random(), display: display,
                hardwareModel: hw, machineIdentifier: mid)
            config.setNetworkMode(.preferred)
            try vmDir.saveConfig(config)
        } catch {
            try? FileManager.default.removeItem(atPath: vmDir.dir.path)
            throw error
        }
        print("Imported '\(vmName)' (\(display), \(cpu) CPU, \(memBytes / 1024 / 1024) MB). Start it with: lume run \(vmName)")
    }

    private func cloneOrCopy(_ src: String, _ dst: String) throws {
        if clonefile(src, dst, 0) == 0 { return }
        try FileManager.default.copyItem(atPath: src, toPath: dst)
    }
}

enum VZMACAddressHelper {
    static func random() -> String {
        // locally administered, unicast
        var b = (0..<6).map { _ in UInt8.random(in: 0...255) }
        b[0] = (b[0] & 0xFC) | 0x02
        return b.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}
