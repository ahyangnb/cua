import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - LocalVM agent control
//
// Screen + input primitives used by AI agents (CLI `lume screenshot` / `lume input`,
// HTTP `/lume/vms/:name/screenshot` + `/lume/vms/:name/input`, and MCP tools).
// Each call opens its own short-lived VNC client against the VNC server that the
// running VM process already exposes, so it works from any process.

enum VMControlError: Error, LocalizedError {
    case notRunning(String)
    case noVNC(String)
    case badAction(String)

    var errorDescription: String? {
        switch self {
        case .notRunning(let name): return "VM '\(name)' is not running"
        case .noVNC(let name): return "VM '\(name)' has no VNC server (start it with VNC enabled)"
        case .badAction(let msg): return msg
        }
    }
}

/// One input action an agent can perform. Coordinates are in screenshot pixels
/// (the VNC framebuffer size, reported by `screenshot`).
struct VMInputAction: Codable {
    /// click | double_click | right_click | move | drag | scroll | type | key | wait
    let action: String
    var x: Int? = nil
    var y: Int? = nil
    var toX: Int? = nil
    var toY: Int? = nil
    /// For `type`.
    var text: String? = nil
    /// For `key`: e.g. "return", "cmd+space", "cmd+shift+4", "a".
    var keys: String? = nil
    /// For `scroll`: up | down | left | right.
    var direction: String? = nil
    var amount: Int? = nil
    /// For `wait`.
    var milliseconds: Int? = nil
}

struct VMScreenshot {
    /// Encoded image bytes (PNG by default, JPEG when a quality is given).
    let png: Data
    var mimeType: String = "image/png"
    let width: Int
    let height: Int
}

@MainActor
enum VMControl {
    /// Resolve the VNC endpoint (host, port, password) of a running VM.
    static func vncEndpoint(name: String, storage: String?) throws -> (String, UInt16, String) {
        let details = try LumeController().getDetails(name: name, storage: storage)
        guard details.status == "running" else { throw VMControlError.notRunning(name) }
        guard let url = details.vncUrl,
              let comps = URLComponents(string: url.replacingOccurrences(of: "vnc://", with: "http://")),
              let port = comps.port
        else { throw VMControlError.noVNC(name) }
        let password = comps.password ?? ""
        return (comps.host ?? "127.0.0.1", UInt16(port), password)
    }

    static func withClient<T>(name: String, storage: String?, _ body: (VNCClient) async throws -> T) async throws -> T {
        let (host, port, password) = try vncEndpoint(name: name, storage: storage)
        let client = VNCClient(host: host, port: port, password: password)
        try await client.connect()
        try await client.handshake()
        defer { Task { await client.disconnect() } }
        return try await body(client)
    }

    /// Capture the VM screen as PNG. `maxWidth` downsizes (keeps aspect) for cheaper LLM input;
    /// coordinates for `input` stay in full framebuffer pixels unless the caller rescales.
    static func screenshot(name: String, storage: String?, maxWidth: Int? = nil, jpegQuality: Double? = nil) async throws -> VMScreenshot {
        let image = try await withClient(name: name, storage: storage) { client in
            try await client.captureFramebuffer()
        }
        var out = image
        if let maxWidth, maxWidth > 0, image.width > maxWidth {
            let scale = Double(maxWidth) / Double(image.width)
            let w = maxWidth
            let h = Int(Double(image.height) * scale)
            if let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                if let scaled = ctx.makeImage() { out = scaled }
            }
        }
        let data = NSMutableData()
        let type = jpegQuality == nil ? UTType.png : UTType.jpeg
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw VMControlError.badAction("image encoder unavailable")
        }
        var props: [CFString: Any] = [:]
        if let q = jpegQuality { props[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(q, 1.0)) }
        CGImageDestinationAddImage(dest, out, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw VMControlError.badAction("image encoding failed") }
        return VMScreenshot(png: data as Data, mimeType: type.preferredMIMEType ?? "image/png",
                            width: image.width, height: image.height)
    }

    /// Run a list of input actions in one VNC session. Returns a short log.
    static func perform(name: String, storage: String?, actions: [VMInputAction]) async throws -> [String] {
        try await withClient(name: name, storage: storage) { client in
            var log: [String] = []
            for a in actions {
                try await run(a, on: client)
                log.append(describe(a))
            }
            // let the last events flush before the connection closes
            try await Task.sleep(nanoseconds: 150_000_000)
            return log
        }
    }

    private static func describe(_ a: VMInputAction) -> String {
        switch a.action {
        case "type": return "type \(a.text?.count ?? 0) chars"
        case "key": return "key \(a.keys ?? "")"
        case "scroll": return "scroll \(a.direction ?? "down") x\(a.amount ?? 3)"
        case "wait": return "wait \(a.milliseconds ?? 500)ms"
        case "drag": return "drag (\(a.x ?? 0),\(a.y ?? 0))->(\(a.toX ?? 0),\(a.toY ?? 0))"
        default: return "\(a.action) (\(a.x ?? 0),\(a.y ?? 0))"
        }
    }

    private static func ms(_ v: UInt64) async throws { try await Task.sleep(nanoseconds: v * 1_000_000) }

    private static func point(_ a: VMInputAction) throws -> (UInt16, UInt16) {
        guard let x = a.x, let y = a.y else { throw VMControlError.badAction("\(a.action) needs x and y") }
        return (UInt16(clamping: max(0, x)), UInt16(clamping: max(0, y)))
    }

    private static func click(_ c: VNCClient, _ x: UInt16, _ y: UInt16, mask: UInt8) async throws {
        try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
        try await ms(40)
        try await c.sendPointerEvent(x: x, y: y, buttonMask: mask)
        try await ms(80)
        try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
    }

    private static func run(_ a: VMInputAction, on c: VNCClient) async throws {
        switch a.action {
        case "click", "left_click":
            let (x, y) = try point(a)
            try await click(c, x, y, mask: 1)
        case "right_click":
            let (x, y) = try point(a)
            try await click(c, x, y, mask: 4)
        case "double_click":
            let (x, y) = try point(a)
            try await click(c, x, y, mask: 1)
            try await ms(60)
            try await click(c, x, y, mask: 1)
        case "move", "mouse_move":
            let (x, y) = try point(a)
            try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
        case "drag":
            let (x, y) = try point(a)
            guard let tx = a.toX, let ty = a.toY else { throw VMControlError.badAction("drag needs toX and toY") }
            try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
            try await ms(50)
            try await c.sendPointerEvent(x: x, y: y, buttonMask: 1)
            let steps = 12
            for i in 1...steps {
                let px = Double(x) + (Double(tx) - Double(x)) * Double(i) / Double(steps)
                let py = Double(y) + (Double(ty) - Double(y)) * Double(i) / Double(steps)
                try await c.sendPointerEvent(x: UInt16(clamping: Int(px)), y: UInt16(clamping: Int(py)), buttonMask: 1)
                try await ms(25)
            }
            try await c.sendPointerEvent(x: UInt16(clamping: tx), y: UInt16(clamping: ty), buttonMask: 0)
        case "scroll":
            // RFB wheel: button 4 = up, 5 = down, 6 = left, 7 = right
            let x = UInt16(clamping: a.x ?? 0), y = UInt16(clamping: a.y ?? 0)
            let mask: UInt8
            switch (a.direction ?? "down").lowercased() {
            case "up": mask = 8
            case "left": mask = 32
            case "right": mask = 64
            default: mask = 16
            }
            try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
            for _ in 0..<max(1, a.amount ?? 3) {
                try await c.sendPointerEvent(x: x, y: y, buttonMask: mask)
                try await c.sendPointerEvent(x: x, y: y, buttonMask: 0)
                try await ms(30)
            }
        case "type":
            guard let text = a.text else { throw VMControlError.badAction("type needs text") }
            for ch in text {
                if ch == "\n" { try await tap(c, X11Keysym.returnKey.rawValue, mods: []); continue }
                if ch == "\t" { try await tap(c, X11Keysym.tab.rawValue, mods: []); continue }
                let (sym, shift) = keysymFor(ch)
                try await tap(c, sym, mods: shift ? [X11Keysym.shiftL.rawValue] : [])
                try await ms(15)
            }
        case "key", "hotkey":
            guard let keys = a.keys, !keys.isEmpty else { throw VMControlError.badAction("key needs keys, e.g. cmd+space") }
            let (sym, mods) = try parseCombo(keys)
            try await tap(c, sym, mods: mods, hold: mods.isEmpty ? 30 : 150)
        case "wait":
            try await ms(UInt64(max(0, min(a.milliseconds ?? 500, 30_000))))
        default:
            throw VMControlError.badAction(
                "unknown action '\(a.action)'; use click, double_click, right_click, move, drag, scroll, type, key, wait")
        }
    }

    private static func tap(_ c: VNCClient, _ sym: UInt32, mods: [UInt32], hold: UInt64 = 30) async throws {
        for m in mods { try await c.sendKeyEvent(key: m, down: true) }
        try await c.sendKeyEvent(key: sym, down: true)
        try await ms(hold)
        try await c.sendKeyEvent(key: sym, down: false)
        for m in mods.reversed() { try await c.sendKeyEvent(key: m, down: false) }
    }

    private static func keysymFor(_ ch: Character) -> (UInt32, Bool) {
        if let v = ch.unicodeScalars.first?.value, ch.unicodeScalars.count == 1, v > 0x7E {
            // Unicode keysym (works for Latin-1 directly, others via 0x01000000 range)
            return (v <= 0xFF ? v : 0x0100_0000 | v, false)
        }
        return charToKeysym(ch)
    }

    /// Parse "cmd+shift+4" / "return" / "ctrl+c" into (keysym, modifier keysyms).
    /// Apple's VNC server maps XK_Alt to Command and XK_Meta to Option.
    static func parseCombo(_ combo: String) throws -> (UInt32, [UInt32]) {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, !keyName.isEmpty else { throw VMControlError.badAction("empty key combo") }
        var mods: [UInt32] = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "meta", "super", "win": mods.append(X11Keysym.altL.rawValue)
            case "opt", "option", "alt": mods.append(X11Keysym.metaL.rawValue)
            case "ctrl", "control": mods.append(X11Keysym.controlL.rawValue)
            case "shift": mods.append(X11Keysym.shiftL.rawValue)
            default: throw VMControlError.badAction("unknown modifier '\(m)'")
            }
        }
        let named: [String: UInt32] = [
            "return": 0xff0d, "enter": 0xff0d, "tab": 0xff09, "esc": 0xff1b, "escape": 0xff1b,
            "space": 0x20, "backspace": 0xff08, "delete": 0xff08, "forwarddelete": 0xffff, "del": 0xffff,
            "left": 0xff51, "up": 0xff52, "right": 0xff53, "down": 0xff54,
            "home": 0xff50, "end": 0xff57, "pageup": 0xff55, "pagedown": 0xff56,
            "f1": 0xffbe, "f2": 0xffbf, "f3": 0xffc0, "f4": 0xffc1, "f5": 0xffc2, "f6": 0xffc3,
            "f7": 0xffc4, "f8": 0xffc5, "f9": 0xffc6, "f10": 0xffc7, "f11": 0xffc8, "f12": 0xffc9,
        ]
        if let sym = named[keyName] { return (sym, mods) }
        if keyName.count == 1, let ch = keyName.first {
            let (sym, shift) = charToKeysym(ch)
            if shift && !mods.contains(X11Keysym.shiftL.rawValue) { mods.append(X11Keysym.shiftL.rawValue) }
            return (sym, mods)
        }
        throw VMControlError.badAction("unknown key '\(keyName)'")
    }
}
