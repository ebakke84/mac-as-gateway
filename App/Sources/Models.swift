import Foundation

enum GatewayMode: String, CaseIterable, Identifiable {
    case resource
    case vpn = "full"
    case plain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .resource: return "Én ressurs via VPN"
        case .vpn: return "Alt via VPN"
        case .plain: return "Ren gateway"
        }
    }

    var explanation: String {
        switch self {
        case .resource:
            return "Bare trafikk til ressursen (en IP-adresse eller et subnett) går via Macen og inn i VPN-en. Den andre enheten får en egen rute, og alt annet går som før."
        case .vpn:
            return "Den andre enheten bruker Macen som gateway, og trafikken går gjennom VPN-en. Er VPN-en split-tunnel, går det VPN-en ikke ruter ut på vanlig internett."
        case .plain:
            return "Den andre enheten bruker Macen som gateway, men trafikken går ut på vanlig internett. VPN-en brukes ikke."
        }
    }

    /// Argumentet scriptet får (for «Én ressurs» er det IP-adressen/subnettet).
    var scriptTarget: String? {
        switch self {
        case .resource: return nil
        case .vpn: return "full"
        case .plain: return "plain"
        }
    }

    var usesVPN: Bool { self != .plain }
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
    var mode: GatewayMode = .resource
    var target = ""
    var vpnIf = ""
    var vpnIfs: [String] = []
    var fullTunnel = false
    var uplinkIf = ""
    var router = ""
    var lanIf = ""
    var lanIp = ""
    var lanMask = ""
    var mtu = ""
    var mss = ""
    var vpnDns = ""
    var warning = ""
    var started: Date?

    /// Den andre enheten bruker Macen som gateway (ikke bare en rute til én ressurs).
    var isAllTraffic: Bool { mode != .resource }

    init(_ kv: [String: String]) {
        target = kv["TARGET"] ?? ""
        switch kv["MODE"] {
        case "vpn": mode = .vpn
        case "plain": mode = .plain
        case "resource": mode = .resource
        default: mode = target == "full" ? .vpn : .resource   // eldre tilstandsfil
        }
        vpnIf = kv["VPN_IF"] ?? ""
        vpnIfs = (kv["VPN_IFS"] ?? "").split(separator: ",").map(String.init)
        if vpnIfs.isEmpty, !vpnIf.isEmpty { vpnIfs = [vpnIf] }
        fullTunnel = kv["FULL_TUNNEL"] == "1"
        uplinkIf = kv["UPLINK_IF"] ?? ""
        router = kv["ROUTER"] ?? ""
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
