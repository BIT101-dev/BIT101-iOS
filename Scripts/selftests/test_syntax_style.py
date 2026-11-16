"In-memory unit tests for Swift syntax masking, code style, script syntax, and doc/version rules."

from __future__ import annotations

from io import StringIO
import json
import time
from unittest.mock import patch
import urllib.parse
import urllib.request

from code_style import (
    banned_word_findings,
    check_depth,
    check_function_lines,
    check_name,
    emoji_findings,
    length_findings,
    line_findings,
    python_findings,
    swift_file_type_findings,
)
from docs_versions import (
    APP_STORE_LOOKUP_URL,
    app_store_version,
    document_findings,
    extract_versions,
    heading_anchors,
    link_targets,
    validate_release_tag,
)
from script_syntax import banned_digest_findings, import_cycles, missing_imports, shell_interpreter
from swift_source_index import swift_code, swift_syntax_index_sources
from swift_type_index import SwiftTypeIndex


def _test_swift_masking_and_types() -> None:
    sample = (
        'let ratio = total / count // comment with "quote"\n'
        "/* outer /* nested */ still comment */\n"
        'let label = "hello / world"\n'
    )
    masked = swift_code(sample)
    assert len(masked.encode("utf-8")) == len(sample.encode("utf-8"))
    assert "ratio = total / count" in masked
    assert "quote" not in masked
    assert "nested" not in masked
    assert "hello" not in masked

    regex_src = "let pattern = #/foo+/#\nlet value = 10 / 2\n"
    regex_masked = swift_code(regex_src)
    assert "foo" not in regex_masked
    assert "10 / 2" in regex_masked

    indexed = swift_syntax_index_sources(
        {
            "Modules/Demo/Sources/DemoService.swift": (
                "protocol BaseServicing {}\n"
                "typealias AliasServicing = BaseServicing\n"
                "struct DemoService: AliasServicing {\n"
                "    func fetchItems() {}\n"
                "}\n"
            )
        },
        resolve_tests=False,
    )
    types = SwiftTypeIndex(indexed)
    conformances = types.conformances("Modules/Demo/Sources/DemoService.swift")
    assert ("DemoService",) in conformances
    assert "AliasServicing" in conformances[("DemoService",)]
    assert types.resolve("Modules/Demo/Sources/DemoService.swift", "AliasServicing", []) == (
        "Demo",
        ("BaseServicing",),
    )


def _test_code_style_rules() -> None:
    assert length_findings({"ok.swift": "x\n" * 1000}) == []
    assert length_findings({"long.swift": "x\n" * 1001})
    assert line_findings("a.py", "x" * 100) == []
    assert line_findings("a.py", "x" * 101)
    assert check_name("a.py", 1, "a" * 42) == []
    assert check_name("a.py", 1, "a" * 43)
    assert check_depth("a.py", 1, 4) == []
    assert check_depth("a.py", 1, 5)
    assert check_function_lines("a.py", 1, 200) == []
    assert check_function_lines("a.py", 1, 201)
    assert emoji_findings("a.md", "plain text") == []
    assert emoji_findings("a.md", "icon \U0001f680")
    assert banned_word_findings("AGENTS.md", "test") == []
    assert banned_word_findings("Demo.swift", "struct UIApplicationDelegate {}\n") == []
    assert banned_word_findings("Demo.swift", 'let path = "/' + "ga" + 'te/cas-success"\n') == []
    assert banned_word_findings("Demo.swift", "struct Network" + "Sm" + "oke {}\n")
    assert banned_word_findings("Demo" + "Con" + "tract.swift", "let x = 1\n")

    nested_py = (
        "def sample(items):\n"
        "    if items:\n"
        "        for a in items:\n"
        "            if a:\n"
        "                for b in a:\n"
        "                    if b:\n"
        "                        return b\n"
    )
    assert python_findings("sample.py", nested_py)

    mismatch = swift_syntax_index_sources(
        {"Modules/Demo/Sources/WrongName.swift": "struct ExpectedOwner {}\n"},
        resolve_tests=False,
    )
    assert swift_file_type_findings(mismatch) == []
    cross_mismatch = swift_syntax_index_sources(
        {
            "Modules/Demo/Sources/TargetModel.swift": "struct OtherModel {}\n",
            "Modules/Demo/Sources/OwnerFile.swift": "struct TargetModel {}\n",
        },
        resolve_tests=False,
    )
    assert swift_file_type_findings(cross_mismatch)


def _test_script_syntax_rules() -> None:
    assert shell_interpreter("#!/bin/zsh\necho ok\n") == "/bin/zsh"
    for mod in ("hashlib", "hmac", "zlib"):
        assert banned_digest_findings(f"import {mod}\n", "Scripts/sample.py")
        assert banned_digest_findings(f"from {mod} import *\n", "Scripts/sample.py")
    assert banned_digest_findings("import json\n", "Scripts/sample.py") == []

    assert missing_imports({"entry": "from nonexistent_mod import item"})
    assert not missing_imports(
        {("entry"): ("import json\nfrom helper import val"), ("helper"): ("val = 1")}
    )
    assert import_cycles({"a": "import b", "b": "import a"}) == [("a", "b")]
    assert import_cycles({"a": "import b", "b": "import json"}) == []


def _test_docs_and_versions() -> None:
    docs = {
        ("README.md"): (
            "# Title\n## Section\n## Section\n[ok](docs/Guide.md#setup) [dup](#section-1)\n"
        ),
        "docs/Guide.md": "# Setup\n`[ignored](missing.md)`\n",
    }
    assert document_findings("README.md", docs, set(docs)) == []
    assert document_findings("docs/Guide.md", docs, set(docs)) == []
    assert "guide-code" in heading_anchors("# Guide `code`")
    assert link_targets("[nested [x]](path(1).md)")[0] == ["path(1).md"]
    assert document_findings("README.md", {"README.md": "[broken](missing.md)"}, {"README.md"})

    project_sample = "MARKETING_VERSION = 1.8.0;\nCURRENT_PROJECT_VERSION = 42;\n"
    assert extract_versions(project_sample) == ("1.8.0", 42)
    validate_release_tag("v1.8.0", "1.8.0")
    for invalid_tag in ("v1.8", "v2.0.0", "1.8.0"):
        try:
            validate_release_tag(invalid_tag, "1.8.0")
        except ValueError:
            pass
        else:
            raise AssertionError(f"unexpectedly accepted tag {invalid_tag}")

    valid_store = {
        "resultCount": 1,
        "results": [
            {
                "version": "1.7.9",
                "bundleId": "BIT101-dev.BIT101-iOS",
                "trackId": 6761147125,
                "trackViewUrl": "https://apps.apple.com/cn/app/bit101/id6761147125",
                "currentVersionReleaseDate": "2026-01-01T00:00:00Z",
            }
        ],
    }

    def fake_response(payload, url=APP_STORE_LOOKUP_URL, status=200):
        stream = StringIO(json.dumps(payload))
        stream.geturl = lambda: url
        stream.status = status
        return stream

    with (
        patch.object(time, "time", return_value=123),
        patch.object(urllib.request, "urlopen", return_value=fake_response(valid_store)) as opener,
    ):
        assert app_store_version() == "1.7.9"
        req = opener.call_args.args[0]
        parsed_q = urllib.parse.parse_qs(urllib.parse.urlsplit(req.full_url).query)
        assert parsed_q["requestTime"] == ["123"]


def run_tests() -> None:
    _test_swift_masking_and_types()
    _test_code_style_rules()
    _test_script_syntax_rules()
    _test_docs_and_versions()
