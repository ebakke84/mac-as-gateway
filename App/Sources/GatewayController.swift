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

    // DHCP-server på kabelporten
    @Published var dhcpEnabled: Bool { didSet { save(); schedulePreview() } }
    @Published var dhcpInterface: String { didSet { save(); schedulePreview() } }
    @Published var dhcpAddress: String { didSet { save(); schedulePreview() } }
    @Published var dhcpDNS: String { didSet { save(); schedulePreview() } }
    @Published var opt43Kind: Option43Kind { didSet { save(); schedulePreview() } }
    @Published var unifiController: String { didSet { save(); schedulePreview() } }
    @Published var opt43Hex: String { didSet { save(); schedulePreview() } }

    // Tilstand
    @Published private(set) var active: GatewayInfo?
    @Published private(set) var preview: GatewayInfo?
    @Published private(set) var previewError: String?
    @Published private(set) var interfaces: [NetInterface] = []
    @Published private(set) var hardwarePorts: [NetInterface] = []
    /// Kortet Macen selv bruker for å nå internett (første default-rute som ikke er en tunnel).
    @Published private(set) var uplinkDevice = ""
    @Published private(set) var leases: [DhcpLease] = []
    /// «active»/«inactive»: om det sitter kabel i DHCP-porten
    @Published private(set) var lanMedia = ""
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
        dhcpEnabled = d.bool(forKey: "dhcpEnabled")
        dhcpInterface = d.string(forKey: "dhcpInterface") ?? ""
        dhcpAddress = d.string(forKey: "dhcpAddress") ?? "192.168.50.1"
        dhcpDNS = d.string(forKey: "dhcpDNS") ?? ""
        opt43Kind = Option43Kind(rawValue: d.string(forKey: "opt43Kind") ?? "") ?? .none
        unifiController = d.string(forKey: "unifiController") ?? ""
        opt43Hex = d.string(forKey: "opt43Hex") ?? ""

        refreshActive()
        updateCaffeinate()
        schedulePreview()
        Task { await loadInterfaces() }

        monitorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.monitor() }
        }
        // Vis status, enheter og kabel med en gang, ikke først etter 5 sekunder
        Task { await monitor() }
    }

    // MARK: - Avledede verdier

    var isActive: Bool { active != nil }

    var trimmedTarget: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }

    var effectiveTarget: String { mode.scriptTarget ?? trimmedTarget }

    /// DHCP er bare mulig når andre enheter bruker Macen som gateway.
    var usesDHCP: Bool { dhcpEnabled && mode != .resource }

    var canStart: Bool {
        guard !busy, !isActive else { return false }
        if mode == .resource { return Instructions.isValidTarget(trimmedTarget) }
        if usesDHCP { return dhcpProblem == nil }
        return true
    }

    /// Feil i DHCP-innstillingene, eller nil hvis alt ser riktig ut.
    var dhcpProblem: String? {
        guard usesDHCP else { return nil }
        if dhcpInterface.isEmpty { return "Velg kabelporten DHCP-serveren skal kjøre på." }
        if !DhcpHelpers.isValidMacAddress(dhcpAddress.trimmed) {
            return "Skriv en gyldig adresse for Macen på kabelporten, f.eks. 192.168.50.1."
        }
        let dns = dhcpDNS.trimmed
        if !dns.isEmpty {
            let entries = dns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if entries.isEmpty { return "Skriv minst én DNS-adresse, eller la feltet stå tomt for automatisk." }
            for s in entries where !Instructions.isValidTarget(s) || s.contains("/") {
                return "Ugyldig DNS-adresse: \(s)"
            }
        }
        if opt43Kind == .unifi, unifiController.trimmed == dhcpAddress.trimmed {
            return "UniFi-kontrolleren kan ikke ha samme adresse som Macen på kabelporten."
        }
        switch opt43Kind {
        case .none: break
        case .unifi:
            if DhcpHelpers.unifiHex(unifiController.trimmed) == nil {
                return "Skriv IP-adressen til UniFi-kontrolleren."
            }
        case .hex:
            if !DhcpHelpers.isValidHex(opt43Hex) {
                return "Option 43 må være hex med et helt antall byte, f.eks. 0104c0a8010a."
            }
        }
        return nil
    }

    /// Option 43 slik den vil bli sendt (hex), eller nil.
    var opt43Preview: String? {
        switch opt43Kind {
        case .none: return nil
        case .unifi: return DhcpHelpers.unifiHex(unifiController.trimmed)
        case .hex: return DhcpHelpers.isValidHex(opt43Hex) ? DhcpHelpers.normalizedHex(opt43Hex) : nil
        }
    }

    /// Argumentene etter «start»/«detect».
    private var scriptArgs: [String] {
        var args = [effectiveTarget]
        if usesDHCP {
            args.append(dhcpInterface)
            args += ["--dhcp", dhcpAddress.trimmed]
            let dns = dhcpDNS.filter { !$0.isWhitespace }
            if !dns.isEmpty { args += ["--dns", dns] }
            switch opt43Kind {
            case .none: break
            case .unifi: args += ["--unifi", unifiController.trimmed]
            case .hex: args += ["--opt43", DhcpHelpers.normalizedHex(opt43Hex)]
            }
        } else if !lanInterface.isEmpty {
            args.append(lanInterface)
        }
        return args
    }

    /// Kabelporter som kan brukes til DHCP (alt unntatt Wi-Fi og Macens egen internettforbindelse).
    /// Ekte Ethernet-porter (innebygd, USB, Thunderbolt-adapter) først, Thunderbolt Bridge sist.
    /// Wi-Fi, Bluetooth PAN, iPhone/iPad USB og medlemmene av Thunderbolt Bridge
    /// («Thunderbolt 1», «Thunderbolt 2» …) er ikke kabelporter og tas ikke med.
    var dhcpPortChoices: [NetInterface] {
        let uplink = uplinkDevice.isEmpty ? (preview?.uplinkIf ?? "") : uplinkDevice
        let excluded = ["Wi-Fi", "Bluetooth", "iPhone", "iPad"]
        return hardwarePorts
            .filter { port in
                port.device != uplink
                    && !excluded.contains { port.name.localizedCaseInsensitiveContains($0) }
                    && port.name.range(of: #"^Thunderbolt \d+$"#, options: .regularExpression) == nil
            }
            .sorted { rank($0) < rank($1) }
    }

    private func rank(_ port: NetInterface) -> Int {
        let n = port.name.lowercased()
        if n.contains("ethernet") || n.contains("lan") { return 0 }
        if n.contains("thunderbolt bridge") { return 2 }
        return 1
    }

    /// «Wi-Fi (en0)» hvis kortet er kjent, ellers bare «en0».
    func describeInterface(_ device: String) -> String {
        guard !device.isEmpty else { return "?" }
        if let iface = hardwarePorts.first(where: { $0.device == device }) {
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

        let result = await runScriptAsAdmin(["start"] + scriptArgs)
        var what = mode == .resource ? "Start (\(effectiveTarget))" : "Start (\(mode.title))"
        if usesDHCP { what += " med DHCP på \(dhcpInterface)" }
        record(what, result)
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
        if let problem = dhcpProblem {
            preview = nil
            previewError = problem
            return
        }

        let requested = scriptArgs
        let result = await Shell.run("/bin/bash", [scriptPath, "detect"] + requested)
        guard requested == scriptArgs else { return } // innstillingene er endret i mellomtiden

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

        var all: [NetInterface] = []
        for entry in names {
            let r = await Shell.run("/usr/sbin/ipconfig", ["getifaddr", entry.device])
            let ip = r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            all.append(NetInterface(device: entry.device, name: entry.name, ip: ip))
        }
        let routes = await Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"])
        uplinkDevice = routes.out.split(separator: "\n")
            .map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
            .first { $0.count >= 4 && $0[0] == "default" && !Self.isTunnel($0[3]) }?[3] ?? ""

        hardwarePorts = all
        interfaces = all.filter { !$0.ip.isEmpty }
        if !lanInterface.isEmpty, !interfaces.contains(where: { $0.device == lanInterface }) {
            lanInterface = ""
        }
        // Velg en kabelport automatisk første gang (Ethernet/USB/Thunderbolt-adapter)
        // Velg på nytt hvis den lagrede porten ikke lenger er et gyldig valg
        // (f.eks. fordi Macen nå får internett via den)
        if dhcpInterface.isEmpty || !dhcpPortChoices.contains(where: { $0.device == dhcpInterface }) {
            dhcpInterface = dhcpPortChoices.first?.device ?? ""
        }
    }

    /// Oppdaterer lista over nettverkskort (f.eks. etter at en USB-adapter er satt i).
    func reloadInterfaces() {
        Task { await loadInterfaces() }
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

        leases = a.dhcp ? DhcpLease.load(prefix: DhcpHelpers.prefix(of: a.dhcpIp), since: a.started) : []
        lanMedia = a.dhcp ? await Self.mediaStatus(a.lanIf) : ""

        var message = await checkHealth(a)
        if message == nil, a.dhcp, !a.bootpdPid.isEmpty {
            let ps = await Shell.run("/bin/ps", ["-p", a.bootpdPid, "-o", "comm="])
            if !ps.out.contains("bootpd") {
                message = "DHCP-serveren på \(a.lanIf) har stoppet. Enheter som kobles til nå, får ikke adresse. Stopp og start gatewayen på nytt."
            }
        }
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
                    if a.killSwitch {
                        return "VPN-tunnelen \(tunnel) er borte. Kill switch blokkerer trafikken fra klientene, så ingenting lekker ut på vanlig internett. "
                            + "Koble til VPN-en igjen, og stopp og start gatewayen (tunnelen kan ha fått nytt navn)."
                    }
                    return "VPN-tunnelen \(tunnel) er borte. VPN-en har falt ut eller koblet til på nytt, "
                        + "og trafikken fra den andre enheten går nå ut på vanlig internett. Stopp gatewayen, eller koble til VPN-en og start på nytt."
                }
            }
            if a.fullTunnel {
                let iface = Shell.routeInterface(await Shell.run("/sbin/route", ["-n", "get", "1.1.1.1"]).out)
                if !Self.isTunnel(iface) {
                    if a.killSwitch {
                        return "VPN-en sender ikke lenger internett-trafikken gjennom tunnelen. Kill switch blokkerer trafikken fra klientene til VPN-en er tilbake. "
                            + "Koble til VPN-en igjen, og stopp og start gatewayen."
                    }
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

    /// «active»/«inactive» fra ifconfig, eller tom streng hvis ukjent.
    static func mediaStatus(_ iface: String) async -> String {
        guard !iface.isEmpty else { return "" }
        let r = await Shell.run("/sbin/ifconfig", [iface])
        for line in r.out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("status:") {
                return t.dropFirst("status:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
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
        d.set(dhcpEnabled, forKey: "dhcpEnabled")
        d.set(dhcpInterface, forKey: "dhcpInterface")
        d.set(dhcpAddress, forKey: "dhcpAddress")
        d.set(dhcpDNS, forKey: "dhcpDNS")
        d.set(opt43Kind.rawValue, forKey: "opt43Kind")
        d.set(unifiController, forKey: "unifiController")
        d.set(opt43Hex, forKey: "opt43Hex")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
