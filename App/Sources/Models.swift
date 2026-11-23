import Foundation

enum GatewayMode: String, CaseIterable, Identifiable {
    case resource
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .resource: return "Én ressurs"
        case .full: return "Full tunnel"
        }
    }

    var explanation: String {
        switch self {
        case .resource:
            return "Bare trafikk til ressursen (en IP-adresse eller et subnett) går via VPN-en. Den andre enheten får en egen rute, og alt annet går som før."
        case .full:
            return "All trafikk fra den andre enheten går via VPN-en. Krever at VPN-en på Macen selv er full-tunnel."
        }
    }
}

struct NetInterface: Identifiable, Hashable {
    let device: String
    let name: String
    let ip: String

    var id: String { device }
    var label: String { "\(name) (\(device)) – \(ip)" }
}

/// Resultatet av `vpn-gateway.sh detect`, eller innholdet i tilstandsfilen når gatewayen kjører.
struct GatewayInfo: Equatable {
    var target = ""
    var vpnIf = ""
    var lanIf = ""
    var lanIp = ""
    var lanMask = ""
    var mtu = ""
    var mss = ""
    var vpnDns = ""
    var warning = ""
    var started: Date?

    var isFull: Bool { target == "full" }

    init(_ kv: [String: String]) {
        target = kv["TARGET"] ?? ""
        vpnIf = kv["VPN_IF"] ?? ""
        lanIf = kv["LAN_IF"] ?? ""
        lanIp = kv["LAN_IP"] ?? ""
        lanMask = kv["LAN_MASK"] ?? ""
        mtu = kv["MTU"] ?? ""
        mss = kv["MSS"] ?? ""
        vpnDns = kv["VPN_DNS"] ?? ""
        warning = kv["WARN"] ?? ""
        if let s = kv["STARTED"], let t = TimeInterval(s) {
            started = Date(timeIntervalSince1970: t)
        }
    }
}

enum ClientOS: String, CaseIterable, Identifiable {
    case windows
    case mac
    case linux

    var id: String { rawValue }

    var title: String {
        switch self {
        case .windows: return "Windows"
        case .mac: return "macOS"
        case .linux: return "Linux"
        }
    }

    var note: String {
        switch self {
        case .windows:
            return "Kjør i ledetekst (cmd) som administrator. Ruten forsvinner ved omstart; legg til -p etter «route» for at den skal bli værende."
        case .mac:
            return "Kjør i Terminal. Ruten forsvinner ved omstart."
        case .linux:
            return "Kjør i en terminal. Ruten forsvinner ved omstart."
        }
    }
}

enum Instructions {
    struct RouteCommands {
        let add: String
        let remove: String
    }

    static func split(_ target: String) -> (net: String, prefix: Int) {
        let parts = target.split(separator: "/")
        let net = parts.first.map(String.init) ?? target
        let prefix = parts.count > 1 ? (Int(parts[1]) ?? 32) : 32
        return (net, prefix)
    }

    static func mask(_ prefix: Int) -> String {
        let p = max(0, min(32, prefix))
        let bits: UInt32 = p == 0 ? 0 : UInt32.max << UInt32(32 - p)
        return [24, 16, 8, 0]
            .map { String((bits >> UInt32($0)) & 0xFF) }
            .joined(separator: ".")
    }

    static func routes(for os: ClientOS, target: String, gateway: String) -> RouteCommands {
        let (net, prefix) = split(target)
        switch os {
        case .windows:
            return RouteCommands(
                add: "route add \(net) mask \(mask(prefix)) \(gateway)",
                remove: "route delete \(net)"
            )
        case .mac:
            let kind = prefix == 32 ? "-host" : "-net"
            let dest = prefix == 32 ? net : "\(net)/\(prefix)"
            return RouteCommands(
                add: "sudo route -n add \(kind) \(dest) \(gateway)",
                remove: "sudo route -n delete \(kind) \(dest)"
            )
        case .linux:
            let dest = prefix == 32 ? net : "\(net)/\(prefix)"
            return RouteCommands(
                add: "sudo ip route add \(dest) via \(gateway)",
                remove: "sudo ip route del \(dest)"
            )
        }
    }

    static func isValidTarget(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        if parts.count == 2 {
            guard isDigits(parts[1]), let p = Int(parts[1]), (1...32).contains(p) else { return false }
        }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { o in
            guard isDigits(o), o.count <= 3, let v = Int(o) else { return false }
            return (0...255).contains(v)
        }
    }

    private static func isDigits(_ s: Substring) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
