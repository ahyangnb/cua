import ArgumentParser
import CoreWLAN
import Foundation
import Security
import Virtualization

/// Represents the networking mode for a virtual machine.
///
/// Supports Wi-Fi-only bridged, NAT, other bridged and gateway networking modes.
/// Bridged networking allows the VM to get its own IP on the LAN via DHCP,
/// bypassing the host's routing table entirely. Gateway networking connects
/// the VM to a user-mode network gateway (Cua's `cua-netgw`) through a
/// datagram socket, so the gateway decides what the guest may reach.
///
/// Usage:
///   - `"wifi"` → `.wifi` (bridge the host Wi-Fi interface)
///   - `"nat"` → `.nat`
///   - `"bridged"` → `.bridged(interface: nil)` (auto-select first available)
///   - `"bridged:en0"` → `.bridged(interface: "en0")` (specific interface)
///   - `"gateway:/path/net.sock"` → `.gateway(socket: "/path/net.sock")`: the
///     gateway's datagram socket (vfkit protocol). Its control socket,
///     which reports the guest's address, is `control.sock` in the same
///     folder.
enum NetworkMode: Equatable, CustomStringConvertible {
    case wifi
    case nat
    case bridged(interface: String?)
    case gateway(socket: String)

    // Only newly created VMs use this preference. Explicit choices never fall back.
    static var preferred: NetworkMode {
        (try? NetworkMode.wifi.bridgeInterface()) == nil ? .nat : .wifi
    }

    func bridgeInterface() throws -> VZBridgedNetworkInterface {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.vm.networking" as CFString, nil) as? Bool == true
        else { throw VMConfigError.bridgedNetworkingRequiresEntitlement }

        let available = VZBridgedNetworkInterface.networkInterfaces
        let requested: String?
        let match: VZBridgedNetworkInterface?
        switch self {
        case .wifi:
            // Localized display names can be renamed. Match the BSD device name instead.
            let wifi = CWWiFiClient.shared().interfaceNames() ?? []
            requested = "Wi-Fi"
            match = available.first { wifi.contains($0.identifier) }
        case .bridged(let name):
            requested = name
            match = available.first { name == nil || $0.identifier == name }
        default:
            throw ValidationError("Expected a bridged network mode")
        }
        guard let match else {
            throw VMConfigError.noBridgeInterfaceFound(
                requested: requested,
                available: available.isEmpty ? "none" : available.map { $0.identifier }.joined(separator: ", "))
        }
        return match
    }

    /// Parse a network mode string.
    ///
    /// Accepted formats:
    ///   - `"wifi"` → Wi-Fi-only bridged mode
    ///   - `"nat"` → NAT mode
    ///   - `"bridged"` → Bridged mode with auto-detected interface
    ///   - `"bridged:<interface>"` → Bridged mode on a specific interface (e.g. `"bridged:en0"`)
    ///
    /// - Parameter string: The string to parse.
    /// - Returns: A `NetworkMode` value, or `nil` if the string is invalid.
    static func parse(_ string: String) -> NetworkMode? {
        let lowercased = string.lowercased()

        if lowercased == "wifi" || lowercased == "wifi-only" {
            return .wifi
        }

        if lowercased == "nat" {
            return .nat
        }

        if lowercased == "bridged" {
            return .bridged(interface: nil)
        }

        if lowercased.hasPrefix("gateway:") {
            let socket = String(string.dropFirst("gateway:".count))
            // An absolute socket path is required: the VM runs in another
            // process's working directory.
            guard socket.hasPrefix("/") else { return nil }
            return .gateway(socket: socket)
        }

        if lowercased.hasPrefix("bridged:") {
            let interface = String(string.dropFirst("bridged:".count))
            guard !interface.isEmpty else {
                return .bridged(interface: nil)
            }
            return .bridged(interface: interface)
        }

        return nil
    }

    var description: String {
        switch self {
        case .wifi:
            return "wifi"
        case .nat:
            return "nat"
        case .bridged(let interface):
            if let interface = interface {
                return "bridged:\(interface)"
            }
            return "bridged"
        case .gateway(let socket):
            return "gateway:\(socket)"
        }
    }

    /// Refuses a mode that only makes sense for one run: a gateway's socket
    /// lives as long as that run's gateway, so it is never stored with a VM.
    func checkStorable() throws {
        switch self {
        case .nat: return
        case .wifi, .bridged: _ = try bridgeInterface()
        case .gateway:
            throw ValidationError(
                "gateway networking is chosen per run (lume run --network gateway:<socket path>), not stored with the VM"
            )
        }
    }

    /// The gateway's control socket (`control.sock` beside its network
    /// socket), for gateway mode.
    var gatewayControlSocket: String? {
        guard case .gateway(let socket) = self else { return nil }
        return (socket as NSString).deletingLastPathComponent + "/control.sock"
    }

    /// The string representation used for config persistence.
    var configString: String {
        return description
    }
}

// MARK: - Codable

extension NetworkMode: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let mode = NetworkMode.parse(string) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid network mode: \(string). Expected 'wifi', 'nat', 'bridged', 'bridged:<interface>' or 'gateway:<socket path>'."
            )
        }
        self = mode
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(configString)
    }
}
