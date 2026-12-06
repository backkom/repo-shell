import Foundation

public struct SSHConfigHostEntry: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { alias }
    public let alias: String
    public let hostName: String?
    public let user: String?
    public let port: Int?
    public let identityFile: String?

    public init(
        alias: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil
    ) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
    }
}

public enum SSHConfigParser {
    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false)
    }

    public static func parseDefaultConfig(fileManager: FileManager = .default) -> [SSHConfigHostEntry] {
        let url = defaultConfigURL
        guard fileManager.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return parse(content: content)
    }

    public static func parse(content: String) -> [SSHConfigHostEntry] {
        struct Builder {
            let alias: String
            var hostName: String?
            var user: String?
            var port: Int?
            var identityFile: String?
        }

        var builders: [Builder] = []
        var activeIndices: [Int] = []
        var seenAliases = Set<String>()
        var inMatchBlock = false

        for rawLine in content.components(separatedBy: .newlines) {
            let stripped = stripComment(from: rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { continue }
            guard let (key, value) = splitDirective(stripped) else { continue }
            let lowerKey = key.lowercased()

            if lowerKey == "match" {
                activeIndices = []
                inMatchBlock = true
                continue
            }

            if lowerKey == "host" {
                inMatchBlock = false
                activeIndices = []
                let patterns = tokenizeValues(value)
                for pattern in patterns {
                    if pattern.isEmpty
                        || pattern.hasPrefix("!")
                        || pattern.contains("*")
                        || pattern.contains("?") {
                        continue
                    }
                    let dedupKey = pattern.lowercased()
                    if seenAliases.insert(dedupKey).inserted {
                        let newIdx = builders.count
                        builders.append(Builder(alias: pattern))
                        activeIndices.append(newIdx)
                    } else if let existingIdx = builders.firstIndex(where: { $0.alias.lowercased() == dedupKey }) {
                        activeIndices.append(existingIdx)
                    }
                }
                continue
            }

            guard !inMatchBlock, !activeIndices.isEmpty else { continue }
            let cleanValue = unquote(value)
            guard !cleanValue.isEmpty else { continue }

            for idx in activeIndices {
                switch lowerKey {
                case "hostname":
                    if builders[idx].hostName == nil {
                        builders[idx].hostName = cleanValue
                    }
                case "user":
                    if builders[idx].user == nil {
                        builders[idx].user = cleanValue
                    }
                case "port":
                    if builders[idx].port == nil, let parsed = Int(cleanValue), (1...65535).contains(parsed) {
                        builders[idx].port = parsed
                    }
                case "identityfile":
                    if builders[idx].identityFile == nil {
                        builders[idx].identityFile = cleanValue
                    }
                default:
                    break
                }
            }
        }

        return builders.map {
            SSHConfigHostEntry(
                alias: $0.alias,
                hostName: $0.hostName,
                user: $0.user,
                port: $0.port,
                identityFile: $0.identityFile
            )
        }
    }

    private static func stripComment(from line: String) -> String {
        var result = ""
        var inQuotes = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
                result.append(ch)
            } else if ch == "#" && !inQuotes {
                break
            } else {
                result.append(ch)
            }
        }
        return result
    }

    private static func splitDirective(_ line: String) -> (String, String)? {
        if let firstWs = line.firstIndex(where: { $0.isWhitespace }),
           let eqIdx = line.firstIndex(of: "=") {
            if eqIdx < firstWs {
                let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                return key.isEmpty ? nil : (key, val)
            }
        } else if let eqIdx = line.firstIndex(of: "="), !line.contains(where: { $0.isWhitespace }) {
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, val)
        }

        guard let wsIdx = line.firstIndex(where: { $0.isWhitespace }) else {
            return nil
        }
        let key = String(line[..<wsIdx]).trimmingCharacters(in: .whitespaces)
        var remainder = String(line[wsIdx...]).trimmingCharacters(in: .whitespaces)
        if remainder.hasPrefix("=") {
            remainder = String(remainder.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return key.isEmpty ? nil : (key, remainder)
    }

    private static func tokenizeValues(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}
