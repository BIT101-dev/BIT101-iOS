import Dispatch
import Foundation
import SwiftOperators
import SwiftParser
import SwiftSyntax

struct StyleFact: Encodable {
    let start: Int
    let depth: Int
}

struct LiteralPartFact: Encodable {
    let start: Int
    let end: Int
    let isExpression: Bool
}

struct LiteralFact: Encodable {
    let start: Int
    let end: Int
    let pounds: String
    let quote: String
    let value: String?
    let parts: [LiteralPartFact]
}

final class StyleVisitor: SyntaxAnyVisitor {
    private(set) var nesting: [StyleFact] = []
    private(set) var literals: [LiteralFact] = []
    private var levels = [0]

    private func isRoot(_ node: Syntax) -> Bool {
        node.is(FunctionDeclSyntax.self)
            || node.is(InitializerDeclSyntax.self)
            || node.is(DeinitializerDeclSyntax.self)
            || node.is(AccessorBlockSyntax.self)
            || node.is(AccessorDeclSyntax.self)
            || node.is(SubscriptDeclSyntax.self)
            || node.is(StructDeclSyntax.self)
            || node.is(ClassDeclSyntax.self)
            || node.is(EnumDeclSyntax.self)
            || node.is(ActorDeclSyntax.self)
    }

    private func isLevel(_ node: Syntax) -> Bool {
        if node.is(IfExprSyntax.self), node.parent?.is(IfExprSyntax.self) == true {
            return false
        }
        return node.is(IfExprSyntax.self)
            || node.is(GuardStmtSyntax.self)
            || node.is(ForStmtSyntax.self)
            || node.is(WhileStmtSyntax.self)
            || node.is(RepeatStmtSyntax.self)
            || node.is(SwitchExprSyntax.self)
            || node.is(DoStmtSyntax.self)
            || node.is(DeferStmtSyntax.self)
            || node.is(ClosureExprSyntax.self)
            || node.is(TernaryExprSyntax.self)
    }

    override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
        if let literal = node.as(StringLiteralExprSyntax.self) {
            literals.append(
                LiteralFact(
                    start: literal.positionAfterSkippingLeadingTrivia.utf8Offset,
                    end: literal.endPositionBeforeTrailingTrivia.utf8Offset,
                    pounds: literal.openingPounds?.text ?? "",
                    quote: literal.openingQuote.text,
                    value: literal.representedLiteralValue,
                    parts: literal.segments.map { part in
                        LiteralPartFact(
                            start: part.position.utf8Offset,
                            end: part.endPosition.utf8Offset,
                            isExpression: part.is(ExpressionSegmentSyntax.self)
                        )
                    }
                ))
        }
        if isRoot(node) {
            levels.append(0)
        } else if isLevel(node) {
            levels[levels.count - 1] += 1
            nesting.append(
                StyleFact(
                    start: node.positionAfterSkippingLeadingTrivia.utf8Offset,
                    depth: levels[levels.count - 1]
                ))
        }
        return .visitChildren
    }

    override func visitAnyPost(_ node: Syntax) {
        if isRoot(node) {
            levels.removeLast()
        } else if isLevel(node) {
            levels[levels.count - 1] -= 1
        }
    }
}

final class EscapedIdentifierNormalizer: SyntaxRewriter {
    override func visit(_ original: TokenSyntax) -> TokenSyntax {
        guard case .identifier(let name) = original.tokenKind, name.hasPrefix("`"),
            name.hasSuffix("`")
        else { return original }
        var token = original
        token.tokenKind = .identifier(String(name.dropFirst().dropLast()))
        token.leadingTrivia += .spaces(1)
        token.trailingTrivia = .spaces(1) + token.trailingTrivia
        return token
    }
}

@main
enum SwiftSyntaxMain {
    static func indexSource(_ source: String, interactions: Set<String>) -> FileFacts {
        let parsed = Parser.parse(source: source)
        let tree = EscapedIdentifierNormalizer(viewMode: .sourceAccurate).rewrite(parsed)
        let visitor = FactVisitor(viewMode: .sourceAccurate)
        visitor.interactionNames = interactions
        visitor.sourceBytes = Array(source.utf8)
        visitor.walk(tree)
        let style = StyleVisitor(viewMode: .sourceAccurate)
        let folded = try? OperatorTable.standardOperators.foldAll(parsed)
        style.walk(folded ?? Syntax(parsed))
        let identifiers = tree.tokens(viewMode: .sourceAccurate).compactMap { token -> String? in
            if case .identifier(let name) = token.tokenKind { return name }
            return nil
        }
        return FileFacts(
            source: source,
            styleNesting: style.nesting,
            styleLiterals: style.literals,
            hasParseErrors: tree.hasError,
            imports: visitor.imports,
            identifiers: identifiers,
            scopedIdentifiers: visitor.scopedIdentifiers,
            stringSegments: visitor.stringSegments,
            regexRanges: visitor.regexRanges,
            declarations: visitor.declarations,
            enumCases: visitor.enumCases,
            calls: visitor.calls,
            invocations: visitor.invocations,
            functions: visitor.functions,
            tests: visitor.tests,
            functionReturns: visitor.functionReturns,
            selectionControls: visitor.selectionControls,
            feedbackModifiers: visitor.feedbackModifiers,
            alertModifiers: visitor.alertModifiers,
            typedVariables: visitor.typedVariables,
            typeAliases: visitor.typeAliases,
            genericConstraints: visitor.genericConstraints,
            listIcons: visitor.listIcons,
            listControls: visitor.listControls,
            listStyleModifiers: visitor.listStyleModifiers,
            accessibilityModifiers: visitor.accessibilityModifiers,
            accessibilityControls: visitor.accessibilityControls,
            accessibilityControlCandidates: visitor.accessibilityControlCandidates,
            functionRanges: visitor.functionRanges,
            accessorRanges: visitor.accessorRanges,
            callableRanges: visitor.callableRanges,
            inlineClosureRanges: visitor.inlineClosureRanges,
            initializers: visitor.initializers,
            nonRenderedRanges: visitor.nonRenderedRanges,
            lifecycleRanges: visitor.lifecycleRanges,
            members: visitor.members,
            forceUnwraps: visitor.forceUnwraps,
            emptyCatchClauses: visitor.emptyCatchClauses,
            discardedOptionalTries: visitor.discardedOptionalTries,
            expressions: visitor.expressions,
            bindings: visitor.bindings,
            controlFlow: visitor.controlFlow,
            expressionFlow: visitor.expressionFlow,
            typeNames: visitor.typeNames
        )
    }

    static func main() throws {
        let inputData = FileHandle.standardInput.readDataToEndOfFile()
        let input = try JSONDecoder().decode(Input.self, from: inputData)
        let interactions = Set(input.interactionNames)
        var items: [(key: String, source: String)] = []
        for path in input.paths {
            items.append((path, try String(contentsOfFile: path, encoding: .utf8)))
        }
        for entry in input.sources ?? [] {
            items.append((entry.name, entry.source))
        }
        var results = [FileFacts?](repeating: nil, count: items.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            let facts = indexSource(items[index].source, interactions: interactions)
            lock.lock()
            results[index] = facts
            lock.unlock()
        }
        var output: [String: FileFacts] = [:]
        for (index, item) in items.enumerated() {
            if let facts = results[index] {
                output[item.key] = facts
            }
        }
        let encoded = try JSONEncoder().encode(output)
        print(String(decoding: encoded, as: UTF8.self))
    }
}
