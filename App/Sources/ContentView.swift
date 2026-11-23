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

                Text("Gatewayen fortsetter å kjøre selv om appen lukkes. Åpne appen igjen for å se status eller stoppe den.")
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
                Text("Del VPN-tilgangen på Macen med en annen enhet på lokalnettet")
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

                    Picker("Lokalnett", selection: $c.lanInterface) {
                        Text("Automatisk").tag("")
                        ForEach(c.interfaces) { iface in
                            Text(iface.label).tag(iface.device)
                        }
                    }

                    Toggle("Hold Macen våken mens gatewayen kjører", isOn: $c.keepAwake)
                }
                .padding(8)
            } label: {
                Text("Oppsett").font(.headline)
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
                Text("Macen har adressen \(p.lanIp) på \(p.lanIf). Den andre enheten skal bruke denne adressen.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                    InfoRow("Macens adresse", "\(a.lanIp) på \(c.describeInterface(a.lanIf))")
                    Text(routeSummary(a))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                    if let started = a.started {
                        InfoRow("Startet", DateFormatter.localizedString(from: started, dateStyle: .none, timeStyle: .short))
                    }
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
        if a.isAllTraffic {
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
                        Text("Hvis VPN-en faller ut, går trafikken fra enheten ut på vanlig internett. Appen varsler hvis det skjer.")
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
