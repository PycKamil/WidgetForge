import Foundation

/// Turns JSX in a widget script into plain `h(type, props, ...children)` calls that
/// JavaScriptCore can run. A deliberately small subset, enough for widget layouts:
///
/// - elements `<vstack spacing={4}>…</vstack>`, self-closing `<spacer/>`, fragments `<>…</>`
/// - attributes: `"string"`, `'string'`, `{expression}`, bare (`fillWidth` = true), `{...spread}`
/// - children: text (whitespace collapsed like React), `{expression}`, nested elements
/// - lowercase tags become strings (`"vstack"`); capitalized tags are component functions
///
/// Everything outside JSX is copied through untouched. Strings, template literals and
/// comments are skipped, so a `<` inside them is never mistaken for JSX.
public enum JSXTranspiler {
    public struct Failure: LocalizedError, Equatable {
        public var message: String
        public var line: Int
        public var errorDescription: String? { "JSX error on line \(line): \(message)" }
    }

    public static func transpile(_ source: String) throws -> String {
        var scanner = Scanner(chars: Array(source))
        return try scanner.javascript(stopAtUnbalancedBrace: false)
    }

    private struct Scanner {
        let chars: [Character]
        var i = 0

        init(chars: [Character]) { self.chars = chars }

        private var atEnd: Bool { i >= chars.count }
        private func peek(_ offset: Int = 0) -> Character? {
            let j = i + offset
            return j < chars.count ? chars[j] : nil
        }
        private var line: Int { chars[..<min(i, chars.count)].filter { $0 == "\n" }.count + 1 }
        private func fail(_ message: String) -> Failure { Failure(message: message, line: line) }

        // MARK: JavaScript

        /// Copies JavaScript, converting JSX it meets. With `stopAtUnbalancedBrace` it stops
        /// before the `}` that closes a JSX `{expression}`.
        mutating func javascript(stopAtUnbalancedBrace: Bool) throws -> String {
            var out = ""
            var depth = 0
            while let c = peek() {
                switch c {
                case "\"", "'":
                    out += quoted(c)
                case "`":
                    out += try template()
                case "/" where peek(1) == "/":
                    while let d = peek(), d != "\n" { out.append(d); i += 1 }
                case "/" where peek(1) == "*":
                    out += "/*"; i += 2
                    while !atEnd, !(peek() == "*" && peek(1) == "/") { out.append(chars[i]); i += 1 }
                    if !atEnd { out += "*/"; i += 2 }
                case "(", "[", "{":
                    depth += 1; out.append(c); i += 1
                case ")", "]":
                    depth -= 1; out.append(c); i += 1
                case "}":
                    if depth == 0 && stopAtUnbalancedBrace { return out }
                    depth -= 1; out.append(c); i += 1
                case "<" where startsJSX(after: out):
                    out += try element()
                default:
                    out.append(c); i += 1
                }
            }
            if stopAtUnbalancedBrace { throw fail("missing `}` after expression") }
            return out
        }

        /// JSX may only start where an expression can: after `( , = : ? [ { ! & | ; =>`,
        /// after `return`/`yield`, or at the very beginning. `a < b` stays a comparison.
        private func startsJSX(after out: String) -> Bool {
            guard let next = peek(1), next.isLetter || next == ">" else { return false }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let last = trimmed.last else { return true }
            if "(,=:?[{!&|;>".contains(last) { return true }
            for keyword in ["return", "yield", "default", "else"] where trimmed.hasSuffix(keyword) {
                let before = trimmed.dropLast(keyword.count).last
                if before.map({ !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }) ?? true { return true }
            }
            return false
        }

        private mutating func quoted(_ quote: Character) -> String {
            var out = String(quote)
            i += 1
            while let c = peek() {
                out.append(c); i += 1
                if c == "\\", let n = peek() { out.append(n); i += 1; continue }
                if c == quote || c == "\n" { break }
            }
            return out
        }

        private mutating func template() throws -> String {
            var out = "`"
            i += 1
            while let c = peek() {
                if c == "\\", let n = peek(1) { out.append(c); out.append(n); i += 2; continue }
                if c == "`" { out.append(c); i += 1; return out }
                if c == "$", peek(1) == "{" {
                    out += "${"; i += 2
                    out += try javascript(stopAtUnbalancedBrace: true)
                    out += "}"; i += 1
                    continue
                }
                out.append(c); i += 1
            }
            throw fail("unterminated template literal")
        }

        // MARK: JSX

        private mutating func element() throws -> String {
            i += 1 // <
            if peek() == ">" {
                i += 1
                let children = try self.children(closing: "")
                return "h(Fragment, null\(children.map { ", " + $0 }.joined()))"
            }
            let name = readName()
            guard !name.isEmpty else { throw fail("expected a tag name after `<`") }
            let type = name.first!.isUppercase || name.contains(".") ? name : "\"\(name)\""

            var props: [String] = []
            while true {
                skipWhitespace()
                guard let c = peek() else { throw fail("unclosed <\(name)>") }
                if c == "/" {
                    guard peek(1) == ">" else { throw fail("expected `/>` in <\(name)>") }
                    i += 2
                    return "h(\(type), \(object(props)))"
                }
                if c == ">" {
                    i += 1
                    let children = try self.children(closing: name)
                    return "h(\(type), \(object(props))\(children.map { ", " + $0 }.joined()))"
                }
                if c == "{" {
                    i += 1
                    skipWhitespace()
                    guard peek() == ".", peek(1) == ".", peek(2) == "." else { throw fail("only `{...spread}` is allowed between attributes") }
                    let expr = try javascript(stopAtUnbalancedBrace: true)
                    i += 1
                    props.append(expr.trimmingCharacters(in: .whitespacesAndNewlines))
                    continue
                }
                let attr = readName()
                guard !attr.isEmpty else { throw fail("unexpected `\(c)` in <\(name)>") }
                skipWhitespace()
                let key = attr.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }) ? attr : "\"\(attr)\""
                guard peek() == "=" else { props.append("\(key): true"); continue }
                i += 1
                skipWhitespace()
                switch peek() {
                case "\"", "'":
                    let quote = peek()!
                    i += 1
                    var value = ""
                    while let d = peek(), d != quote { value.append(d); i += 1 }
                    guard !atEnd else { throw fail("unterminated attribute value in <\(name)>") }
                    i += 1
                    props.append("\(key): \(Self.jsString(Self.decodeEntities(value)))")
                case "{":
                    i += 1
                    let expr = try javascript(stopAtUnbalancedBrace: true)
                    i += 1
                    props.append("\(key): (\(expr))")
                default:
                    throw fail("attribute \(attr) needs a \"string\" or {expression} value")
                }
            }
        }

        private mutating func children(closing name: String) throws -> [String] {
            var out: [String] = []
            var text = ""
            func flushText() {
                let collapsed = Self.collapseJSXText(text)
                if !collapsed.isEmpty { out.append(Self.jsString(Self.decodeEntities(collapsed))) }
                text = ""
            }
            while let c = peek() {
                if c == "<", peek(1) == "/" {
                    flushText()
                    i += 2
                    let closing = readName()
                    skipWhitespace()
                    guard peek() == ">" else { throw fail("expected `>` to close </\(closing)>") }
                    i += 1
                    guard closing == name else {
                        throw fail(name.isEmpty ? "fragment closed by </\(closing)>" : "<\(name)> closed by </\(closing)>")
                    }
                    return out
                }
                if c == "<" {
                    flushText()
                    out.append(try element())
                    continue
                }
                if c == "{" {
                    flushText()
                    i += 1
                    let expr = try javascript(stopAtUnbalancedBrace: true)
                    i += 1
                    let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
                    // `{/* comment */}` and `{}` produce nothing.
                    if !trimmed.isEmpty, !(trimmed.hasPrefix("/*") && trimmed.hasSuffix("*/")) {
                        out.append("(\(expr))")
                    }
                    continue
                }
                text.append(c); i += 1
            }
            throw fail(name.isEmpty ? "unclosed fragment <>" : "unclosed <\(name)>")
        }

        private mutating func readName() -> String {
            var name = ""
            while let c = peek(), c.isLetter || c.isNumber || "_$.-:".contains(c) { name.append(c); i += 1 }
            return name
        }

        private mutating func skipWhitespace() {
            while let c = peek(), c.isWhitespace { i += 1 }
        }

        private func object(_ props: [String]) -> String {
            props.isEmpty ? "null" : "{" + props.map { $0.hasPrefix("...") ? $0 : $0 }.joined(separator: ", ") + "}"
        }

        // MARK: Text helpers

        /// React's rule: trim each line, drop blank lines, join the rest with single spaces;
        /// whitespace within a single line is kept.
        static func collapseJSXText(_ text: String) -> String {
            let lines = text.components(separatedBy: "\n")
            guard lines.count > 1 else { return text }
            return lines.enumerated().compactMap { index, line -> String? in
                var l = Substring(line)
                if index > 0 { l = l.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" }) }
                if index < lines.count - 1 { while let last = l.last, last == " " || last == "\t" || last == "\r" { l = l.dropLast() } }
                return l.isEmpty ? nil : String(l)
            }.joined(separator: " ")
        }

        static func decodeEntities(_ s: String) -> String {
            guard s.contains("&") else { return s }
            return s.replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
        }

        static func jsString(_ s: String) -> String {
            let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
            let array = data.map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
            return String(array.dropFirst().dropLast())
        }
    }
}
