"""Validate repository Markdown links and BIT101 marketing/build version rules."""

from __future__ import annotations

import argparse
from datetime import datetime
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import posixpath
import re
import subprocess
import sys
import time
import unicodedata
from urllib.parse import unquote, urlencode, urlsplit
import urllib.request

from code_style import index_files

ROOT = Path(__file__).resolve().parents[2]
PROJECT_PATH = ROOT / "BIT101-iOS.xcodeproj/project.pbxproj"
APP_STORE_LOOKUP_URL = "https://itunes.apple.com/lookup?id=6761147125&country=cn"
SEMVER_PATTERN = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")


def markdown_prose(source: str) -> str:
    lines, fence = [], None
    for line in re.sub(r"<!--.*?-->", "", source, flags=re.DOTALL).splitlines():
        match = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
        if match:
            marker = match[1]
            if fence is None:
                fence = marker
            elif marker[0] == fence[0] and len(marker) >= len(fence):
                fence = None
            lines.append("")
        else:
            lines.append(line if fence is None else "")
    return "\n".join(lines)


def markdown_link_prose(source: str) -> str:
    return re.sub(
        r"(?<!`)(`+)(?!`)(.*?)(?<!`)\1(?!`)",
        lambda match: " " * len(match[0]),
        markdown_prose(source),
        flags=re.DOTALL,
    )


def heading_anchors(source: str) -> set[str]:
    anchors, counts = set(), {}
    lines = markdown_prose(source).splitlines()
    for index, line in enumerate(lines):
        atx = re.match(r"^ {0,3}#{1,6}\s+(.+?)(?:\s+#+\s*)?$", line)
        setext = index + 1 < len(lines) and re.fullmatch(r" {0,3}(?:=+|-+)\s*", lines[index + 1])
        if not atx and not (setext and line.strip()):
            continue
        label = atx[1] if atx else line.strip()
        label = re.sub(r"\[([^]]+)\]\([^)]*\)", r"\1", label)
        label = re.sub(r"(?<![\w\\])(_{1,3})(?=\S)(.+?)(?<=\S)(?<!\\)\1(?!\w)", r"\2", label)
        label = re.sub(r"<[^>]+>|[`*~]", "", label).lower()
        slug = "".join(
            char
            for char in label
            if unicodedata.category(char)[0] in {"L", "N", "M"} or char in " _-"
        ).replace(" ", "-")
        duplicate = counts.get(slug, 0)
        counts[slug] = duplicate + 1
        anchors.add(slug + (f"-{duplicate}" if duplicate else ""))
    anchors.update(
        re.findall(r'<(?:a|[^>]+)\s[^>]*(?:id|name)=["\']([^"\']+)', markdown_link_prose(source))
    )
    return anchors


def parse_inline_target(source: str, end: int) -> tuple[int, str | None]:
    depth, close, quote, angle = 1, end + 1, None, False
    while close < len(source) and depth:
        if source[close] == "\\":
            close += 2
            continue
        if quote:
            if source[close] == quote:
                quote = None
        elif angle:
            if source[close] == ">":
                angle = False
        elif source[close] in ('"', "'") and depth == 1 and source[close - 1].isspace():
            quote = source[close]
        elif source[close] == "<" and not source[end + 1 : close].strip():
            angle = True
        elif source[close] == "(":
            depth += 1
        elif source[close] == ")":
            depth -= 1
        close += 1
    if depth:
        return end, None
    return close, source[end + 1 : close - 1]


def link_targets(source: str) -> tuple[list[str], list[str]]:
    source = markdown_link_prose(source)
    definitions = {}

    def reference(value: str) -> str:
        return " ".join(value.split()).casefold()

    def destination(value: str) -> str:
        value = value.lstrip()
        if value.startswith("<"):
            return value[1 : value.index(">")] if ">" in value else value
        return re.split(r"\s", value, maxsplit=1)[0]

    definition_pattern = r"^ {0,3}\[([^]\n]+)\]:\s*(.+)$"
    for match in re.finditer(definition_pattern, source, re.MULTILINE):
        definitions.setdefault(reference(match[1]), destination(match[2]))
    source = re.sub(definition_pattern, "", source, flags=re.MULTILINE)
    targets, errors = [], []
    cursor = 0
    while cursor < len(source):
        start = source.find("[", cursor)
        if start < 0:
            break
        if start > 0 and source[start - 1] == "\\":
            cursor = start + 1
            continue
        depth, end = 1, start + 1
        while end < len(source) and depth:
            if source[end] == "\\":
                end += 2
                continue
            if source[end] == "[":
                depth += 1
            elif source[end] == "]":
                depth -= 1
            end += 1
        if depth:
            break
        label = source[start + 1 : end - 1]
        cursor = end
        if source[end : end + 1] == "(":
            close, raw_target = parse_inline_target(source, end)
            if raw_target is None:
                continue
            targets.append(destination(raw_target))
            cursor = close
        elif source[end : end + 1] == "[":
            close = source.find("]", end + 1)
            if close < 0:
                continue
            key = reference(source[end + 1 : close] or label)
            if key in definitions:
                targets.append(definitions[key])
            else:
                errors.append(f"引用式链接需要定义：{key}")
            cursor = close + 1
        elif reference(label) in definitions:
            targets.append(definitions[reference(label)])
    return targets, errors


def document_findings(name: str, documents: dict[str, str], filenames: set[str]) -> list[str]:
    targets, errors = link_targets(documents[name])
    directories = {
        str(parent) for filename in filenames for parent in PurePosixPath(filename).parents
    }
    for target in targets:
        parsed = urlsplit(target)
        if parsed.scheme or parsed.netloc:
            continue
        destination = (
            posixpath.normpath(posixpath.join(posixpath.dirname(name), unquote(parsed.path)))
            if parsed.path
            else name
        )
        if destination not in filenames | directories:
            errors.append(f"文档链接需要有效文件或目录：{target}")
            continue
        document = (
            posixpath.normpath(posixpath.join(destination, "README.md"))
            if destination in directories
            else destination
        )
        if (
            parsed.fragment
            and document in documents
            and unquote(parsed.fragment) not in heading_anchors(documents[document])
        ):
            errors.append(f"文档链接需要有效标题锚点：{target}")
    return [f"{name}: {error}" for error in errors]


def doc_findings(
    staged: bool = False, *, changed_only: bool = False, root: Path = ROOT
) -> list[str]:
    if staged and changed_only:
        changed = set(
            filter(
                None,
                subprocess.check_output(
                    ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMRD"],
                    cwd=root,
                )
                .decode()
                .split("\0"),
            )
        )
        path_mutations = set(
            filter(
                None,
                subprocess.check_output(
                    ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=ADR"],
                    cwd=root,
                )
                .decode()
                .split("\0"),
            )
        )
        if not path_mutations and not any(name.endswith(".md") for name in changed):
            return []
    contents = index_files(root, include=lambda name: name.endswith(".md")) if staged else None
    if contents is None:
        names = subprocess.check_output(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            cwd=root,
            text=True,
        ).split("\0")
        contents = {
            name: (root / name).read_bytes() if name.endswith(".md") else b""
            for name in names
            if name and (root / name).is_file()
        }
    documents = {
        name: data.decode()
        for name, data in contents.items()
        if name.endswith(".md") and "Fixtures" not in Path(name).parts
    }
    return [
        error
        for name in sorted(documents)
        for error in document_findings(name, documents, set(contents))
    ]


def extract_versions(project_text: str) -> tuple[str, int]:
    marketing_values = re.findall(r"MARKETING_VERSION\s*=\s*([^;\s]+)\s*;", project_text)
    build_values = re.findall(r"CURRENT_PROJECT_VERSION\s*=\s*([^;\s]+)\s*;", project_text)

    if not marketing_values or not build_values:
        raise ValueError("工程中缺少 MARKETING_VERSION 或 CURRENT_PROJECT_VERSION")
    if len(set(marketing_values)) != 1:
        raise ValueError(f"各 Target/Configuration 的版本号不一致：{sorted(set(marketing_values))}")
    if len(set(build_values)) != 1:
        raise ValueError(f"各 Target/Configuration 的 Build 不一致：{sorted(set(build_values))}")

    marketing_version = marketing_values[0]
    build_text = build_values[0]
    if not SEMVER_PATTERN.fullmatch(marketing_version):
        raise ValueError(f"版本号必须为三段数字，例如 1.7.1；当前为 {marketing_version}")
    if not build_text.isdigit() or int(build_text) <= 0:
        raise ValueError(f"Build 必须为正整数；当前为 {build_text}")

    return marketing_version, int(build_text)


def version_tuple(value: str) -> tuple[int, int, int]:
    if not SEMVER_PATTERN.fullmatch(value):
        raise ValueError(f"无法比较非三段数字版本号：{value}")
    return tuple(int(component) for component in value.split("."))  # type: ignore[return-value]


def validate_release_tag(tag: str, version: str) -> None:
    if tag != "v" + version:
        raise ValueError(f"发布标签 {tag} 需要对应工程版本 v{version}")


def validate_plists(root: Path = ROOT) -> None:
    plist_paths = [
        root / "AppInfo.plist",
        root / "BIT101Watch/Info.plist",
        root / "BIT101ScheduleWidgets/Info.plist",
        root / "BIT101WatchWidgets/Info.plist",
    ]
    for path in plist_paths:
        with path.open("rb") as file:
            plist = plistlib.load(file)
        if plist.get("CFBundleShortVersionString") != "$(MARKETING_VERSION)":
            raise ValueError(f"{path.relative_to(root)} 未引用 $(MARKETING_VERSION)")
        if plist.get("CFBundleVersion") != "$(CURRENT_PROJECT_VERSION)":
            raise ValueError(f"{path.relative_to(root)} 未引用 $(CURRENT_PROJECT_VERSION)")
        if path.name == "AppInfo.plist" and (
            plist.get("UIRequiresFullScreen", False) is not False
            or set(plist.get("UISupportedInterfaceOrientations~ipad", []))
            != {
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationPortraitUpsideDown",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            }
        ):
            raise ValueError("iPad 配置需要支持旋转与系统窗口尺寸调整")


def project_text_at_git_ref(ref: str, root: Path = ROOT) -> str:
    result = subprocess.run(
        ["git", "show", f"{ref}:BIT101-iOS.xcodeproj/project.pbxproj"],
        cwd=root,
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout


def validate_not_older_than_ref(ref: str, version: str, build: int, root: Path = ROOT) -> None:
    old_version, old_build = extract_versions(project_text_at_git_ref(ref, root=root))
    if version_tuple(version) < version_tuple(old_version):
        raise ValueError(f"版本号从 {old_version} 倒退为 {version}")
    if build < old_build:
        raise ValueError(f"Build 从 {old_build} 倒退为 {build}")
    if version != old_version and build <= old_build:
        raise ValueError(f"版本号变化后，Build 须高于原构建号 {old_build}")


def app_store_version() -> str:
    request = urllib.request.Request(
        APP_STORE_LOOKUP_URL + "&" + urlencode({"requestTime": int(time.time())}),
        headers={
            "Accept": "application/json",
            "User-Agent": "BIT101-Version-CI/1.0",
            "Cache-Control": "no-cache",
        },
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        origin = urlsplit(response.geturl())
        if (
            response.status != 200
            or origin.scheme != "https"
            or origin.hostname != "itunes.apple.com"
            or origin.port not in (None, 443)
            or origin.username
            or origin.password
            or origin.path != "/lookup"
        ):
            raise ValueError("Apple Lookup API 响应需要来自原查询端点")
        payload = json.load(response)
    results = payload.get("results") if isinstance(payload, dict) else None
    count = payload.get("resultCount") if isinstance(payload, dict) else None
    if (
        type(count) is not int
        or count <= 0
        or not isinstance(results, list)
        or count != len(results)
        or not isinstance(results[0], dict)
    ):
        raise ValueError("Apple Lookup API 的记录数量需要匹配有效结果")
    result = results[0]
    if (
        result.get("bundleId") != "BIT101-dev.BIT101-iOS"
        or type(result.get("trackId")) is not int
        or result["trackId"] != 6761147125
        or not isinstance(result.get("version"), str)
    ):
        raise ValueError("Apple Lookup API 需要返回 BIT101 的应用身份与版本")
    version_tuple(result["version"])
    if not isinstance(result.get("trackViewUrl"), str):
        raise ValueError("Apple Lookup API 需要有效的商店链接")
    url = urlsplit(result["trackViewUrl"])
    if (
        url.scheme != "https"
        or url.hostname != "apps.apple.com"
        or url.port not in (None, 443)
        or url.username
        or url.password
        or "id6761147125" not in url.path.split("/")
    ):
        raise ValueError("Apple Lookup API 的商店链接需要匹配 BIT101")
    date = result.get("currentVersionReleaseDate")
    if not isinstance(date, str) or "T" not in date or datetime.fromisoformat(date).tzinfo is None:
        raise ValueError("Apple Lookup API 需要有效的发布时刻")
    return result["version"]


def check_versions(
    *,
    compare_git_ref: str = "",
    release_tag: str = "",
    check_app_store: bool = False,
    quiet: bool = False,
) -> list[str]:
    try:
        version, build = extract_versions(PROJECT_PATH.read_text(encoding="utf-8"))
        validate_plists()
        if release_tag:
            validate_release_tag(release_tag, version)
        if compare_git_ref:
            validate_not_older_than_ref(compare_git_ref, version, build)
        if check_app_store:
            live_version = app_store_version()
            if version_tuple(version) <= version_tuple(live_version):
                raise ValueError(
                    f"发布检查失败：本地 {version} 必须高于 App Store 当前版本 {live_version}"
                )
            if not quiet:
                print(f"App Store 发布检查通过：{live_version} -> {version}")
        if not quiet:
            print(f"版本检查通过：{version} ({build})")
        return []
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        return [f"版本检查失败：{error}"]


def version_main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--compare-git-ref", default="", help="拒绝相对指定 Git ref 的版本或 Build 倒退"
    )
    parser.add_argument(
        "--release-tag",
        default=os.environ.get("GITHUB_REF", "").removeprefix("refs/tags/")
        if os.environ.get("GITHUB_REF", "").startswith("refs/tags/")
        else "",
        help="发布标签与工程版本对应",
    )
    parser.add_argument(
        "--check-app-store",
        action="store_true",
        help="发布前确认本地公开版本高于 App Store 当前版本",
    )
    args = parser.parse_args(argv)
    errors = check_versions(
        compare_git_ref=args.compare_git_ref,
        release_tag=args.release_tag,
        check_app_store=args.check_app_store,
    )
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    return 0
