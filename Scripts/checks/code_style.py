"""Check file lengths, physical lines, identifier naming, and syntax nesting."""

from __future__ import annotations

import ast
from pathlib import Path
import re
import subprocess

import regex

ROOT = Path(__file__).resolve().parents[2]
LIMIT = 1000
LINE_LIMIT = 100
NAME_LIMIT = 42
DEPTH_LIMIT = 4
FUNCTION_LINE_LIMIT = 200
EMOJI = regex.compile(r"\p{Extended_Pictographic}|\p{Emoji_Presentation}|[#*0-9]\ufe0f?\u20e3")


def _load_banned_words() -> tuple[list[str], frozenset[str]]:
    agents = ROOT / "AGENTS.md"
    zh = "口径 回归 合同 语义 夹具 边界 治理 落盘 根因 门禁 基线 冒烟 探针 预算 组装 归集 收口 台账 政策".split()
    en = {
        "smoke",
        "smokes",
        "contract",
        "contracts",
        "probe",
        "probes",
        "fixture",
        "fixtures",
        "semantic",
        "semantics",
        "regression",
        "regressions",
        "governance",
        "governances",
        "caliber",
        "calibers",
        "gate",
        "gates",
        "gated",
        "boundary",
        "boundaries",
        "baseline",
        "baselines",
        "policy",
        "policies",
        "ledger",
        "ledgers",
    }
    if agents.is_file():
        match = re.search(r"##\s*(?:严格)?禁止词表\s+([^\n#]+)", agents.read_text(encoding="utf-8"))
        if match:
            for part in re.split(r"[；;、\s]+", match.group(1)):
                token = part.strip()
                if not token:
                    continue
                if token.isascii() and token.isalpha():
                    en.add(token.lower())
                else:
                    zh.append(token)
    return list(dict.fromkeys(zh)), frozenset(en)


BANNED_WORDS, BANNED_ENGLISH_SUBWORDS = _load_banned_words()
BANNED_EXEMPT = {
    "AGENTS.md",
    "Scripts/checks/code_style.py",
    "Cloudflare/PrivacyPolicy/index.html",
    "Cloudflare/EmergencyUpdateWorker/package-lock.json",
}
_SUBWORD_PATTERN = re.compile(r"[A-Z]+(?=[A-Z][a-z]|\b)|[A-Z]?[a-z]+")
_EXTERNAL_API_ALLOWLIST = re.compile(
    r"|".join(
        (
            r"/gate/cas-success",
            r"multipart/form-data;\s*boundary=",
            r"Content-Security-Policy",
            r"\.\./PrivacyPolicy",
            r"Cloudflare/PrivacyPolicy",
            r"--project-name\s+privacy-policy",
            r"`privacy-policy`",
            r"\bfirstTextBaseline\b",
            r"\blastTextBaseline\b",
            r"\bWKNavigationActionPolicy\b",
            r"\bWKNavigationResponsePolicy\b",
            r"\bdecidePolicyFor\b",
            r"\bbufferingPolicy\b",
            r"\bdismissalPolicy\b",
            r"\bstoragePolicy\b",
            r"\bURLCache\.StoragePolicy\b",
            r"\brequestCachePolicy\b",
            r"\bcacheStoragePolicy\b",
            r"\buseProtocolCachePolicy\b",
            r"\bhttpCookieAcceptPolicy\b",
            r"\bcachePolicy\b",
            r"\bpolicy\s*:\s*(?:\.after|\.atEnd|\w+\s*==\s*nil\s*\?\s*\.after)",
        )
    )
)
CODE_SUFFIXES = {".swift", ".py", ".sh", ".js"}
UPPER_CAMEL = re.compile(r"^_?[A-Z][A-Za-z0-9_]*$")
LOWER_CAMEL = re.compile(r"^_?[a-z][A-Za-z0-9_]*$")
LEGACY_OBSERVATION_TOKENS = (
    "ObservableObject",
    "Published",
    "StateObject",
    "ObservedObject",
    "EnvironmentObject",
    "environmentObject",
)


def is_code(name: str) -> bool:
    path = Path(name)
    return path.suffix in CODE_SUFFIXES or path.parts[0] == ".githooks"


def issue(name: str, line: int, message: str) -> str:
    return f"{name}:{line}: {message}"


def size_repair_target(limit: int) -> int:
    return limit * 4 // 5


def length_findings(contents: dict[str, str]) -> list[str]:
    return [
        f"{name}: {len(source.splitlines())} 行，文件上限为 {LIMIT} 行，"
        f"请拆分或缩减至 {size_repair_target(LIMIT)} 行以内"
        for name, source in contents.items()
        if len(source.splitlines()) > LIMIT
    ]


def check_name(name: str, line: int, value: str) -> list[str]:
    if len(value) <= NAME_LIMIT:
        return []
    return [
        issue(
            name,
            line,
            f"函数名 {value} 为 {len(value)} 字符，上限为 {NAME_LIMIT}，"
            f"请缩短至 {size_repair_target(NAME_LIMIT)} 字符以内",
        )
    ]


def check_depth(name: str, line: int, depth: int) -> list[str]:
    if depth <= DEPTH_LIMIT:
        return []
    return [issue(name, line, f"嵌套 {depth} 层，上限为 {DEPTH_LIMIT}")]


def check_function_lines(name: str, line: int, count: int) -> list[str]:
    if count <= FUNCTION_LINE_LIMIT:
        return []
    return [
        issue(
            name,
            line,
            f"函数体共 {count} 行，上限为 {FUNCTION_LINE_LIMIT}，"
            f"请拆分或缩减至 {size_repair_target(FUNCTION_LINE_LIMIT)} 行以内",
        )
    ]


def swift_function_lines(name: str, source: str, facts: dict) -> list[str]:
    data = source.encode()
    spans = {
        (
            (item.get("bodyStart") or item["start"])
            if key in {"functionRanges", "initializers"}
            else item["start"],
            item["end"],
        )
        for key in (
            "functionRanges",
            "initializers",
            "accessorRanges",
            "callableRanges",
            "inlineClosureRanges",
        )
        for item in facts.get(key, [])
        if key != "initializers" or item.get("isExplicitInitializer")
    }
    return [
        finding
        for start, end in sorted(spans)
        for finding in check_function_lines(
            name, data[:start].count(b"\n") + 1, data[start:end].count(b"\n") + 1
        )
    ]


def line_findings(name: str, source: str) -> list[str]:
    return [
        issue(
            name,
            line,
            f"行长 {len(text)} 字符，上限为 {LINE_LIMIT}，"
            f"请换行或缩减至 {size_repair_target(LINE_LIMIT)} 字符以内",
        )
        for line, text in enumerate(source.splitlines(), 1)
        if len(text) > LINE_LIMIT
    ]


def emoji_findings(name: str, source: str) -> list[str]:
    return [
        issue(name, number, "包含 Emoji；请使用文字或 SF Symbol")
        for number, text in enumerate(source.splitlines(), 1)
        if EMOJI.search(text)
    ]


def _english_banned_hits(text: str) -> list[str]:
    masked = _EXTERNAL_API_ALLOWLIST.sub(" ", text)
    hits: list[str] = []
    for token in re.findall(r"[A-Za-z][A-Za-z0-9]*", masked):
        for subword in _SUBWORD_PATTERN.findall(token):
            lower = subword.lower()
            if lower in BANNED_ENGLISH_SUBWORDS and lower not in hits:
                hits.append(lower)
    return hits


def banned_word_findings(name: str, source: str) -> list[str]:
    if name in BANNED_EXEMPT:
        return []
    findings = [issue(name, 1, f"路径包含禁用词 {word}") for word in _english_banned_hits(name)]
    for number, text in enumerate(source.splitlines(), 1):
        for word in BANNED_WORDS:
            if word in text:
                findings.append(issue(name, number, f"包含禁用词 {word}"))
        for word in _english_banned_hits(text):
            findings.append(issue(name, number, f"包含禁用词 {word}"))
    return findings


def python_findings(name: str, source: str, base_line: int = 0) -> list[str]:
    findings = []
    branches = (
        ast.If,
        ast.For,
        ast.AsyncFor,
        ast.While,
        ast.With,
        ast.AsyncWith,
        ast.Try,
        ast.TryStar,
        ast.Match,
        ast.Lambda,
        ast.IfExp,
    )
    roots = (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)

    def visit(node, depth):
        if isinstance(node, roots):
            depth = 0
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                findings.extend(check_name(name, node.lineno + base_line, node.name))
                findings.extend(
                    check_function_lines(
                        name, node.lineno + base_line, node.end_lineno - node.lineno + 1
                    )
                )
        elif isinstance(node, branches):
            depth += 1
            findings.extend(check_depth(name, node.lineno + base_line, depth))
        elif isinstance(node, (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)):
            depth += sum(1 + len(item.ifs) for item in node.generators)
            findings.extend(check_depth(name, node.lineno + base_line, depth))
        for field, value in ast.iter_fields(node):
            children = value if isinstance(value, list) else [value]
            for child in children:
                if isinstance(child, ast.AST):
                    is_elif = (
                        isinstance(node, ast.If)
                        and field == "orelse"
                        and len(children) == 1
                        and isinstance(child, ast.If)
                    )
                    visit(child, depth - int(is_elif))

    visit(ast.parse(source), 0)
    return findings


def swift_findings(name: str, source: str, facts: dict) -> list[str]:
    findings = swift_function_lines(name, source, facts)
    data = source.encode()
    identifiers = set(facts.get("identifiers", []))
    for token in LEGACY_OBSERVATION_TOKENS:
        if token in identifiers:
            findings.append(
                issue(
                    name, 1, f"包含旧版响应式标识 {token}；请统一使用 @Observable 与 @Environment"
                )
            )
    for declaration in facts.get("declarations", []):
        if declaration["kind"] == "extension":
            continue
        value = declaration["name"].strip("`")
        findings.extend(check_name(name, 1, value))
        if not UPPER_CAMEL.match(value):
            findings.append(issue(name, 1, f"类型名 {value} 需使用 UpperCamelCase"))
    for function in facts.get("functionRanges", []):
        value = function["name"].strip("`")
        line = data[: function["start"]].count(b"\n") + 1
        findings.extend(check_name(name, line, value))
        if (
            value[:1].isalpha()
            and not value.startswith(("init", "subscript"))
            and not LOWER_CAMEL.match(value)
        ):
            findings.append(issue(name, line, f"函数名 {value} 需使用 lowerCamelCase"))
    for variable in facts.get("typedVariables", []):
        value = variable["name"].lstrip("$").strip("`")
        if not value or value == "_":
            continue
        findings.extend(check_name(name, 1, value))
        if not LOWER_CAMEL.match(value):
            findings.append(issue(name, 1, f"属性或变量名 {value} 需使用 lowerCamelCase"))
    for level in facts["styleNesting"]:
        line = data[: level["start"]].count(b"\n") + 1
        findings.extend(check_depth(name, line, level["depth"]))
    return findings


def swift_file_type_findings(facts: dict[str, dict]) -> list[str]:
    declared_or_extended: dict[str, set[str]] = {}
    type_owners: dict[str, list[str]] = {}
    for name, file_facts in facts.items():
        top_names: set[str] = set()
        for item in file_facts.get("declarations", []):
            if item.get("scope"):
                continue
            base = item["name"].strip("`").split(".", 1)[0]
            top_names.add(base)
            if item["kind"] != "extension" and not item.get("isFilePrivate"):
                type_owners.setdefault(base, []).append(name)
        declared_or_extended[name] = top_names
    return [
        issue(name, 1, f"主类型 {stem} 定义在 {type_owners[stem][0]}；文件名需与主类型一致")
        for name, top_names in declared_or_extended.items()
        if (stem := Path(name).stem) != "Package" and stem not in top_names and stem in type_owners
    ]


def shell_tokens(source: str) -> str:
    """Keep Zsh parameter payloads opaque to the shell grammar."""
    result = list(source)
    position = 0
    while position < len(source) - 1:
        if source[position : position + 2] != "${":
            position += 1
            continue
        end = position + 2
        depth = 1
        while end < len(source) and depth:
            depth += (source[end] == "{") - (source[end] == "}")
            end += 1
        for index in range(position + 1, end):
            result[index] = "\n" if source[index] == "\n" else " "
        result[position] = "x"
        position = end
    patterns = r"<[0-9]*-[0-9]*>|(?<=\[)\([A-Za-z]+\)|(?<=\S)\([A-Za-z.]+\)(?=\s|$)"
    return re.sub(patterns, lambda match: "x" * len(match[0]), "".join(result))


def embedded_findings(name: str, source: str) -> list[str]:
    from python_shell import visit_python_shell

    findings = []

    def check(body, start, end, inline):
        offset = source[:start].count("\n")
        findings.extend(python_findings(name, body, offset))

    visit_python_shell(source, name, check)
    return findings


def tree_findings(name: str, source: str, language: str) -> list[str]:
    from tree_sitter import Language, Parser
    import tree_sitter_bash
    import tree_sitter_javascript

    grammar = tree_sitter_bash if language == "shell" else tree_sitter_javascript
    tokens = shell_tokens(source) if language == "shell" else source
    tree = Parser(Language(grammar.language())).parse(tokens.encode())
    roots = {
        "function_declaration",
        "generator_function_declaration",
        "function_definition",
        "method_definition",
    }
    closures = {"arrow_function", "function_expression", "generator_function"}
    branches = {
        "if_statement",
        "for_statement",
        "for_in_statement",
        "while_statement",
        "do_statement",
        "switch_statement",
        "try_statement",
        "with_statement",
        *closures,
        "case_statement",
        "c_style_for_statement",
        "subshell",
        "command_substitution",
        "ternary_expression",
    }
    findings = []

    def visit(node, depth):
        if node.type in roots | closures:
            findings.extend(
                check_function_lines(
                    name, node.start_point.row + 1, node.end_point.row - node.start_point.row + 1
                )
            )
        if node.type in roots:
            depth = 0
            field = node.child_by_field_name("name")
            if field is not None:
                value = field.text.decode()
                findings.extend(check_name(name, field.start_point.row + 1, value))
        elif node.type in branches:
            is_elif = (
                language == "javascript"
                and node.type == "if_statement"
                and node.parent.type == "else_clause"
            )
            depth += int(not is_elif)
            findings.extend(check_depth(name, node.start_point.row + 1, depth))
        if node.type in closures:
            field = node.child_by_field_name("name")
            if field is not None:
                findings.extend(check_name(name, field.start_point.row + 1, field.text.decode()))
        if node.type in {"variable_declarator", "pair", "assignment_expression"}:
            value = node.child_by_field_name("value") or node.child_by_field_name("right")
            field = (
                node.child_by_field_name("name")
                or node.child_by_field_name("key")
                or node.child_by_field_name("left")
            )
            if value is not None and value.type in closures and field is not None:
                if field.type == "member_expression":
                    field = field.child_by_field_name("property")
                if field is not None:
                    findings.extend(
                        check_name(name, field.start_point.row + 1, field.text.decode())
                    )
        for child in node.named_children:
            visit(child, depth)

    visit(tree.root_node, 0)
    if tree.root_node.has_error:
        findings.append(issue(name, 1, f"{language} 语法解析失败"))
    if language == "shell":
        findings.extend(embedded_findings(name, source))
    return findings


def style_findings(
    contents: dict[str, str],
    shared_syntax: dict[str, dict] | None = None,
    *,
    check_file_types: bool = True,
) -> list[str]:
    from swift_source_index import swift_syntax_index_sources

    sources = {name: text for name, text in contents.items() if is_code(name)}
    swift = {name: text for name, text in sources.items() if name.endswith(".swift")}
    if not swift:
        facts = {}
    elif shared_syntax is not None and all(
        str(ROOT / name) in shared_syntax and shared_syntax[str(ROOT / name)].get("source") == text
        for name, text in swift.items()
    ):
        facts = {name: shared_syntax[str(ROOT / name)] for name in swift}
    else:
        facts = swift_syntax_index_sources(swift, resolve_tests=False)
    findings = [
        finding
        for name, source in contents.items()
        for finding in emoji_findings(name, source) + banned_word_findings(name, source)
    ]
    if check_file_types and facts:
        findings.extend(swift_file_type_findings(facts))
    for name, source in sources.items():
        findings.extend(line_findings(name, source))
        suffix = Path(name).suffix
        if suffix == ".swift":
            findings.extend(swift_findings(name, source, facts[name]))
        elif suffix == ".py":
            findings.extend(python_findings(name, source))
        else:
            language = "javascript" if suffix == ".js" else "shell"
            findings.extend(tree_findings(name, source, language))
    return findings


def index_files(root: Path = ROOT, *, include=None) -> dict[str, bytes]:
    entries = subprocess.check_output(["git", "ls-files", "--stage", "-z"], cwd=root).split(b"\0")
    objects = []
    for entry in filter(None, entries):
        metadata, name = entry.split(b"\t", 1)
        _, object_id, stage = metadata.split()
        if stage != b"0":
            raise ValueError("暂存区需要完成合并冲突处理。")
        objects.append((name.decode(), object_id))
    if not objects:
        return {}
    contents = {name: b"" for name, _ in objects}
    with subprocess.Popen(
        ["git", "cat-file", "--batch"], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as process:
        for name, object_id in objects:
            if include is not None and not include(name):
                continue
            process.stdin.write(object_id + b"\n")
            process.stdin.flush()
            size = int(process.stdout.readline().split()[2])
            data = process.stdout.read(size)
            if len(data) != size or process.stdout.read(1) != b"\n":
                raise ValueError("Git 对象读取需要完整内容。")
            if include is None:
                try:
                    data.decode("utf-8")
                except UnicodeDecodeError:
                    continue
            contents[name] = data
        process.stdin.close()
        if process.wait():
            raise subprocess.CalledProcessError(process.returncode, process.args)
    return contents


def working_contents(root: Path = ROOT) -> dict[str, str]:
    from validation_inputs import repository_input_names

    paths = repository_input_names(root)
    contents = {}
    for name in sorted(set(paths) - {""}):
        path = root / name
        if not path.is_file():
            continue
        try:
            contents[name] = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
    return contents


def staged_style_findings(root: Path = ROOT) -> list[str]:
    from swift_source_index import swift_syntax_index_sources

    changed = sorted(
        filter(
            None,
            subprocess.check_output(
                ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR"], cwd=root
            )
            .decode()
            .split("\0"),
        )
    )
    deleted = set(
        filter(
            None,
            subprocess.check_output(
                ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=D"], cwd=root
            )
            .decode()
            .split("\0"),
        )
    )
    if not changed and not any(name.endswith(".swift") for name in deleted):
        return []
    changed_set = set(changed)
    raw_changed = index_files(root, include=changed_set.__contains__) if changed_set else {}
    contents = {}
    for name in changed:
        data = raw_changed.get(name, b"")
        try:
            contents[name] = data.decode("utf-8")
        except UnicodeDecodeError:
            continue
    findings = length_findings(contents) + style_findings(contents, check_file_types=False)
    if any(name.endswith(".swift") for name in changed_set | deleted):
        all_swift_raw = index_files(root, include=lambda name: name.endswith(".swift"))
        all_swift = {
            name: data.decode("utf-8")
            for name, data in all_swift_raw.items()
            if name.endswith(".swift") and data
        }
        if all_swift:
            findings.extend(
                swift_file_type_findings(swift_syntax_index_sources(all_swift, resolve_tests=False))
            )
    return findings
