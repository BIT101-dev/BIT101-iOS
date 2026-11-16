#!/usr/bin/env python3
"""Format maintained code using the repository's 100-character line width."""

from __future__ import annotations

import argparse
import ast
import io
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tokenize

_SCRIPTS = Path(__file__).resolve().parent
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _dir = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _dir not in sys.path:
        sys.path.insert(0, _dir)

from code_style import shell_tokens
from python_shell import visit_python_shell
from validation_inputs import repository_input_names

ROOT = Path(__file__).resolve().parents[1]


def _value_chunks(value, width: int):
    start = 0
    while start < len(value):
        end = start + 1
        while end < len(value) and len(repr(value[start : end + 1])) <= width:
            end += 1
        yield value[start:end]
        start = end


def _literal_parts(node, width: int) -> list[str]:
    if isinstance(node, ast.Constant):
        return [repr(part) for part in _value_chunks(node.value, width)] or [repr(node.value)]
    parts = []
    for value in node.values:
        if isinstance(value, ast.Constant):
            parts.extend(
                ast.unparse(ast.JoinedStr(values=[ast.Constant(part)]))
                for part in _value_chunks(value.value, width - 3)
            )
        else:
            parts.append(ast.unparse(ast.JoinedStr(values=[value])))
    return parts or ["f''"]


class _LiteralVisitor(ast.NodeVisitor):
    def __init__(self) -> None:
        self.nodes: list[ast.AST] = []

    def visit_JoinedStr(self, node: ast.JoinedStr) -> None:
        self.nodes.append(node)

    def visit_Constant(self, node: ast.Constant) -> None:
        if isinstance(node.value, (str, bytes)):
            self.nodes.append(node)


def wrap_literals(source: str) -> str:
    visitor = _LiteralVisitor()
    visitor.visit(ast.parse(source))
    lines = source.splitlines(keepends=True)
    offsets = [0]
    for line in lines:
        offsets.append(offsets[-1] + len(line.encode()))
    comments = [
        token
        for token in tokenize.generate_tokens(io.StringIO(source).readline)
        if token.type == tokenize.COMMENT
    ]
    changes = []
    for node in visitor.nodes:
        widths = [len(text.rstrip("\n")) for text in lines[node.lineno - 1 : node.end_lineno]]
        prefix = lines[node.lineno - 1].encode()[: node.col_offset].decode()
        if max(widths) <= 100:
            continue
        indent = " " * (len(prefix) - len(prefix.lstrip()))
        parts = _literal_parts(node, 85 - len(indent))
        leading = [
            comment.string
            for comment in comments
            if (node.lineno, node.col_offset) <= comment.start
            and comment.end <= (node.end_lineno, node.end_col_offset)
        ]
        body = "\n".join(indent + "    " + part for part in leading + parts)
        replacement = "(\n" + body + "\n" + indent + ")"
        start = offsets[node.lineno - 1] + node.col_offset
        end = offsets[node.end_lineno - 1] + node.end_col_offset
        changes.append((start, end, replacement.encode()))
    data = source.encode()
    for start, end, replacement in sorted(changes, reverse=True):
        data = data[:start] + replacement + data[end:]
    result = data.decode()
    if ast.dump(ast.parse(source)) != ast.dump(ast.parse(result)):
        raise ValueError("字符串排版改变了 Python 语法树")
    return result


def _protected_shell_columns(source: str) -> dict[int, list[tuple[int, int]]]:
    from tree_sitter import Language, Parser
    import tree_sitter_bash

    parser = Parser(Language(tree_sitter_bash.language()))
    tree = parser.parse(shell_tokens(source).encode())
    lines = source.splitlines()
    protected: dict[int, list[tuple[int, int]]] = {}
    literals = {
        "raw_string",
        "string_content",
        "comment",
        "heredoc_body",
        "expansion",
        "simple_expansion",
        "arithmetic_expansion",
    }
    pending = [tree.root_node]
    while pending:
        node = pending.pop()
        if node.type not in literals:
            pending.extend(node.named_children)
            continue
        for row in range(node.start_point.row, node.end_point.row + 1):
            if row >= len(lines):
                continue
            data = lines[row].encode()
            start = node.start_point.column if row == node.start_point.row else 0
            end = node.end_point.column if row == node.end_point.row else len(data)
            first = len(data[:start].decode(errors="ignore"))
            last = len(data[:end].decode(errors="ignore"))
            protected.setdefault(row, []).append((first, last))
    return protected


def _wrap_shell_command(line: str, protected: list[tuple[int, int]]) -> str:
    if len(line) <= 100:
        return line
    indentation = line[: len(line) - len(line.lstrip())] + "  "
    lines = []
    start = 0
    prefix = ""
    while len(prefix) + len(line) - start > 100:
        end = start + 98 - len(prefix)
        candidates = [
            index
            for index in range(start + 1, min(end + 1, len(line)))
            if line[index].isspace()
            and line[start:index].strip()
            and not any(first <= index < last for first, last in protected)
        ]
        if not candidates:
            break
        cut = max(candidates)
        lines.append(prefix + line[start:cut].rstrip() + " \\")
        start = cut + 1
        prefix = indentation
    lines.append(prefix + line[start:])
    return "\n".join(lines)


def wrap_shell(source: str) -> str:
    columns = _protected_shell_columns(source)
    return (
        "\n".join(
            _wrap_shell_command(line, columns.get(index, []))
            for index, line in enumerate(source.splitlines())
        )
        + "\n"
    )


def _plain_swift_atoms(text: str, pounds: str) -> list[str]:
    escape = re.escape("\\" + pounds)
    pattern = escape + r"(?:u\{[0-9a-fA-F]+\}|.)|."
    return re.findall(pattern, text, flags=re.DOTALL)


def _split_swift_content(atoms: list[str], indent: str, continuation: str) -> str:
    lines = []
    line: list[str] = []
    limit = 100 - len(indent) - len(continuation)
    for atom in atoms:
        if line and sum(map(len, line)) + len(atom) > limit:
            spaces = [index + 1 for index, value in enumerate(line) if value == " "]
            cut = spaces[-1] if spaces else len(line)
            lines.append(indent + "".join(line[:cut]) + continuation)
            line = line[cut:]
        line.append(atom)
    lines.append(indent + "".join(line))
    return "\n".join(lines)


def _wrap_multiline_swift_text(
    text: str, indent: str, continuation: str, offset: int, allowed_offsets: set[int]
) -> str:
    remainder = text
    pieces = []
    while len(remainder) > 100:
        limit = 100 - len(continuation)
        cuts = [cut for cut in range(len(indent) + 1, limit + 1) if offset + cut in allowed_offsets]
        if not cuts:
            break
        spaces = [cut for cut in cuts if remainder[cut - 1] == " "]
        cut = max(spaces or cuts)
        pieces.append(remainder[:cut] + continuation)
        remainder = indent + remainder[cut:]
        offset += cut - len(indent)
    pieces.append(remainder)
    return "\n".join(pieces)


def _wrap_multiline_swift(raw: str, atoms: list[str], indent: str, continuation: str) -> str:
    lines = raw.splitlines(keepends=True)
    changes = []
    position = len(lines[0])
    allowed_offsets = {0}
    current = 0
    for atom in atoms:
        current += len(atom)
        allowed_offsets.add(current)
    content_offset = raw.index('"""') + 3
    for line in lines[1:-1]:
        text = line.rstrip("\n")
        if len(text) > 100:
            offset = position - content_offset
            wrapped = _wrap_multiline_swift_text(
                text, indent, continuation, offset, allowed_offsets
            )
            changes.append((position, position + len(text), wrapped))
        position += len(line)
    for start, end, replacement in reversed(changes):
        raw = raw[:start] + replacement + raw[end:]
    return raw


def _format_swift_literal(data: bytes, literal: dict) -> str:
    start, end = literal["start"], literal["end"]
    raw = data[start:end].decode()
    pounds, quote = literal["pounds"], literal["quote"]
    prefix = data[:start].decode().rsplit("\n", 1)[-1]
    value = literal.get("value")
    base_indent = prefix[: len(prefix) - len(prefix.lstrip())]
    if quote == '"""' and value is not None and all(ord(char) >= 32 for char in value):
        compact = json.dumps(value, ensure_ascii=False)
        if len(base_indent) + len(compact) <= 100:
            return compact
    if all(len(line) <= 100 for line in raw.splitlines()[1:]):
        if len(raw.splitlines()) > 1 or len(base_indent) + len(raw) <= 100:
            return raw
    if quote == '"""':
        closing = raw.rsplit("\n", 1)[-1]
        indent = closing[: len(closing) - len(closing.lstrip())]
    else:
        indent = base_indent + "    "
    continuation = "\\" + pounds
    expression_ranges = [
        (part["start"], part["end"]) for part in literal["parts"] if part["isExpression"]
    ]
    atoms = []
    content_start = start + len(pounds) + len(quote)
    content_end = end - len(pounds) - len(quote)
    position = content_start
    for first, last in expression_ranges:
        atoms.extend(_plain_swift_atoms(data[position:first].decode(), pounds))
        atoms.append(data[first:last].decode())
        position = last
    atoms.extend(_plain_swift_atoms(data[position:content_end].decode(), pounds))
    if quote == '"""':
        return _wrap_multiline_swift(raw, atoms, indent, continuation)
    body = _split_swift_content(atoms, indent, continuation)
    return pounds + '"""\n' + body + "\n" + indent + '"""' + pounds


def wrap_swift_literals(source: str, facts: dict) -> str:
    data = source.encode()
    changes = []
    for literal in facts["styleLiterals"]:
        rendered = _format_swift_literal(data, literal)
        current = data[literal["start"] : literal["end"]].decode()
        if rendered != current:
            changes.append((literal["start"], literal["end"], rendered.encode()))
    changes = [
        change
        for change in changes
        if not any(change[0] < other[0] and other[1] < change[1] for other in changes)
    ]
    for start, end, replacement in sorted(changes, reverse=True):
        data = data[:start] + replacement + data[end:]
    return data.decode()


def format_python(source: str, name: str) -> str:
    original = source
    source = wrap_literals(source)
    result = subprocess.run(
        [
            "ruff",
            "format",
            "--isolated",
            "--no-cache",
            "--line-length",
            "100",
            "--stdin-filename",
            name + ".py",
            "-",
        ],
        input=source,
        text=True,
        capture_output=True,
        check=True,
    ).stdout
    if ast.dump(ast.parse(original)) != ast.dump(ast.parse(result)):
        raise ValueError(f"{name}: 格式化改变了 Python 语法树")
    return result


def format_shell(source: str, name: str) -> str:
    changes = []

    def collect(body, start, end, inline):
        formatted = format_python(body, name)
        if inline:
            formatted = shlex.quote(formatted.rstrip("\n"))
        changes.append((start, end, formatted))

    visit_python_shell(source, name, collect)
    for start, end, body in reversed(changes):
        source = source[:start] + body + source[end:]
    return wrap_shell(source)


def format_swift(paths: list[str]) -> None:
    if not paths:
        return
    tool = subprocess.check_output(["xcrun", "--find", "swift-format"], text=True).strip()
    subprocess.run(
        [tool, "format", "--configuration", str(ROOT / ".swift-format"), "-i", *paths],
        cwd=ROOT,
        check=True,
    )
    from swift_source_index import swift_syntax_index_sources

    sources = {name: (ROOT / name).read_text() for name in paths}
    facts = swift_syntax_index_sources(sources)
    changed = {
        name: wrapped
        for name, source in sources.items()
        if (wrapped := wrap_swift_literals(source, facts[name])) != source
    }
    verified = swift_syntax_index_sources(changed) if changed else {}
    for name, source in changed.items():
        before = [literal.get("value") for literal in facts[name]["styleLiterals"]]
        after = [literal.get("value") for literal in verified[name]["styleLiterals"]]
        if before != after or verified[name]["hasParseErrors"]:
            raise ValueError(f"{name}: 字符串排版改变了字面值或语法")
        (ROOT / name).write_text(source)


def format_js(paths: list[str]) -> None:
    if not paths:
        return
    subprocess.run(
        ["prettier", "--write", "--print-width", "100", *paths],
        cwd=ROOT,
        check=True,
        stdout=subprocess.DEVNULL,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="*")
    args = parser.parse_args()
    names = args.paths or sorted(repository_input_names(ROOT))
    groups = {suffix: [] for suffix in (".swift", ".py", ".sh", ".js")}
    for name in names:
        if (suffix := Path(name).suffix) in groups:
            groups[suffix].append(name)
    format_swift(groups[".swift"])
    format_js(groups[".js"])
    for suffix in (".py", ".sh"):
        formatter = format_python if suffix == ".py" else format_shell
        for name in groups[suffix]:
            path = ROOT / name
            source = path.read_text()
            formatted = formatter(source, name)
            if source != formatted:
                path.write_text(formatted)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.returncode)
