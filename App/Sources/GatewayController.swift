import AppKit
import Foundation

@MainActor
final class GatewayController: ObservableObject {
    static let statePath = "/var/run/vpn-gateway.state"

    // Innstillinger (lagres mellom hver gang appen åpnes)
    @Published var mode: GatewayMode { didSet { save(); schedulePreview() } }
    @Published var target: String { didSet { save(); schedulePreview() } }
    @Published var lanInterface: String { didSet { save(); schedulePreview() } }
    @Published var keepAwake: Bool { didSet { save(); updateCaffeinate() } }

    // Tilstand
    @Published private(set) var active: GatewayInfo?
    @Published private(set) var preview: GatewayInfo?
    @Published private(set) var previewError: String?
    @Published private(set) var interfaces: [NetInterface] = []
    @Published private(set) var busy = false
    @Published private(set) var vpnWarning: String?
    @Published private(set) var log = ""
    @Published var errorMessage: String?

    private var previewTask: Task<Void, Never>?
    private var monitorTimer: Timer?
    private var caffeinate: Process?

    init() {
        let d = UserDefaults.standard
        mode = GatewayMode(rawValue: d.string(forKey: "mode") ?? "") ?? .resource
        target = d.string(forKey: "target") ?? ""
        lanInterface = d.string(forKey: "lanInterface") ?? ""
        keepAwake = d.object(forKey: "keepAwake") as? Bool ?? true

        refreshActive()
        updateCaffeinate()
        schedulePreview()
        Task { await loadInterfaces() }

        monitorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.monitor() }
        }
    }

    // MARK: - Avledede verdier

    var isActive: Bool { active != nil }

    var trimmedTarget: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }

    var effectiveTarget: String { mode.scriptTarget ?? trimmedTarget }

    var canStart: Bool {
        guard !busy, !isActive else { return false }
        return mode != .resource || Instructions.isValidTarget(trimmedTarget)
    }

    /// «Wi-Fi (en0)» hvis kortet er kjent, ellers bare «en0».
    func describeInterface(_ device: String) -> String {
        guard !device.isEmpty else { return "?" }
        if let iface = interfaces.first(where: { $0.device == device }) {
            return "\(iface.name) (\(device))"
        }
        return device
    }

    private var scriptPath: String {
        Bundle.main.path(forResource: "vpn-gateway", ofType: "sh") ?? ""
    }

    // MARK: - Start / stopp

    func start() async {
        guard canStart else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }

        var args = ["start", effectiveTarget]
        if !lanInterface.isEmpty { args.append(lanInterface) }
        let result = await runScriptAsAdmin(args)
        record(mode == .resource ? "Start (\(effectiveTarget))" : "Start (\(mode.title))", result)
        refreshActive()

        if result.status == 0 {
            vpnWarning = nil
            updateCaffeinate()
        } else if !result.cancelled {
            errorMessage = Shell.cleanError(result.err)
        }
    }

    func stop() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }

        let result = await runScriptAsAdmin(["stop"])
        record("Stopp", result)
        refreshActive()

        if !isActive {
            vpnWarning = nil
            updateCaffeinate()
            schedulePreview()
        } else if !result.cancelled {
            errorMessage = Shell.cleanError(result.err)
        }
    }

    private func runScriptAsAdmin(_ args: [String]) async -> CommandResult {
        guard !scriptPath.isEmpty else {
            return CommandResult(status: -1, out: "", err: "Fant ikke vpn-gateway.sh i appen.")
        }
        return await Shell.runAsAdmin(
            ["/bin/bash", scriptPath] + args,
            prompt: "Mac as Gateway må endre nettverksinnstillingene på Macen."
        )
    }

    // MARK: - Forhåndssjekk

    func schedulePreview() {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            await self?.updatePreview()
        }
    }

    func updatePreview() async {
        guard !isActive else { return }
        if mode == .resource {
            if trimmedTarget.isEmpty {
                preview = nil
                previewError = nil
                return
            }
            if !Instructions.isValidTarget(trimmedTarget) {
                preview = nil
                previewError = "Skriv en IP-adresse (10.20.30.40) eller et subnett (10.20.0.0/16)."
                return
            }
        }
        guard !scriptPath.isEmpty else { return }

        var args = [scriptPath, "detect", effectiveTarget]
        if !lanInterface.isEmpty { args.append(lanInterface) }
        let requested = effectiveTarget
        let result = await Shell.run("/bin/bash", args)
        guard requested == effectiveTarget else { return } // innstillingene er endret i mellomtiden

        if result.status == 0 {
            preview = GatewayInfo(Shell.parseKeyValues(result.out))
            previewError = nil
        } else {
            preview = nil
            previewError = Shell.cleanError(result.err)
        }
    }

    // MARK: - Nettverkskort

    func loadInterfaces() async {
        let hw = await Shell.run("/usr/sbin/networksetup", ["-listallhardwareports"])
        var names: [(device: String, name: String)] = []
        var currentPort: String?
        for line in hw.out.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") {
                currentPort = String(line.dropFirst("Hardware Port: ".count))
            } else if line.hasPrefix("Device: "), let port = currentPort {
                names.append((String(line.dropFirst("Device: ".count)), port))
                currentPort = nil
            }
        }

        var found: [NetInterface] = []
        for entry in names {
            let r = await Shell.run("/usr/sbin/ipconfig", ["getifaddr", entry.device])
            let ip = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if r.status == 0, !ip.isEmpty {
                found.append(NetInterface(device: entry.device, name: entry.name, ip: ip))
            }
        }
        interfaces = found
        if !lanInterface.isEmpty, !found.contains(where: { $0.device == lanInterface }) {
            lanInterface = ""
        }
    }

    // MARK: - Overvåking

    func refreshActive() {
        if let text = try? String(contentsOfFile: Self.statePath, encoding: .utf8) {
            active = GatewayInfo(Shell.parseKeyValues(text))
        } else {
            active = nil
        }
    }

    private func monitor() async {
        let wasActive = isActive
        refreshActive()

        guard let a = active else {
            if wasActive {
                // Stoppet utenfor appen (f.eks. i Terminal)
                vpnWarning = nil
                updateCaffeinate()
                schedulePreview()
            }
            return
        }
        if !wasActive { updateCaffeinate() }

        let message = await checkHealth(a)
        guard isActive else { return }

        if let message {
            if vpnWarning == nil { NSSound.beep() }
            vpnWarning = message
        } else {
            vpnWarning = nil
        }
    }

    /// Returnerer en advarsel hvis oppsettet ikke lenger stemmer med det som ble startet.
    private func checkHealth(_ a: GatewayInfo) async -> String? {
        switch a.mode {
        case .resource:
            let iface = Shell.routeInterface(
                await Shell.run("/sbin/route", ["-n", "get", Instructions.split(a.target).net]).out)
            if iface == a.vpnIf { return nil }
            return "Ressursen nås ikke lenger via \(a.vpnIf) (\(iface.isEmpty ? "ingen rute" : "nå via \(iface)")). "
                + "VPN-en kan ha falt ut eller koblet til på nytt. Stopp og start gatewayen på nytt."

        case .vpn:
            for tunnel in a.vpnIfs {
                let r = await Shell.run("/sbin/ifconfig", [tunnel])
                if r.status != 0 || !r.out.contains("inet ") {
                    return "VPN-tunnelen \(tunnel) er borte. VPN-en har falt ut eller koblet til på nytt, "
                        + "og trafikken fra den andre enheten går nå ut på vanlig internett. Stopp gatewayen, eller koble til VPN-en og start på nytt."
                }
            }
            if a.fullTunnel {
                let iface = Shell.routeInterface(await Shell.run("/sbin/route", ["-n", "get", "1.1.1.1"]).out)
                if !Self.isTunnel(iface) {
                    return "VPN-en sender ikke lenger internett-trafikken gjennom tunnelen (går nå via \(iface.isEmpty ? "ingen rute" : iface)). "
                        + "Trafikken fra den andre enheten går ut på vanlig internett. Stopp gatewayen, eller koble til VPN-en og start på nytt."
                }
            }
            return nil

        case .plain:
            let iface = Shell.routeInterface(await Shell.run("/sbin/route", ["-n", "get", "1.1.1.1"]).out)
            if Self.isTunnel(iface) {
                return "En VPN som sender all trafikk gjennom tunnelen (\(iface)) er koblet til på Macen. "
                    + "Den andre enheten får trolig ikke nett. Koble fra VPN-en, eller stopp og start på nytt med «Alt via VPN»."
            }
            return nil
        }
    }

    static func isTunnel(_ iface: String) -> Bool {
        iface.hasPrefix("utun") || iface.hasPrefix("ppp") || iface.hasPrefix("ipsec")
    }

    // MARK: - Hold Macen våken

    private func updateCaffeinate() {
        if keepAwake && isActive {
            guard caffeinate == nil else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            // -w: avslutt automatisk når appen avsluttes
            p.arguments = ["-i", "-w", String(ProcessInfo.processInfo.processIdentifier)]
            if (try? p.run()) != nil { caffeinate = p }
        } else {
            caffeinate?.terminate()
            caffeinate = nil
        }
    }

    // MARK: - Diverse

    func clearLog() { log = "" }

    private func record(_ what: String, _ result: CommandResult) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        var entry: String
        if result.cancelled {
            entry = "[\(time)] \(what): avbrutt\n"
        } else {
            entry = "[\(time)] \(what): \(result.status == 0 ? "OK" : "feilet")\n"
            let out = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.isEmpty { entry += out + "\n" }
            if result.status != 0 { entry += Shell.cleanError(result.err) + "\n" }
        }
        log += entry + "\n"
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(mode.rawValue, forKey: "mode")
        d.set(target, forKey: "target")
        d.set(lanInterface, forKey: "lanInterface")
        d.set(keepAwake, forKey: "keepAwake")
    }
}
