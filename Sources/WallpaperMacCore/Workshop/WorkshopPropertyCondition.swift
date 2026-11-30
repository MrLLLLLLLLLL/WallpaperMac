import Foundation

/// Evaluates the side-effect-free expression subset used by Wallpaper Engine
/// display conditions. Invalid expressions remain visible so a bad condition
/// cannot make a setting unreachable.
public enum WorkshopPropertyCondition {
    private static let maximumExpressionUTF8Length = 16 * 1024
    private static let maximumParenthesisDepth = 64
    private static let maximumUnaryDepth = 64
    private static let maximumTokenCount = 1_024

    public static func matches(
        _ expression: String?,
        values: [String: WorkshopJSONValue]
    ) -> Bool {
        guard let expression,
              !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        do {
            var parser = try Parser(expression: expression, values: values)
            return truthy(try parser.evaluate())
        } catch {
            return true
        }
    }

    private enum Token {
        case literal(WorkshopJSONValue)
        case identifier(String)
        case operation(String)
        case leftParenthesis
        case rightParenthesis
        case end
    }

    private enum ConditionError: Error {
        case invalidExpression
    }

    private struct Parser {
        let tokens: [Token]
        let values: [String: WorkshopJSONValue]
        var index = 0

        init(expression: String, values: [String: WorkshopJSONValue]) throws {
            tokens = try Self.tokenize(expression)
            self.values = values
        }

        mutating func evaluate() throws -> WorkshopJSONValue {
            let result = try parseOr()
            guard case .end = current else { throw ConditionError.invalidExpression }
            return result
        }

        private var current: Token { tokens[index] }

        private mutating func parseOr() throws -> WorkshopJSONValue {
            var value = try parseAnd()
            while consumeOperation("||") {
                let right = try parseAnd()
                value = .bool(WorkshopPropertyCondition.truthy(value) || WorkshopPropertyCondition.truthy(right))
            }
            return value
        }

        private mutating func parseAnd() throws -> WorkshopJSONValue {
            var value = try parseComparison()
            while consumeOperation("&&") {
                let right = try parseComparison()
                value = .bool(WorkshopPropertyCondition.truthy(value) && WorkshopPropertyCondition.truthy(right))
            }
            return value
        }

        private mutating func parseComparison() throws -> WorkshopJSONValue {
            var value = try parseUnary()
            while case .operation(let operation) = current,
                  ["==", "!=", ">", "<", ">=", "<="].contains(operation) {
                index += 1
                let right = try parseUnary()
                value = .bool(WorkshopPropertyCondition.compare(value, operation, right))
            }
            return value
        }

        private mutating func parseUnary(depth: Int = 0) throws -> WorkshopJSONValue {
            if consumeOperation("!") {
                guard depth < WorkshopPropertyCondition.maximumUnaryDepth else {
                    throw ConditionError.invalidExpression
                }
                return .bool(!WorkshopPropertyCondition.truthy(try parseUnary(depth: depth + 1)))
            }
            return try parsePrimary()
        }

        private mutating func parsePrimary() throws -> WorkshopJSONValue {
            switch current {
            case .literal(let value):
                index += 1
                return value
            case .identifier(let identifier):
                index += 1
                if identifier == "true" { return .bool(true) }
                if identifier == "false" { return .bool(false) }
                if identifier == "null" || identifier == "undefined" { return .null }
                guard identifier.hasSuffix(".value") else { throw ConditionError.invalidExpression }
                let key = String(identifier.dropLast(".value".count))
                guard !key.isEmpty else { throw ConditionError.invalidExpression }
                return values[key] ?? .null
            case .leftParenthesis:
                index += 1
                let value = try parseOr()
                guard case .rightParenthesis = current else { throw ConditionError.invalidExpression }
                index += 1
                return value
            default:
                throw ConditionError.invalidExpression
            }
        }

        private mutating func consumeOperation(_ expected: String) -> Bool {
            guard case .operation(let operation) = current, operation == expected else { return false }
            index += 1
            return true
        }

        private static func tokenize(_ expression: String) throws -> [Token] {
            guard expression.utf8.count <= WorkshopPropertyCondition.maximumExpressionUTF8Length else {
                throw ConditionError.invalidExpression
            }
            let characters = Array(expression)
            var index = 0
            var tokens: [Token] = []
            var parenthesisDepth = 0

            while index < characters.count {
                let character = characters[index]
                if character.isWhitespace {
                    index += 1
                    continue
                }
                if character == "(" {
                    guard parenthesisDepth < WorkshopPropertyCondition.maximumParenthesisDepth else {
                        throw ConditionError.invalidExpression
                    }
                    parenthesisDepth += 1
                    tokens.append(.leftParenthesis)
                    index += 1
                    continue
                }
                if character == ")" {
                    guard parenthesisDepth > 0 else { throw ConditionError.invalidExpression }
                    parenthesisDepth -= 1
                    tokens.append(.rightParenthesis)
                    index += 1
                    continue
                }
                if character == "'" || character == "\"" {
                    let quote = character
                    index += 1
                    var value = ""
                    var closed = false
                    while index < characters.count {
                        let next = characters[index]
                        index += 1
                        if next == quote {
                            closed = true
                            break
                        }
                        if next == "\\", index < characters.count {
                            let escaped = characters[index]
                            index += 1
                            value.append(escaped)
                        } else {
                            value.append(next)
                        }
                    }
                    guard closed else { throw ConditionError.invalidExpression }
                    tokens.append(.literal(.string(value)))
                    continue
                }

                if let operation = ["&&", "||", "==", "!=", ">=", "<="].first(where: {
                    index + $0.count <= characters.count
                        && String(characters[index..<(index + $0.count)]) == $0
                }) {
                    tokens.append(.operation(operation))
                    index += operation.count
                    continue
                }
                if ["!", ">", "<"].contains(String(character)) {
                    tokens.append(.operation(String(character)))
                    index += 1
                    continue
                }

                if character.isNumber || (character == "-" && index + 1 < characters.count && characters[index + 1].isNumber) {
                    let start = index
                    if characters[index] == "-" { index += 1 }
                    while index < characters.count && characters[index].isNumber { index += 1 }
                    if index < characters.count && characters[index] == "." {
                        index += 1
                        while index < characters.count && characters[index].isNumber { index += 1 }
                    }
                    if index < characters.count && (characters[index] == "e" || characters[index] == "E") {
                        index += 1
                        if index < characters.count && (characters[index] == "+" || characters[index] == "-") { index += 1 }
                        let exponentStart = index
                        while index < characters.count && characters[index].isNumber { index += 1 }
                        guard index > exponentStart else { throw ConditionError.invalidExpression }
                    }
                    guard let number = Double(String(characters[start..<index])), number.isFinite else {
                        throw ConditionError.invalidExpression
                    }
                    tokens.append(.literal(.number(number)))
                    continue
                }

                if character.isLetter || character == "_" || character == "$" {
                    let start = index
                    index += 1
                    while index < characters.count {
                        let next = characters[index]
                        guard next.isLetter || next.isNumber || next == "_" || next == "$" || next == "." else { break }
                        index += 1
                    }
                    tokens.append(.identifier(String(characters[start..<index])))
                    continue
                }
                throw ConditionError.invalidExpression
            }

            guard parenthesisDepth == 0,
                  tokens.count < WorkshopPropertyCondition.maximumTokenCount else {
                throw ConditionError.invalidExpression
            }
            tokens.append(.end)
            return tokens
        }
    }

    private static func truthy(_ value: WorkshopJSONValue) -> Bool {
        switch value {
        case .null: return false
        case .bool(let value): return value
        case .number(let value): return value != 0 && value.isFinite
        case .string(let value): return !value.isEmpty
        case .array, .object: return true
        }
    }

    private static func compare(
        _ left: WorkshopJSONValue,
        _ operation: String,
        _ right: WorkshopJSONValue
    ) -> Bool {
        switch operation {
        case "==": return looselyEqual(left, right)
        case "!=": return !looselyEqual(left, right)
        case ">", "<", ">=", "<=":
            if case .string(let lhs) = left, case .string(let rhs) = right {
                switch operation {
                case ">": return lhs > rhs
                case "<": return lhs < rhs
                case ">=": return lhs >= rhs
                default: return lhs <= rhs
                }
            }
            guard let lhs = number(left), let rhs = number(right) else { return false }
            switch operation {
            case ">": return lhs > rhs
            case "<": return lhs < rhs
            case ">=": return lhs >= rhs
            default: return lhs <= rhs
            }
        default: return false
        }
    }

    private static func looselyEqual(_ left: WorkshopJSONValue, _ right: WorkshopJSONValue) -> Bool {
        if left == right { return true }
        if case .null = left { return false }
        if case .null = right { return false }
        if case .string(let lhs) = left, case .string(let rhs) = right { return lhs == rhs }
        guard let lhs = number(left), let rhs = number(right) else { return false }
        return lhs == rhs
    }

    private static func number(_ value: WorkshopJSONValue) -> Double? {
        switch value {
        case .number(let value): return value.isFinite ? value : nil
        case .bool(let value): return value ? 1 : 0
        case .string(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? 0 : Double(trimmed)
        case .null, .array, .object: return nil
        }
    }
}
