import Foundation

struct CommandResult: Sendable {
    let status: Int32
    let out: String
    let err: String

    /// Brukeren trykket «Avbryt» i passorddialogen.
    var cancelled: Bool { err.contains("(-128)") }
}

enum Shell {
    /// Kjører et program i bakgrunnen og returnerer utdata.
    static func run(_ path: String, _ args: [String]) async -> CommandResult {
        await withCheckedContinuation { (cont: CheckedContinuation<CommandResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do {
                    try process.run()
                } catch {
                    cont.resume(returning: CommandResult(status: -1, out: "", err: error.localizedDescription))
                    return
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                cont.resume(returning: CommandResult(
                    status: process.terminationStatus,
                    out: String(decoding: outData, as: UTF8.self),
                    err: String(decoding: errData, as: UTF8.self)
                ))
            }
        }
    }

    /// Kjører et kommando som root via macOS sin vanlige passorddialog.
    static func runAsAdmin(_ args: [String], prompt: String) async -> CommandResult {
        let command = args.map(quote).joined(separator: " ")
        let source = "do shell script \"\(appleScriptEscape(command))\" "
            + "with prompt \"\(appleScriptEscape(prompt))\" with administrator privileges"
        let result = await run("/usr/bin/osascript", ["-e", source])
        // «do shell script» bruker \r som linjeskift
        return CommandResult(
            status: result.status,
            out: result.out.replacingOccurrences(of: "\r", with: "\n"),
            err: result.err.replacingOccurrences(of: "\r", with: "\n")
        )
    }

    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Leser KEY=VALUE-linjer.
    static func parseKeyValues(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            result[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return result
    }

    /// Henter «interface: xxx» fra `route -n get`.
    static func routeInterface(_ output: String) -> String {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                return trimmed.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }

    /// Gjør en feilmelding fra osascript/scriptet lesbar.
    static func cleanError(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "execution error: ") {
            s = String(s[range.upperBound...])
        }
        if let range = s.range(of: #"\s*\(-?\d+\)\s*$"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        if s.hasPrefix("Feil: ") {
            s.removeFirst("Feil: ".count)
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Ukjent feil." : s
    }
}
