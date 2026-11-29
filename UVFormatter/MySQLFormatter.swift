import Foundation

struct MySQLParseFailure: Error {
    let offset: Int
    let reason: String
    let candidates: [String]
}

struct MySQLFormatter {
    private struct CommentTrivia {
        let range: Range<Int>
        let sameLineAsPrevious: Bool
    }

    private enum TokenKind: Equatable {
        case word(upper: String)
        case backtickIdent
        case stringLiteral
        case number
        case variable
        case op
        case openParen
        case closeParen
        case comma
        case semicolon
        case dot
    }

    private struct Token {
        let kind: TokenKind
        let range: Range<Int>
        let leadingComments: [CommentTrivia]
        let hadNewlineBefore: Bool
    }

    private enum StatementKind {
        case query
        case insert
        case update
        case delete
        case createTable
        case alterTable
        case withCTE
        case other
    }

    private enum Clause {
        case none
        case select
        case from
        case join
        case joinCondition
        case whereClause
        case groupBy
        case having
        case orderBy
        case limit
        case values
        case updateSet
        case insertColumns
        case cteHeader
        case alterBody
        case tableOptions
        case other
    }

    private enum ParenMode {
        case subquery(savedStatement: StatementKind, savedClause: Clause, savedDepth: Int, savedBetween: Bool)
        case createTableColumns
        case multilineList
        case inline
    }

    private struct CaseState {
        let baseDepth: Int
        var pendingBetween = false
    }

    let input: [UInt8]
    private var tokens: [Token] = []
    private var trailingComments: [CommentTrivia] = []
    private var output = IndentedOutput()

    init(input: [UInt8]) {
        self.input = input
    }

    /// Detects whether the input begins with MySQL comments or a SQL statement starter.
    static func looksLikeMySQL(_ input: [UInt8]) -> Bool {
        var idx = 0
        while idx < input.count {
            let byte = input[idx]
            if byte.isSQLWhitespace {
                idx += 1
                continue
            }
            if byte == ASCII.hash || isLineDashComment(in: input, at: idx) {
                return true
            }
            if byte == ASCII.slash, idx + 1 < input.count, input[idx + 1] == ASCII.asterisk {
                if idx + 2 < input.count, input[idx + 2] == 0x21 {
                    return true
                }
                idx += 2
                while idx + 1 < input.count && !(input[idx] == ASCII.asterisk && input[idx + 1] == ASCII.slash) {
                    idx += 1
                }
                guard idx + 1 < input.count else { return false }
                idx += 2
                continue
            }
            break
        }

        // Handle parenthesized set queries such as `(SELECT ...) UNION (SELECT ...)`.
        while idx < input.count && input[idx] == ASCII.openParen {
            idx += 1
            while idx < input.count {
                if input[idx].isSQLWhitespace {
                    idx += 1
                    continue
                }
                if input[idx] == ASCII.hash || isLineDashComment(in: input, at: idx) {
                    return true
                }
                if input[idx] == ASCII.slash, idx + 1 < input.count, input[idx + 1] == ASCII.asterisk {
                    idx += 2
                    while idx + 1 < input.count && !(input[idx] == ASCII.asterisk && input[idx + 1] == ASCII.slash) {
                        idx += 1
                    }
                    guard idx + 1 < input.count else { return false }
                    idx += 2
                    continue
                }
                break
            }
        }

        guard idx < input.count, input[idx].isSQLIdentifierStart else { return false }
        let start = idx
        idx += 1
        while idx < input.count && input[idx].isSQLIdentifierContinue { idx += 1 }
        let word = String(decoding: input[start..<idx], as: UTF8.self).uppercased()
        return statementStarterKeywords.contains(word)
    }

    private static func isLineDashComment(in input: [UInt8], at idx: Int) -> Bool {
        guard idx + 1 < input.count, input[idx] == ASCII.minus, input[idx + 1] == ASCII.minus else {
            return false
        }
        if idx + 2 == input.count { return true }
        return input[idx + 2].isSQLWhitespace
    }

    mutating func format() throws -> String {
        guard !input.contains(0) else {
            throw MySQLParseFailure(offset: 0, reason: "SQL 内容包含 NUL 字节。", candidates: ["移除文本中的空字节后重试。"])
        }
        try tokenize()
        guard !tokens.isEmpty else {
            throw MySQLParseFailure(offset: 0, reason: "未找到可格式化的 SQL 语句。", candidates: ["请选中包含完整 SQL 语句的文本。"])
        }
        try renderTokens()
        return String(decoding: output.bytes, as: UTF8.self)
    }

    // MARK: - Lexer

    private mutating func tokenize() throws {
        var index = 0
        var openParens: [Int] = []

        while index < input.count {
            var comments: [CommentTrivia] = []
            var hadNewline = false

            while index < input.count {
                let byte = input[index]
                if byte.isSQLWhitespace {
                    if byte == 0x0A || byte == 0x0D { hadNewline = true }
                    index += 1
                    continue
                }
                if byte == ASCII.hash {
                    let start = index
                    index += 1
                    while index < input.count && input[index] != 0x0A && input[index] != 0x0D {
                        index += 1
                    }
                    comments.append(CommentTrivia(range: start..<index, sameLineAsPrevious: !hadNewline))
                    hadNewline = false
                    continue
                }
                if Self.isLineDashComment(in: input, at: index) {
                    let start = index
                    index += 2
                    while index < input.count && input[index] != 0x0A && input[index] != 0x0D {
                        index += 1
                    }
                    comments.append(CommentTrivia(range: start..<index, sameLineAsPrevious: !hadNewline))
                    hadNewline = false
                    continue
                }
                if byte == ASCII.slash, index + 1 < input.count, input[index + 1] == ASCII.asterisk {
                    let start = index
                    index += 2
                    while index + 1 < input.count && !(input[index] == ASCII.asterisk && input[index + 1] == ASCII.slash) {
                        index += 1
                    }
                    guard index + 1 < input.count else {
                        throw MySQLParseFailure(
                            offset: start,
                            reason: "SQL 块注释缺少结束标记 */。",
                            candidates: ["补全 */ 结束注释。"]
                        )
                    }
                    index += 2
                    comments.append(CommentTrivia(range: start..<index, sameLineAsPrevious: !hadNewline))
                    hadNewline = false
                    continue
                }
                break
            }

            guard index < input.count else {
                trailingComments = comments
                break
            }

            let start = index
            let byte = input[index]
            let kind: TokenKind

            if byte == ASCII.backtick {
                index = try scanBacktickIdentifier(from: index)
                kind = .backtickIdent
            } else if byte == ASCII.apostrophe || byte == ASCII.quote {
                index = try scanQuotedString(from: index, quote: byte)
                kind = .stringLiteral
            } else if let prefixedEnd = try scanPrefixedLiteral(from: index) {
                index = prefixedEnd
                kind = .stringLiteral
            } else if byte == 0x40 { // '@' user or system variable
                index = try scanAtVariable(from: index)
                kind = .variable
            } else if byte == 0x3F { // '?'
                index += 1
                kind = .variable
            } else if byte == ASCII.colon, index + 1 < input.count, input[index + 1].isSQLIdentifierStart,
                      !(index + 1 < input.count && input[index + 1] == 0x3D) {
                index += 1
                while index < input.count && input[index].isSQLIdentifierContinue { index += 1 }
                kind = .variable
            } else if byte.isDigit || (byte == ASCII.point && index + 1 < input.count && input[index + 1].isDigit) {
                index = scanNumber(from: index)
                kind = .number
            } else if byte == ASCII.openParen {
                guard openParens.count < IndentedOutput.maxDepth else { throw FormatError.nestingTooDeep }
                openParens.append(start)
                index += 1
                kind = .openParen
            } else if byte == ASCII.closeParen {
                guard openParens.popLast() != nil else {
                    throw MySQLParseFailure(
                        offset: start,
                        reason: "存在多余的右括号 )。",
                        candidates: ["检查括号配对或补全左括号 (。"]
                    )
                }
                index += 1
                kind = .closeParen
            } else if byte == ASCII.comma {
                index += 1
                kind = .comma
            } else if byte == ASCII.semicolon {
                index += 1
                kind = .semicolon
            } else if byte == ASCII.point {
                index += 1
                kind = .dot
            } else if let opEnd = scanOperator(from: index) {
                index = opEnd
                kind = .op
            } else if byte.isSQLIdentifierStart {
                index += 1
                while index < input.count && input[index].isSQLIdentifierContinue { index += 1 }
                let upper = String(decoding: input[start..<index], as: UTF8.self).uppercased()
                kind = .word(upper: upper)
            } else {
                throw MySQLParseFailure(
                    offset: start,
                    reason: "SQL 中包含无法识别的字符。",
                    candidates: ["检查选区是否包含非 SQL 文本或非法符号。"]
                )
            }

            tokens.append(Token(kind: kind, range: start..<index, leadingComments: comments, hadNewlineBefore: hadNewline))
        }

        if let unclosed = openParens.last {
            throw MySQLParseFailure(
                offset: unclosed,
                reason: "SQL 左括号 ( 缺少对应的右括号 )。",
                candidates: ["补全 ) 或确认是否完整选中了 SQL 语句。"]
            )
        }
    }

    private func scanBacktickIdentifier(from start: Int) throws -> Int {
        var idx = start + 1
        while idx < input.count {
            if input[idx] == ASCII.backtick {
                if idx + 1 < input.count && input[idx + 1] == ASCII.backtick {
                    idx += 2
                    continue
                }
                return idx + 1
            }
            idx += 1
        }
        throw MySQLParseFailure(offset: start, reason: "反引号标识符缺少结束的 `。", candidates: ["补全反引号 `。"])
    }

    private func scanQuotedString(from start: Int, quote: UInt8) throws -> Int {
        var idx = start + 1
        while idx < input.count {
            let byte = input[idx]
            if byte == ASCII.backslash {
                idx += 1
                guard idx < input.count else {
                    throw MySQLParseFailure(offset: start, reason: "字符串以未完成的反斜杠转义结束。", candidates: ["补全转义字符或结束引号。"])
                }
                idx += 1
                continue
            }
            if byte == quote {
                if idx + 1 < input.count && input[idx + 1] == quote {
                    idx += 2
                    continue
                }
                return idx + 1
            }
            idx += 1
        }
        let quoteName = quote == ASCII.apostrophe ? "'" : "\""
        throw MySQLParseFailure(offset: start, reason: "字符串缺少结束引号 \(quoteName)。", candidates: ["补全字符串结束引号。"])
    }

    private func scanPrefixedLiteral(from start: Int) throws -> Int? {
        let byte = input[start]
        if (byte == 0x4E || byte == 0x6E || byte == 0x58 || byte == 0x78 || byte == 0x42 || byte == 0x62),
           start + 1 < input.count, input[start + 1] == ASCII.apostrophe {
            return try scanQuotedString(from: start + 1, quote: ASCII.apostrophe)
        }
        if byte == 0x5F { // '_utf8mb4'...'
            var idx = start + 1
            while idx < input.count && input[idx].isSQLIdentifierContinue { idx += 1 }
            if idx > start + 1, idx < input.count, input[idx] == ASCII.apostrophe {
                return try scanQuotedString(from: idx, quote: ASCII.apostrophe)
            }
        }
        return nil
    }

    private func scanAtVariable(from start: Int) throws -> Int {
        var idx = start + 1
        if idx < input.count && input[idx] == 0x40 { idx += 1 }
        guard idx < input.count else {
            throw MySQLParseFailure(offset: start, reason: "用户变量或系统变量名称不完整。", candidates: ["检查 @ 后的变量名。"])
        }
        if input[idx] == ASCII.backtick {
            return try scanBacktickIdentifier(from: idx)
        }
        if input[idx] == ASCII.apostrophe || input[idx] == ASCII.quote {
            return try scanQuotedString(from: idx, quote: input[idx])
        }
        guard input[idx].isSQLIdentifierStart else {
            throw MySQLParseFailure(offset: start, reason: "变量名无效。", candidates: ["检查 @ 后的变量名。"])
        }
        while idx < input.count && (input[idx].isSQLIdentifierContinue || input[idx] == ASCII.point) {
            idx += 1
        }
        return idx
    }

    private func scanNumber(from start: Int) -> Int {
        var idx = start
        if input[idx] == 0x30, idx + 1 < input.count,
           input[idx + 1] == 0x78 || input[idx + 1] == 0x58 {
            idx += 2
            while idx < input.count && input[idx].isHexDigit { idx += 1 }
            return idx
        }
        if input[idx] == 0x30, idx + 1 < input.count,
           input[idx + 1] == 0x62 || input[idx + 1] == 0x42 {
            idx += 2
            while idx < input.count && (input[idx] == 0x30 || input[idx] == 0x31) { idx += 1 }
            return idx
        }
        while idx < input.count && input[idx].isDigit { idx += 1 }
        if idx < input.count && input[idx] == ASCII.point {
            idx += 1
            while idx < input.count && input[idx].isDigit { idx += 1 }
        }
        if idx < input.count && (input[idx] == 0x65 || input[idx] == 0x45) {
            let expIndex = idx + 1
            var cursor = expIndex
            if cursor < input.count && (input[cursor] == ASCII.plus || input[cursor] == ASCII.minus) {
                cursor += 1
            }
            if cursor < input.count && input[cursor].isDigit {
                while cursor < input.count && input[cursor].isDigit { cursor += 1 }
                idx = cursor
            }
        }
        return idx
    }

    private func scanOperator(from start: Int) -> Int? {
        let twoOrThree = ["<=>", "->>", "<=", ">=", "<>", "!=", "<<", ">>", ":=", "||", "&&", "->", "::"]
        for sym in twoOrThree where input[start...].starts(with: sym.utf8) {
            return start + sym.utf8.count
        }
        let single: Set<UInt8> = [0x3D, 0x3C, 0x3E, 0x2B, 0x2D, 0x2A, 0x2F, 0x25, 0x21, 0x7E, 0x26, 0x7C, 0x5E]
        if single.contains(input[start]) {
            return start + 1
        }
        return nil
    }

    // MARK: - Formatter

    private mutating func renderTokens() throws {
        var i = 0
        var baseDepth = 0
        var statement = StatementKind.other
        var clause = Clause.none
        var parenStack: [ParenMode] = []
        var caseStack: [CaseState] = []
        var pendingBetween = false
        var atStatementStart = true
        var lastTokenIndex: Int?

        func currentListDepth() -> Int {
            let parenBoost = parenStack.reduce(0) { count, mode in
                switch mode {
                case .subquery: return count
                case .createTableColumns, .multilineList: return count + 1
                case .inline: return count
                }
            }
            return baseDepth + clauseBodyOffset(for: clause) + parenBoost + caseStack.count
        }

        func activeBetween() -> Bool {
            caseStack.last?.pendingBetween ?? pendingBetween
        }

        func setActiveBetween(_ value: Bool) {
            if !caseStack.isEmpty {
                caseStack[caseStack.count - 1].pendingBetween = value
            } else {
                pendingBetween = value
            }
        }

        func emitLeadingComments(_ comments: [CommentTrivia], depth: Int) throws {
            for comment in comments {
                if comment.sameLineAsPrevious && !output.bytes.isEmpty {
                    try output.append(0x20)
                    try output.append(input[comment.range])
                    try output.newline(depth: depth)
                } else {
                    if !output.bytes.isEmpty { try output.newline(depth: depth) }
                    try output.append(input[comment.range])
                    try output.newline(depth: depth)
                }
            }
        }

        while i < tokens.count {
            let token = tokens[i]
            let prev = lastTokenIndex.map { tokens[$0] }

            if atStatementStart {
                statement = detectStatementKind(at: i)
                clause = .none
                pendingBetween = false
                caseStack.removeAll()
                atStatementStart = false
                if !output.bytes.isEmpty {
                    try output.newline(depth: 0)
                    try output.append(0x0A)
                }
            }

            // Determine depth for any leading comments before this token.
            let commentDepth = currentListDepth()
            if !token.leadingComments.isEmpty {
                try emitLeadingComments(token.leadingComments, depth: commentDepth)
            }

            if token.kind == .semicolon {
                guard caseStack.isEmpty else {
                    throw MySQLParseFailure(
                        offset: token.range.lowerBound,
                        reason: "CASE 表达式缺少对应的 END。",
                        candidates: ["在分号前补全 END。"]
                    )
                }
                try output.append(ASCII.semicolon)
                lastTokenIndex = i
                atStatementStart = true
                i += 1
                continue
            }

            if token.kind == .closeParen {
                guard let mode = parenStack.popLast() else {
                    throw MySQLParseFailure(offset: token.range.lowerBound, reason: "存在多余的右括号 )。", candidates: ["检查括号配对。"])
                }
                switch mode {
                case let .subquery(savedStatement, savedClause, savedDepth, savedBetween):
                    statement = savedStatement
                    clause = savedClause
                    baseDepth = savedDepth
                    pendingBetween = savedBetween
                    try output.newline(depth: baseDepth + clauseBodyOffset(for: clause))
                    try output.append(ASCII.closeParen)
                case .createTableColumns:
                    let parentDepth = baseDepth + parenStack.filter {
                        if case .createTableColumns = $0 { return true }
                        if case .multilineList = $0 { return true }
                        return false
                    }.count
                    try output.newline(depth: parentDepth)
                    try output.append(ASCII.closeParen)
                    if statement == .createTable && parenStack.isEmpty {
                        clause = .tableOptions
                    }
                case .multilineList:
                    let closeDepth = baseDepth + clauseBodyOffset(for: clause) + parenStack.filter {
                        if case .createTableColumns = $0 { return true }
                        if case .multilineList = $0 { return true }
                        return false
                    }.count + caseStack.count
                    try output.newline(depth: closeDepth)
                    try output.append(ASCII.closeParen)
                case .inline:
                    try output.append(ASCII.closeParen)
                }
                lastTokenIndex = i
                i += 1
                continue
            }

            if token.kind == .comma {
                try output.append(ASCII.comma)
                let isTopParenList = parenStack.last.map {
                    switch $0 {
                    case .createTableColumns, .multilineList: return true
                    case .inline, .subquery: return false
                    }
                } ?? false
                let shouldBreakAfterComma: Bool
                if parenStack.isEmpty {
                    shouldBreakAfterComma = [.select, .from, .groupBy, .orderBy, .values, .updateSet, .cteHeader, .alterBody].contains(clause)
                } else {
                    shouldBreakAfterComma = isTopParenList
                }
                if shouldBreakAfterComma {
                    let breakDepth: Int
                    if case .cteHeader = clause, parenStack.isEmpty {
                        breakDepth = baseDepth
                    } else if parenStack.isEmpty {
                        breakDepth = baseDepth + clauseBodyOffset(for: clause)
                    } else {
                        breakDepth = currentListDepth()
                    }
                    try output.newline(depth: breakDepth)
                } else {
                    try output.append(0x20)
                }
                lastTokenIndex = i
                i += 1
                continue
            }

            if token.kind == .dot {
                try output.append(ASCII.point)
                lastTokenIndex = i
                i += 1
                continue
            }

            if token.kind == .openParen {
                let closeIdx = matchingCloseParen(from: i)
                let nextIdx = i + 1
                let isSubqueryStart: Bool = {
                    guard nextIdx < closeIdx, case let .word(upper) = tokens[nextIdx].kind else { return false }
                    return upper == "SELECT" || upper == "WITH"
                }()

                let inInlineParen: Bool = {
                    if case .inline = parenStack.last { return true }
                    return false
                }()
                if needsSpaceBeforeOpenParen(prev: prev, clause: clause, statement: statement, isTopLevel: parenStack.isEmpty, inInlineParen: inInlineParen) {
                    try appendSpaceIfNeeded()
                }
                try output.append(ASCII.openParen)

                if isSubqueryStart {
                    guard baseDepth < IndentedOutput.maxDepth - 2 else { throw FormatError.nestingTooDeep }
                    let saved = ParenMode.subquery(
                        savedStatement: statement,
                        savedClause: clause,
                        savedDepth: baseDepth,
                        savedBetween: pendingBetween
                    )
                    parenStack.append(saved)
                    baseDepth += clauseBodyOffset(for: clause) + 1
                    statement = detectStatementKind(at: nextIdx)
                    clause = .none
                    pendingBetween = false
                    try output.newline(depth: baseDepth)
                } else if statement == .createTable && parenStack.isEmpty && clause == .none {
                    parenStack.append(.createTableColumns)
                    try output.newline(depth: baseDepth + 1)
                } else if shouldFormatParenAsMultiline(from: i, to: closeIdx, clause: clause, statement: statement, prev: prev) {
                    parenStack.append(.multilineList)
                    try output.newline(depth: currentListDepth())
                } else {
                    parenStack.append(.inline)
                }
                lastTokenIndex = i
                i += 1
                continue
            }

            // Handle multi-word and single-word SQL clauses at top level of current query/statement.
            if case let .word(upper) = token.kind {
                if upper == "CASE" && !isIdentifierPosition(prev: prev) {
                    try appendSpaceIfNeeded()
                    try output.append("CASE")
                    caseStack.append(CaseState(baseDepth: currentListDepth()))
                    lastTokenIndex = i
                    i += 1
                    continue
                }
                if upper == "WHEN", !caseStack.isEmpty {
                    let caseDepth = caseStack[caseStack.count - 1].baseDepth + 1
                    try output.newline(depth: caseDepth)
                    try output.append("WHEN")
                    lastTokenIndex = i
                    i += 1
                    continue
                }
                if upper == "ELSE", !caseStack.isEmpty {
                    let caseDepth = caseStack[caseStack.count - 1].baseDepth + 1
                    try output.newline(depth: caseDepth)
                    try output.append("ELSE")
                    lastTokenIndex = i
                    i += 1
                    continue
                }
                if upper == "END", !caseStack.isEmpty {
                    let state = caseStack.removeLast()
                    try output.newline(depth: state.baseDepth)
                    try output.append("END")
                    lastTokenIndex = i
                    i += 1
                    continue
                }

                // Multi-word and single-word clauses when not inside inline parentheses.
                let insideSubqueryRoot = parenStack.allSatisfy {
                    if case .subquery = $0 { return true }
                    return false
                }
                if insideSubqueryRoot {
                    if let transition = try handleTopLevelClause(at: i, statement: &statement, clause: &clause, baseDepth: baseDepth, prev: prev) {
                        if transition.resetBetween { setActiveBetween(false) }
                        lastTokenIndex = i + transition.consumed - 1
                        i += transition.consumed
                        continue
                    }
                }

                // AND / OR line breaking in WHERE, HAVING, JOIN ON, or multiline boolean parens.
                let inMultilineParen: Bool = {
                    if case .multilineList = parenStack.last { return true }
                    return false
                }()
                if (upper == "AND" || upper == "OR"),
                   (insideSubqueryRoot && [.whereClause, .having, .joinCondition].contains(clause)) || inMultilineParen {
                    if upper == "AND" && activeBetween() {
                        setActiveBetween(false)
                        try appendSpaceIfNeeded()
                        try output.append("AND")
                        lastTokenIndex = i
                        i += 1
                        continue
                    }
                    let breakDepth = insideSubqueryRoot ? (baseDepth + 1) : currentListDepth()
                    try output.newline(depth: breakDepth)
                    try output.append(upper)
                    lastTokenIndex = i
                    i += 1
                    continue
                }

                if upper == "BETWEEN" {
                    setActiveBetween(true)
                }

                // General word emission with safe keyword uppercasing.
                try appendSpaceIfNeeded(prev: prev, current: token, clause: clause)
                let rendered = renderWord(at: i, upper: upper, prev: prev, statement: statement, clause: clause, inParens: !parenStack.isEmpty)
                try output.append(rendered)
                lastTokenIndex = i
                i += 1
                continue
            }

            // Operators, numbers, strings, backtick identifiers, variables.
            try appendTokenWithSpacing(token, index: i, prev: prev, statement: statement, clause: clause)
            lastTokenIndex = i
            i += 1
        }

        if !caseStack.isEmpty {
            throw MySQLParseFailure(
                offset: tokens.last?.range.lowerBound ?? 0,
                reason: "CASE 表达式缺少对应的 END。",
                candidates: ["补全 CASE 表达式的 END 关键字。"]
            )
        }

        if !trailingComments.isEmpty {
            try emitLeadingComments(trailingComments, depth: 0)
            output.trimTrailingWhitespace()
        }
    }

    private struct ClauseTransition {
        let consumed: Int
        let resetBetween: Bool
    }

    private mutating func handleTopLevelClause(
        at index: Int,
        statement: inout StatementKind,
        clause: inout Clause,
        baseDepth: Int,
        prev: Token?
    ) throws -> ClauseTransition? {
        func word(at offset: Int) -> String? {
            guard index + offset < tokens.count, case let .word(u) = tokens[index + offset].kind else { return nil }
            return u
        }

        guard let w0 = word(at: 0) else { return nil }
        let w1 = word(at: 1)
        let w2 = word(at: 2)
        let w3 = word(at: 3)

        // Do not treat column identifiers following '.' as clauses (e.g. t.select).
        if prev?.kind == .dot { return nil }

        // Multi-word set operations
        if w0 == "UNION" || w0 == "INTERSECT" || w0 == "EXCEPT" {
            let count = (w1 == "ALL" || w1 == "DISTINCT") ? 2 : 1
            try output.newline(depth: baseDepth)
            try emitUppercaseWords(from: index, count: count)
            clause = .none
            return ClauseTransition(consumed: count, resetBetween: true)
        }

        // WITH / WITH RECURSIVE
        if w0 == "WITH" && clause == .none {
            let count = (w1 == "RECURSIVE") ? 2 : 1
            try emitUppercaseWords(from: index, count: count)
            statement = .withCTE
            clause = .cteHeader
            return ClauseTransition(consumed: count, resetBetween: true)
        }

        // SELECT [+ modifiers]
        if w0 == "SELECT" {
            if !output.bytes.isEmpty && prev?.kind != .openParen {
                try output.newline(depth: baseDepth)
            }
            var count = 1
            while let mod = word(at: count), selectModifiers.contains(mod) {
                count += 1
            }
            try emitUppercaseWords(from: index, count: count)
            try output.newline(depth: baseDepth + 1)
            statement = .query
            clause = .select
            return ClauseTransition(consumed: count, resetBetween: true)
        }

        // FROM (keep `DELETE FROM` on the same line; break before `FROM` in SELECT or multi-table DELETE)
        if w0 == "FROM" {
            let keepInlineDeleteFrom = statement == .delete && clause == .none && {
                guard let prevWord = prevWord(prev) else { return false }
                return ["DELETE", "LOW_PRIORITY", "QUICK", "IGNORE"].contains(prevWord)
            }()
            if keepInlineDeleteFrom {
                try appendSpaceIfNeeded()
            } else {
                try output.newline(depth: baseDepth)
            }
            try output.append("FROM")
            clause = .from
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // JOIN variants
        if let joinCount = matchJoinClause(w0: w0, w1: w1, w2: w2, w3: w3) {
            try output.newline(depth: baseDepth)
            try emitUppercaseWords(from: index, count: joinCount)
            clause = .join
            return ClauseTransition(consumed: joinCount, resetBetween: true)
        }

        // ON / USING inside JOIN
        if (w0 == "ON" || w0 == "USING"), clause == .join {
            try output.newline(depth: baseDepth + 1)
            try output.append(w0)
            clause = .joinCondition
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // ON DUPLICATE KEY UPDATE
        if w0 == "ON", w1 == "DUPLICATE", w2 == "KEY", w3 == "UPDATE" {
            try output.newline(depth: baseDepth)
            try output.append("ON DUPLICATE KEY UPDATE")
            try output.newline(depth: baseDepth + 1)
            clause = .updateSet
            return ClauseTransition(consumed: 4, resetBetween: true)
        }

        // WHERE
        if w0 == "WHERE" {
            try output.newline(depth: baseDepth)
            try output.append("WHERE")
            clause = .whereClause
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // GROUP BY / ORDER BY
        if (w0 == "GROUP" || w0 == "ORDER"), w1 == "BY" {
            try output.newline(depth: baseDepth)
            try output.append("\(w0) BY")
            try output.newline(depth: baseDepth + 1)
            clause = (w0 == "GROUP") ? .groupBy : .orderBy
            return ClauseTransition(consumed: 2, resetBetween: true)
        }

        // HAVING
        if w0 == "HAVING" {
            try output.newline(depth: baseDepth)
            try output.append("HAVING")
            clause = .having
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // LIMIT / OFFSET
        if w0 == "LIMIT" || (w0 == "OFFSET" && clause == .limit) {
            if w0 == "LIMIT" {
                try output.newline(depth: baseDepth)
                clause = .limit
            } else {
                try appendSpaceIfNeeded()
            }
            try output.append(w0)
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // FOR UPDATE / FOR SHARE / LOCK IN SHARE MODE
        if w0 == "FOR", (w1 == "UPDATE" || w1 == "SHARE") {
            try output.newline(depth: baseDepth)
            try emitUppercaseWords(from: index, count: 2)
            clause = .other
            return ClauseTransition(consumed: 2, resetBetween: true)
        }
        if w0 == "LOCK", w1 == "IN", w2 == "SHARE", w3 == "MODE" {
            try output.newline(depth: baseDepth)
            try emitUppercaseWords(from: index, count: 4)
            clause = .other
            return ClauseTransition(consumed: 4, resetBetween: true)
        }

        // VALUES / VALUE in INSERT or REPLACE (not VALUES(col) function!)
        if (w0 == "VALUES" || w0 == "VALUE"),
           (statement == .insert || clause == .insertColumns),
           prev?.kind != .op {
            try output.newline(depth: baseDepth)
            try output.append(w0)
            try output.newline(depth: baseDepth + 1)
            clause = .values
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // SET in UPDATE
        if w0 == "SET" && statement == .update {
            try output.newline(depth: baseDepth)
            try output.append("SET")
            try output.newline(depth: baseDepth + 1)
            clause = .updateSet
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        // ALTER TABLE header -> body starts on next line when first alteration keyword appears
        if statement == .alterTable && clause == .none && alterActionKeywords.contains(w0),
           prev?.kind == .backtickIdent || prevWord(prev) != nil {
            try output.newline(depth: baseDepth + 1)
            try output.append(w0)
            clause = .alterBody
            return ClauseTransition(consumed: 1, resetBetween: true)
        }

        return nil
    }

    private func matchJoinClause(w0: String, w1: String?, w2: String?, w3: String?) -> Int? {
        if w0 == "JOIN" || w0 == "STRAIGHT_JOIN" { return 1 }
        if (w0 == "INNER" || w0 == "CROSS" || w0 == "LEFT" || w0 == "RIGHT") && w1 == "JOIN" { return 2 }
        if (w0 == "LEFT" || w0 == "RIGHT") && w1 == "OUTER" && w2 == "JOIN" { return 3 }
        if w0 == "NATURAL" {
            if w1 == "JOIN" { return 2 }
            if (w1 == "LEFT" || w1 == "RIGHT") && w2 == "JOIN" { return 3 }
            if (w1 == "LEFT" || w1 == "RIGHT") && w2 == "OUTER" && w3 == "JOIN" { return 4 }
        }
        return nil
    }

    private mutating func emitUppercaseWords(from index: Int, count: Int) throws {
        for offset in 0..<count {
            let tok = tokens[index + offset]
            if offset > 0 {
                if !tok.leadingComments.isEmpty {
                    for c in tok.leadingComments {
                        try output.append(0x20)
                        try output.append(input[c.range])
                    }
                }
                try output.append(0x20)
            }
            if case let .word(upper) = tok.kind {
                try output.append(upper)
            } else {
                try output.append(input[tok.range])
            }
        }
    }

    private mutating func appendTokenWithSpacing(
        _ token: Token,
        index: Int,
        prev: Token?,
        statement: StatementKind,
        clause: Clause
    ) throws {
        let textRange = token.range
        if token.kind == .op {
            let rawOp = String(decoding: input[textRange], as: UTF8.self)
            // JSON path operators (->, ->>), unary signs (+, -, ~, !), SELECT *, table.*, and CREATE TABLE options (=).
            if rawOp == "->" || rawOp == "->>" || rawOp == "::" {
                try output.append(input[textRange])
                return
            }
            if rawOp == "*" && (prev?.kind == .dot || prev?.kind == .openParen) {
                try output.append(ASCII.asterisk)
                return
            }
            if (rawOp == "+" || rawOp == "-" || rawOp == "~" || rawOp == "!") && isUnaryPosition(prev: prev) {
                if prev != nil && prev?.kind != .openParen {
                    try appendSpaceIfNeeded()
                }
                try output.append(input[textRange])
                return
            }
            if rawOp == "=" && clause == .tableOptions {
                try output.append(rawOp)
                return
            }
            try appendSpaceIfNeeded()
            try output.append(input[textRange])
            return
        }

        try appendSpaceIfNeeded(prev: prev, current: token, clause: clause)
        try output.append(input[textRange])
    }

    private mutating func appendSpaceIfNeeded(prev: Token? = nil, current: Token? = nil, clause: Clause = .none) throws {
        guard let last = output.bytes.last else { return }
        if last == 0x20 || last == 0x0A || last == 0x09 { return }
        if last == ASCII.openParen || last == ASCII.point { return }

        if let prev, case .op = prev.kind {
            let opStr = String(decoding: input[prev.range], as: UTF8.self)
            if opStr == "->" || opStr == "->>" || opStr == "::" || opStr == "~" || opStr == "!" {
                return
            }
            if (opStr == "+" || opStr == "-") && isUnaryOperatorToken(prevIndex: findTokenIndex(before: current)) {
                return
            }
            if opStr == "=" && clause == .tableOptions {
                return
            }
        }

        try output.append(0x20)
    }

    private func findTokenIndex(before token: Token?) -> Int? {
        guard let token else { return nil }
        return tokens.firstIndex(where: { $0.range == token.range })
    }

    private func isUnaryOperatorToken(prevIndex: Int?) -> Bool {
        guard let prevIndex, prevIndex >= 1 else { return false }
        let opIdx = prevIndex - 1
        let beforeOp = opIdx >= 1 ? tokens[opIdx - 1] : nil
        return isUnaryPosition(prev: beforeOp)
    }

    private func isUnaryPosition(prev: Token?) -> Bool {
        guard let prev else { return true }
        switch prev.kind {
        case .openParen, .comma, .semicolon, .op:
            return true
        case let .word(upper):
            return expressionKeywordBeforeUnary.contains(upper)
        default:
            return false
        }
    }

    private func isIdentifierPosition(prev: Token?) -> Bool {
        prev?.kind == .dot
    }

    private func needsSpaceBeforeOpenParen(prev: Token?, clause: Clause, statement: StatementKind, isTopLevel: Bool, inInlineParen: Bool) -> Bool {
        guard let prev else { return false }
        switch prev.kind {
        case .openParen, .dot:
            return false
        case .backtickIdent:
            // Prefix index lengths such as `(\`col\`(32))` inside an inline column list omit the space;
            // table/index names before column lists keep a space.
            return !inInlineParen
        case .op:
            let opStr = String(decoding: input[prev.range], as: UTF8.self)
            return !(opStr == "-" || opStr == "+" || opStr == "~" || opStr == "!")
        case let .word(upper):
            if upper == "VALUES" || upper == "VALUE" {
                return statement == .insert && clause == .values
            }
            if upper == "INSERT" || upper == "INTO" || upper == "USING" || upper == "AS" || upper == "IN"
                || upper == "EXISTS" || upper == "NOT" || upper == "AND" || upper == "OR" || upper == "ON"
                || upper == "OVER" || upper == "WHERE" || upper == "SET" || upper == "RETURN"
                || upper == "CHECK" || upper == "KEY" || upper == "INDEX" || upper == "REFERENCES" {
                return true
            }
            return isTopLevel && clause == .none && (statement == .insert || statement == .createTable)
        default:
            return true
        }
    }

    private func renderWord(
        at index: Int,
        upper: String,
        prev: Token?,
        statement: StatementKind,
        clause: Clause,
        inParens: Bool
    ) -> String {
        if prev?.kind == .dot {
            return String(decoding: input[tokens[index].range], as: UTF8.self)
        }
        let nextKind: TokenKind? = index + 1 < tokens.count ? tokens[index + 1].kind : nil

        if statement == .createTable || statement == .alterTable {
            let inDDLDefinition = inParens || clause == .alterBody
            if ddlKeywords.contains(upper) || (inDDLDefinition && ddlTypeKeywords.contains(upper)) {
                return upper
            }
            if clause == .tableOptions && tableOptionKeywords.contains(upper) {
                return upper
            }
        }
        if upper == "KEY", (statement == .createTable || statement == .alterTable || prevWord(prev) == "DUPLICATE") {
            return "KEY"
        }

        // Standard SQL keywords in unambiguous grammatical roles are uppercased; column/table identifiers keep original case.
        if nextKind == .openParen && !alwaysUppercaseKeywords.contains(upper) && upper != "VALUES"
            && !(statement == .createTable && ddlTypeKeywords.contains(upper)) {
            if sqlBuiltinFunctionsToUppercase.contains(upper) { return upper }
            return String(decoding: input[tokens[index].range], as: UTF8.self)
        }

        if alwaysUppercaseKeywords.contains(upper) {
            return upper
        }
        if upper == "DESC" {
            let isDescKeyword = clause == .orderBy || (index == 0 || tokens[index - 1].kind == .semicolon)
            return isDescKeyword ? "DESC" : String(decoding: input[tokens[index].range], as: UTF8.self)
        }
        if upper == "ASC" && clause == .orderBy {
            return "ASC"
        }
        if upper == "DEFAULT", statement == .createTable || statement == .alterTable {
            return "DEFAULT"
        }
        if upper == "AUTO_INCREMENT", statement == .createTable || statement == .alterTable {
            return "AUTO_INCREMENT"
        }
        if upper == "IF", nextKind == .word(upper: "NOT") || nextKind == .word(upper: "EXISTS") || index == 0 {
            return "IF"
        }
        if statement == .other && index == 0 && Self.statementStarterKeywords.contains(upper) {
            return upper
        }
        if statement == .other && ["TABLES", "DATABASES", "COLUMNS", "INDEX", "INDEXES", "CREATE", "TABLE", "STATUS", "VARIABLES", "PROCESSLIST", "IF", "EXISTS", "NAMES"].contains(upper) {
            return upper
        }
        return String(decoding: input[tokens[index].range], as: UTF8.self)
    }

    private func prevWord(_ prev: Token?) -> String? {
        guard let prev, case let .word(u) = prev.kind else { return nil }
        return u
    }

    private func detectStatementKind(at index: Int) -> StatementKind {
        guard index < tokens.count, case let .word(upper) = tokens[index].kind else { return .other }
        switch upper {
        case "SELECT": return .query
        case "WITH": return .withCTE
        case "INSERT", "REPLACE": return .insert
        case "UPDATE": return .update
        case "DELETE": return .delete
        case "ALTER": return .alterTable
        case "CREATE":
            var look = index + 1
            while look < min(index + 4, tokens.count), case let .word(w) = tokens[look].kind {
                if w == "TABLE" { return .createTable }
                look += 1
            }
            return .other
        default: return .other
        }
    }

    private func clauseBodyOffset(for clause: Clause) -> Int {
        switch clause {
        case .select, .groupBy, .orderBy, .values, .updateSet, .alterBody:
            return 1
        default:
            return 0
        }
    }

    private func matchingCloseParen(from openIndex: Int) -> Int {
        var depth = 0
        for idx in openIndex..<tokens.count {
            if tokens[idx].kind == .openParen { depth += 1 }
            else if tokens[idx].kind == .closeParen {
                depth -= 1
                if depth == 0 { return idx }
            }
        }
        return tokens.count - 1
    }

    private func shouldFormatParenAsMultiline(
        from openIndex: Int,
        to closeIndex: Int,
        clause: Clause,
        statement: StatementKind,
        prev: Token?
    ) -> Bool {
        if statement == .insert && clause == .none && prev?.kind != .word(upper: "VALUES") {
            // INSERT INTO tbl (col1, col2, ...) — break when 4+ columns or comments present.
            var commas = 0
            for idx in (openIndex + 1)..<closeIndex {
                if !tokens[idx].leadingComments.isEmpty { return true }
                if tokens[idx].kind == .comma { commas += 1 }
            }
            return commas >= 3
        }

        // Boolean expression group in WHERE / HAVING / JOIN ON: break when long or contains nested AND/OR.
        if [.whereClause, .having, .joinCondition].contains(clause) && prev?.kind != .word(upper: "IN") {
            var hasLogical = false
            var depth = 0
            for idx in (openIndex + 1)..<closeIndex {
                let tok = tokens[idx]
                if !tok.leadingComments.isEmpty { return true }
                if tok.kind == .openParen { depth += 1 }
                else if tok.kind == .closeParen { depth -= 1 }
                else if depth == 0, case let .word(u) = tok.kind, (u == "AND" || u == "OR") {
                    hasLogical = true
                }
            }
            if hasLogical {
                let spanBytes = tokens[closeIndex].range.upperBound - tokens[openIndex].range.lowerBound
                return spanBytes > 56
            }
        }

        return false
    }

    // MARK: - Keyword Tables

    private static let statementStarterKeywords: Set<String> = [
        "SELECT", "WITH", "INSERT", "REPLACE", "UPDATE", "DELETE",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "RENAME",
        "SHOW", "DESCRIBE", "DESC", "EXPLAIN", "USE", "SET",
        "CALL", "DO", "START", "BEGIN", "COMMIT", "ROLLBACK",
        "SAVEPOINT", "LOCK", "UNLOCK", "GRANT", "REVOKE",
        "ANALYZE", "CHECK", "OPTIMIZE", "REPAIR", "FLUSH", "KILL",
        "PREPARE", "EXECUTE", "DEALLOCATE", "LOAD", "HANDLER", "VALUES", "TABLE",
    ]

    private let selectModifiers: Set<String> = [
        "ALL", "DISTINCT", "DISTINCTROW", "HIGH_PRIORITY", "STRAIGHT_JOIN",
        "SQL_SMALL_RESULT", "SQL_BIG_RESULT", "SQL_BUFFER_RESULT",
        "SQL_NO_CACHE", "SQL_CALC_FOUND_ROWS",
    ]

    private let alterActionKeywords: Set<String> = [
        "ADD", "ALTER", "CHANGE", "DROP", "MODIFY", "RENAME", "DISABLE", "ENABLE", "CONVERT", "FORCE",
    ]

    private let expressionKeywordBeforeUnary: Set<String> = [
        "SELECT", "WHERE", "AND", "OR", "XOR", "NOT", "ON", "SET", "VALUES", "VALUE",
        "THEN", "ELSE", "WHEN", "CASE", "RETURN", "LIMIT", "OFFSET", "AS",
        "IN", "LIKE", "REGEXP", "RLIKE", "IS", "BETWEEN", "HAVING", "INTO",
    ]

    private let alwaysUppercaseKeywords: Set<String> = [
        "SELECT", "FROM", "WHERE", "AND", "OR", "XOR", "NOT", "IS", "IN",
        "LIKE", "RLIKE", "REGEXP", "BETWEEN", "EXISTS", "NULL", "TRUE", "FALSE",
        "AS", "DISTINCT", "ALL", "CASE", "WHEN", "THEN", "ELSE", "END",
        "JOIN", "INNER", "LEFT", "RIGHT", "OUTER", "CROSS", "NATURAL", "ON", "USING",
        "GROUP", "HAVING", "ORDER", "BY", "LIMIT", "OFFSET",
        "UNION", "INTERSECT", "EXCEPT", "WITH", "RECURSIVE",
        "INSERT", "INTO", "VALUES", "REPLACE", "UPDATE", "SET", "DELETE",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "TABLE", "VIEW", "DATABASE", "SCHEMA",
        "PRIMARY", "FOREIGN", "REFERENCES", "CONSTRAINT", "UNIQUE", "CHECK",
        "OVER", "PARTITION", "ROWS", "RANGE", "UNBOUNDED", "PRECEDING", "FOLLOWING", "CURRENT", "ROW",
        "DUPLICATE", "IGNORE", "TEMPORARY", "FOR", "SHARE",
    ]

    private let ddlKeywords: Set<String> = [
        "NOT", "NULL", "PRIMARY", "KEY", "UNIQUE", "INDEX", "FULLTEXT", "SPATIAL",
        "CONSTRAINT", "FOREIGN", "REFERENCES", "CHECK", "DEFAULT", "AUTO_INCREMENT",
        "UNSIGNED", "SIGNED", "ZEROFILL", "BINARY", "COLLATE", "CHARACTER", "SET",
        "CHARSET", "COMMENT", "GENERATED", "ALWAYS", "AS", "VIRTUAL", "STORED",
        "AFTER", "FIRST", "ADD", "COLUMN", "MODIFY", "CHANGE", "DROP", "CASCADE", "RESTRICT",
        "ON", "UPDATE", "DELETE", "CURRENT_TIMESTAMP", "IF", "EXISTS",
    ]

    private let ddlTypeKeywords: Set<String> = [
        "TINYINT", "SMALLINT", "MEDIUMINT", "INT", "INTEGER", "BIGINT",
        "DECIMAL", "NUMERIC", "FLOAT", "DOUBLE", "REAL", "BIT",
        "CHAR", "VARCHAR", "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT",
        "BINARY", "VARBINARY", "TINYBLOB", "BLOB", "MEDIUMBLOB", "LONGBLOB",
        "DATE", "DATETIME", "TIMESTAMP", "TIME", "YEAR",
        "ENUM", "SET", "JSON", "BOOLEAN", "BOOL",
    ]

    private let tableOptionKeywords: Set<String> = [
        "ENGINE", "AUTO_INCREMENT", "DEFAULT", "CHARSET", "CHARACTER", "SET",
        "COLLATE", "COMMENT", "ROW_FORMAT", "KEY_BLOCK_SIZE", "STATS_PERSISTENT",
    ]

    private let sqlBuiltinFunctionsToUppercase: Set<String> = [
        "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "IFNULL", "NULLIF", "IF",
        "CONCAT", "CONCAT_WS", "GROUP_CONCAT", "SUBSTRING", "SUBSTR", "TRIM", "LTRIM", "RTRIM",
        "LOWER", "UPPER", "LENGTH", "CHAR_LENGTH", "REPLACE", "CAST", "CONVERT",
        "NOW", "CURDATE", "CURRENT_TIMESTAMP", "DATE_FORMAT", "DATEDIFF", "TIMESTAMPDIFF",
        "JSON_EXTRACT", "JSON_UNQUOTE", "JSON_OBJECT", "JSON_ARRAY", "JSON_CONTAINS",
        "ROW_NUMBER", "RANK", "DENSE_RANK", "LAG", "LEAD", "FIRST_VALUE", "LAST_VALUE",
        "ROUND", "FLOOR", "CEIL", "CEILING", "ABS", "MOD", "VALUES",
    ]
}
