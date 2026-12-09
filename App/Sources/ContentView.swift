import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var c: GatewayController
    @State private var clientOS: ClientOS = .windows
    @State private var showLog = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                if let warning = c.vpnWarning {
                    Banner(text: warning, systemImage: "exclamationmark.triangle.fill", color: .red) {
                        Button("Stopp nå") { Task { await c.stop() } }
                            .disabled(c.busy)
                    }
                }
                if let error = c.errorMessage {
                    Banner(text: error, systemImage: "xmark.octagon.fill", color: .red) {
                        Button("Lukk") { c.errorMessage = nil }
                    }
                }

                if let info = c.active {
                    activeSection(info)
                } else {
                    setupSection
                }

                logSection

                Text("Lukker du vinduet mens gatewayen kjører, fortsetter appen i menylinjen, med overvåking og «Hold Macen våken». Avslutter du appen helt, fortsetter gatewayen å kjøre, men uten overvåking, og Macen kan sovne.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
    }

    // MARK: - Topp

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "network")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac as Gateway").font(.title2.weight(.semibold))
                Text("Del nettet eller VPN-en på Macen med andre enheter")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StatusPill(active: c.isActive)
        }
    }

    // MARK: - Oppsett (før start)

    private var setupSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Modus", selection: $c.mode) {
                        ForEach(GatewayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(c.mode.explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if c.mode == .resource {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ressurs").font(.subheadline.weight(.medium))
                            TextField("10.20.30.40 eller 10.20.0.0/16", text: $c.target)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onSubmit { Task { await c.start() } }
                        }
                    }

                    if !c.usesDHCP {
                        Picker("Lokalnett", selection: $c.lanInterface) {
                            Text("Automatisk").tag("")
                            ForEach(c.interfaces) { iface in
                                Text(iface.label).tag(iface.device)
                            }
                        }
                    }

                    Toggle("Hold Macen våken mens gatewayen kjører", isOn: $c.keepAwake)
                }
                .padding(8)
            } label: {
                Text("Oppsett").font(.headline)
            }

            if c.mode != .resource {
                dhcpSettings
            }

            previewView

            Button {
                Task { await c.start() }
            } label: {
                HStack(spacing: 8) {
                    if c.busy { ProgressView().controlSize(.small) }
                    Text("Start gateway")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!c.canStart)
            .keyboardShortcut(.defaultAction)

            Text("Du blir bedt om administratorpassordet når gatewayen startes og stoppes.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - DHCP-innstillinger

    private var dhcpSettings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $c.dhcpEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DHCP-server på kabelporten")
                        Text("Enheter som kobles til kabelporten, får adresse, gateway, DNS og option 43 automatisk. Kabelporten får sitt eget nett, og trafikken går ut via Macen.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if c.dhcpEnabled {
                    HStack {
                        Picker("Kabelport", selection: $c.dhcpInterface) {
                            if c.dhcpPortChoices.isEmpty {
                                Text("Ingen kabelport funnet").tag("")
                            }
                            ForEach(c.dhcpPortChoices) { iface in
                                Text(iface.label).tag(iface.device)
                            }
                        }
                        Button {
                            c.reloadInterfaces()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Oppdater lista, f.eks. etter at du har satt i en USB-adapter")
                    }

                    LabeledField("Macens adresse") {
                        TextField("192.168.50.1", text: $c.dhcpAddress)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    } caption: {
                        if DhcpHelpers.isValidMacAddress(c.dhcpAddress.trimmed) {
                            let r = DhcpHelpers.range(for: c.dhcpAddress.trimmed)
                            Text("Nettmaske 255.255.255.0. Deler ut \(r.0) – \(r.1).")
                        }
                    }

                    LabeledField("DNS") {
                        TextField("Automatisk", text: $c.dhcpDNS)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    } caption: {
                        Text(c.mode == .vpn
                             ? "Tomt = VPN-ens DNS. Flere adresser skilles med komma."
                             : "Tomt = ruterens adresse. Flere adresser skilles med komma.")
                    }

                    LabeledField("Option 43") {
                        Picker("Option 43", selection: $c.opt43Kind) {
                            ForEach(Option43Kind.allCases) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    } caption: {
                        EmptyView()
                    }

                    if c.opt43Kind == .unifi {
                        LabeledField("UniFi-kontroller") {
                            TextField("IP-adressen til kontrolleren, f.eks. 10.0.0.5", text: $c.unifiController)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        } caption: {
                            if let hex = c.opt43Preview {
                                Text("Sendes som option 43 = \(hex)")
                            } else {
                                Text("UniFi-enhetene får beskjed om å kontakte kontrolleren på denne adressen.")
                            }
                        }
                    } else if c.opt43Kind == .hex {
                        LabeledField("Verdi (hex)") {
                            TextField("f.eks. 0104c0a8010a", text: $c.opt43Hex)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        } caption: {
                            Text("Mellomrom og kolon er lov, f.eks. 01:04:c0:a8:01:0a.")
                        }
                    }

                    Label {
                        Text("Koble aldri kabelporten til et nett som allerede har en DHCP-server (f.eks. hjemmeruteren), da kan enheter der få feil adresse.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                }
            }
            .padding(8)
        } label: {
            Text("DHCP").font(.headline)
        }
    }

    @ViewBuilder
    private var previewView: some View {
        if let error = c.previewError {
            Label {
                Text(error).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.callout)
        } else if let p = c.preview {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(routeSummary(p)).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text(p.dhcp
                     ? "Kabelporten \(c.describeInterface(p.lanIf)) får adressen \(p.lanIp), og enhetene der får adresse \(p.dhcpStart) – \(p.dhcpEnd) automatisk. DNS: \(p.dhcpDns.joined(separator: ", "))."
                     : "Macen har adressen \(p.lanIp) på \(p.lanIf). Den andre enheten skal bruke denne adressen.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if p.killSwitch {
                    Label {
                        Text("Kill switch: faller VPN-en ut, blokkeres trafikken fra klientene i stedet for å gå ut på vanlig internett.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "lock.shield").foregroundStyle(.green)
                    }
                }
                if p.dhcp && p.lanMedia == "inactive" {
                    Label {
                        Text("Det sitter ingen kabel i \(c.describeInterface(p.lanIf)) ennå. Du kan starte likevel og koble til etterpå.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "cable.connector.slash").foregroundStyle(.secondary)
                    }
                }
                if !p.unifi.isEmpty {
                    Label {
                        Text(p.unifiVia.isEmpty
                             ? "UniFi-kontrolleren \(p.unifi): fant ingen rute dit fra Macen."
                             : "UniFi-kontrolleren \(p.unifi) nås via \(c.describeInterface(p.unifiVia)).")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: p.unifiVia.isEmpty ? "exclamationmark.triangle.fill" : "antenna.radiowaves.left.and.right")
                            .foregroundStyle(p.unifiVia.isEmpty ? Color.orange : Color.secondary)
                    }
                }
                if !p.warning.isEmpty {
                    Label {
                        Text(p.warning).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            .font(.callout)
        }
    }

    /// Én setning om hvor trafikken går.
    private func routeSummary(_ p: GatewayInfo) -> String {
        let uplink = c.describeInterface(p.uplinkIf)
        switch p.mode {
        case .resource:
            return "Ressursen nås via \(p.vpnIf) (VPN)."
        case .vpn:
            if p.fullTunnel {
                return "VPN-en er full-tunnel: all trafikk fra den andre enheten går gjennom \(p.vpnIf)."
            }
            return "VPN-en er split-tunnel: det VPN-en ruter går gjennom \(p.vpnIfs.joined(separator: ", ")), "
                + "resten går ut på vanlig internett via \(uplink)."
        case .plain:
            return "Trafikken går ut på vanlig internett via \(uplink). VPN-en brukes ikke."
        }
    }

    // MARK: - Aktiv gateway

    private func activeSection(_ a: GatewayInfo) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    InfoRow("Modus", a.mode.title)
                    if a.mode == .resource { InfoRow("Ressurs", a.target) }
                    if a.mode != .plain {
                        InfoRow("VPN-tunnel", a.mtu.isEmpty ? a.vpnIfs.joined(separator: ", ")
                                : "\(a.vpnIfs.joined(separator: ", "))  (MTU \(a.mtu))")
                    }
                    if a.mode != .resource {
                        InfoRow("Internett via", c.describeInterface(a.uplinkIf))
                    }
                    InfoRow(a.dhcp ? "Kabelport" : "Macens adresse", "\(a.lanIp) på \(c.describeInterface(a.lanIf))")
                    Text(routeSummary(a))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                    if let started = a.started {
                        InfoRow("Startet", DateFormatter.localizedString(from: started, dateStyle: .none, timeStyle: .short))
                    }
                    if a.killSwitch {
                        InfoRow("Kill switch", "på – ingen lekkasje hvis VPN-en faller ut")
                    }
                    Toggle("Hold Macen våken", isOn: $c.keepAwake)
                        .padding(.top, 4)
                }
                .padding(8)
            } label: {
                Text("Gatewayen er aktiv").font(.headline)
            }

            GroupBox {
                clientInstructions(a).padding(8)
            } label: {
                Text("Oppsett på den andre enheten").font(.headline)
            }

            Button(role: .destructive) {
                Task { await c.stop() }
            } label: {
                HStack(spacing: 8) {
                    if c.busy { ProgressView().controlSize(.small) }
                    Text("Stopp gateway")
                }
                .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .disabled(c.busy)
        }
    }

    @ViewBuilder
    private func clientInstructions(_ a: GatewayInfo) -> some View {
        if a.dhcp {
            VStack(alignment: .leading, spacing: 8) {
                Text("Koble enhetene til \(c.describeInterface(a.lanIf)). De får dette automatisk:")
                    .fixedSize(horizontal: false, vertical: true)
                InfoRow("Kabel", c.lanMedia == "active" ? "tilkoblet"
                        : c.lanMedia == "inactive" ? "ingen kabel i porten" : "ukjent")
                InfoRow("Adresser", "\(a.dhcpStart) – \(a.dhcpEnd)")
                InfoRow("Nettmaske", "255.255.255.0")
                InfoRow("Gateway", a.dhcpIp, copyable: true)
                InfoRow("DNS", a.dhcpDns.joined(separator: ", "))
                if !a.opt43.isEmpty {
                    InfoRow("Option 43", a.opt43, copyable: true)
                    if !a.unifi.isEmpty {
                        InfoRow("", "→ UniFi-kontroller \(a.unifi)" + (a.unifiVia.isEmpty ? "" : ", nås via \(a.unifiVia)"))
                    }
                }

                Divider().padding(.vertical, 4)

                Text("Tilkoblede enheter").font(.subheadline.weight(.medium))
                if c.leases.isEmpty {
                    Text("Ingen enheter har fått adresse ennå.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(c.leases) { lease in
                        HStack(spacing: 12) {
                            Text(lease.ip)
                                .font(.system(.body, design: .monospaced))
                                .frame(width: 120, alignment: .leading)
                            Text(lease.mac)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(lease.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .textSelection(.enabled)
                    }
                }

                if a.mode == .vpn {
                    Label {
                        Text(a.killSwitch
                             ? "Kill switch: faller VPN-en ut, blokkeres trafikken fra enhetene. Appen varsler hvis det skjer."
                             : "VPN-en er split-tunnel: trafikk VPN-en ikke ruter går ut på vanlig internett, og faller VPN-en ut, går alt ut der. Appen varsler hvis det skjer.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
        } else if a.isAllTraffic {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sett nettverkskortet på den andre enheten til manuelt (statisk) IP-oppsett:")
                    .fixedSize(horizontal: false, vertical: true)
                InfoRow("IP-adresse", "en ledig adresse på samme nett som \(a.lanIp)")
                InfoRow("Nettmaske", a.lanMask.isEmpty ? "samme som lokalnettet" : a.lanMask, copyable: !a.lanMask.isEmpty)
                InfoRow("Gateway", a.lanIp, copyable: true)
                if a.mode == .vpn {
                    InfoRow("DNS", a.vpnDns.isEmpty ? "VPN-ens DNS (se scutil --dns)" : a.vpnDns, copyable: !a.vpnDns.isEmpty)
                    Label {
                        Text("Slå av IPv6 på enheten, ellers kan trafikk gå utenom VPN-en.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Label {
                        Text(a.killSwitch
                             ? "Kill switch: faller VPN-en ut, blokkeres trafikken fra enheten. Appen varsler hvis det skjer."
                             : "VPN-en er split-tunnel: trafikk VPN-en ikke ruter går ut på vanlig internett, og faller VPN-en ut, går alt ut der. Appen varsler hvis det skjer.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                } else {
                    InfoRow("DNS", a.router.isEmpty ? "1.1.1.1" : a.router, copyable: true)
                    Text("Bruk ruterens adresse som DNS, eller en offentlig DNS som 1.1.1.1.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Når du er ferdig: stopp gatewayen og sett enheten tilbake til automatisk IP (DHCP).")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
        } else {
            let commands = Instructions.routes(for: clientOS, target: a.target, gateway: a.lanIp)
            VStack(alignment: .leading, spacing: 10) {
                Picker("System", selection: $clientOS) {
                    ForEach(ClientOS.allCases) { os in
                        Text(os.title).tag(os)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                CommandBlock(title: "Legg til rute", command: commands.add)
                CommandBlock(title: "Fjern ruten når du er ferdig", command: commands.remove)

                Text(clientOS.note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Logg

    private var logSection: some View {
        DisclosureGroup(isExpanded: $showLog) {
            VStack(alignment: .trailing, spacing: 6) {
                ScrollView {
                    Text(c.log.isEmpty ? "Ingen hendelser ennå." : c.log)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 160)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))

                HStack {
                    CopyButton(text: c.log)
                    Button("Tøm") { c.clearLog() }
                        .buttonStyle(.borderless)
                }
                .disabled(c.log.isEmpty)
            }
            .padding(.top, 6)
        } label: {
            Text("Logg").font(.headline)
        }
    }
}

// MARK: - Små komponenter

struct StatusPill: View {
    let active: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(active ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            Text(active ? "Aktiv" : "Av")
                .font(.callout.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill((active ? Color.green : Color.secondary).opacity(0.15)))
    }
}

struct Banner<Actions: View>: View {
    let text: String
    let systemImage: String
    let color: Color
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(color)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            actions()
        }
        .font(.callout)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.12)))
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    let copyable: Bool

    init(_ label: String, _ value: String, copyable: Bool = false) {
        self.label = label
        self.value = value
        self.copyable = copyable
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if copyable { CopyButton(text: value) }
        }
    }
}

struct LabeledField<Content: View, Caption: View>: View {
    let title: String
    let content: Content
    let caption: Caption

    init(_ title: String, @ViewBuilder content: () -> Content, @ViewBuilder caption: () -> Caption) {
        self.title = title
        self.content = content()
        self.caption = caption()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium))
            content
            caption
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CommandBlock: View {
    let title: String
    let command: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium))
            HStack(alignment: .center, spacing: 8) {
                Text(command)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                CopyButton(text: command)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
        }
    }
}

struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        } label: {
            Label(copied ? "Kopiert" : "Kopier", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
    }
}
