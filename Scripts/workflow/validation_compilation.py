"""Evaluate Swift conditional compilation with the selected production toolchain."""

import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
from functools import cache
from validation_environment import environment_context
from validation_policy import workflow_conditions
from swift_source_index import swift_code as mask_literals_and_comments

ROOT = Path(__file__).resolve().parents[2]


@cache
def project_configuration() -> tuple[dict, dict, dict]:
    from validation_inputs import read_manifest, manifest_targets

    package = read_manifest(ROOT)
    targets = manifest_targets(package)
    project = json.loads(
        subprocess.check_output(
            [
                "plutil",
                "-convert",
                "json",
                "-o",
                "-",
                str(ROOT / "BIT101-iOS.xcodeproj/project.pbxproj"),
            ],
            text=True,
        )
    )
    findings = declared_condition_findings(package, project)
    if findings:
        raise ValueError("\n".join(findings))
    return package, project, targets


def declared_condition_findings(package: dict, project: dict) -> list[str]:
    errors = []
    for target in package.get("targets", []):
        for setting in target.get("settings", []):
            kind = setting.get("kind", {})
            if setting.get("tool") == "swift" and (
                "define" in kind
                or "unsafeFlags" in kind
                and re.search(r"(?<!\S)-D", " ".join(kind["unsafeFlags"].get("_0", [])))
            ):
                errors.append(f"{target['name']}：Swift 条件定义归工作流策略统一登记。")
    for row in project.get("objects", {}).values():
        if row.get("isa") != "XCBuildConfiguration" or row.get("name") not in {"Debug", "Release"}:
            continue
        configuration_name = row["name"]
        allowed = {"$(inherited)"} | ({"DEBUG"} if configuration_name == "Debug" else set())
        for name, value in row.get("buildSettings", {}).items():
            text = " ".join(value) if isinstance(value, list) else str(value)
            if (
                name.startswith("SWIFT_ACTIVE_COMPILATION_CONDITIONS")
                and (set(text.split()) - allowed)
                or name.startswith("OTHER_SWIFT_FLAGS")
                and re.search(r"(?<!\S)-D", text)
            ):
                errors.append(f"{name}：{configuration_name} 条件定义需保持固定配置范围。")
    return errors


@cache
def local_dependency_graph() -> tuple[dict, dict]:
    from validation_inputs import native_project_targets

    package, project, targets = project_configuration()
    native = {
        name: {
            module
            for product in package["products"]
            if product["name"] in declared
            for module in product["targets"]
        }
        for name, declared, _ in native_project_targets(project, ROOT)
    }
    return targets, native


def compilation_settings(platform: str, path: str = "") -> tuple[str, str]:
    from swift_type_index import compilation_unit

    package, project, _ = project_configuration()
    language_modes = package.get("swiftLanguageVersions")
    language = (
        max(language_modes, key=lambda value: tuple(map(int, value.split("."))))
        if language_modes
        else package["toolsVersion"]["_version"].split(".")[0]
    )
    key = {"iOS": "ios", "watchOS": "watchos", "macOS": "macos", "macCatalyst": "ios"}[platform]
    deployment = next(row["version"] for row in package["platforms"] if row["platformName"] == key)
    unit = compilation_unit(path)
    objects = project["objects"]
    target = next(
        (
            row
            for row in objects.values()
            if row.get("isa") == "PBXNativeTarget" and row["name"] == unit
        ),
        None,
    )
    if target:

        def release_settings(row):
            return next(
                objects[identifier]["buildSettings"]
                for identifier in objects[row["buildConfigurationList"]]["buildConfigurations"]
                if objects[identifier]["name"] == "Release"
            )

        settings = release_settings(objects[project["rootObject"]]) | release_settings(target)
        language = settings["SWIFT_VERSION"]
        deployment = settings[
            {
                "ios": "IPHONEOS_DEPLOYMENT_TARGET",
                "watchos": "WATCHOS_DEPLOYMENT_TARGET",
                "macos": "MACOSX_DEPLOYMENT_TARGET",
            }[key]
        ]
    return language.removesuffix(".0"), deployment


def available_local_modules(path: str) -> set[str]:
    from swift_type_index import compilation_unit

    targets, native = local_dependency_graph()
    relative = Path(path)
    if relative.is_absolute():
        relative = relative.relative_to(ROOT)
    owner = next(
        (name for name, target in targets.items() if relative.is_relative_to(target["path"])), None
    )
    pending = list(
        targets[owner]["dependencies"] if owner else native.get(compilation_unit(path), set())
    )
    available = set()
    while pending:
        name = pending.pop()
        if name in available:
            continue
        available.add(name)
        pending.extend(targets.get(name, {}).get("dependencies", set()))
    return available


def package_compilation_conditions(path: str, platform: str) -> set[str]:
    if not path:
        return set()
    package, _, targets = project_configuration()
    relative = Path(path)
    if relative.is_absolute():
        relative = relative.relative_to(ROOT)
    owner = next(
        (name for name, target in targets.items() if relative.is_relative_to(target["path"])), None
    )
    if owner is None:
        return set()
    conditions = {"SWIFT_PACKAGE"}
    if platform != "macOS":
        conditions.add("Xcode")
        target = next(row for row in package["targets"] if row["name"] == owner)
        if not target.get("resources"):
            conditions.add("SWIFT_MODULE_RESOURCE_BUNDLE_UNAVAILABLE")
    return conditions


def local_import_conditions(condition: str, path: str = "") -> str:
    def replace(match):
        if not (ROOT / "Modules" / match[1]).is_dir():
            return match[0]
        if match[2]:
            raise ValueError(f"本地模块版本条件需要显式版本编译上下文：{match[0]} · {path}")
        return "true" if path and match[1] in available_local_modules(path) else "false"

    return re.sub(r"\bcanImport\(\s*([A-Za-z_]\w*)\s*(,[^)]*)?\)", replace, condition)


@cache
def repository_conditions() -> set[str]:
    from swift_source_index import repository_swift_files

    return {
        local_import_conditions(match[1].strip(), str(path))
        for path in repository_swift_files()
        for match in re.finditer(r"(?m)^\s*#(?:if|elseif)[ \t]+([^\r\n]+)", path.read_text())
    }


def prepare_cache(recorded: dict, group: str, environment: str, conditions: set[str]) -> dict:
    recorded = (
        {
            key: {"environment": value["environment"], "results": dict(value["results"])}
            for key, value in recorded.items()
            if key in {"modules", "build-all"}
            and isinstance(value, dict)
            and isinstance(value.get("environment"), str)
            and isinstance(value.get("results"), dict)
        }
        if isinstance(recorded, dict)
        else {}
    )
    for context in recorded.values():
        context["results"] = {
            key: row
            for key, row in context["results"].items()
            if isinstance(row, dict)
            and isinstance(row.get("condition"), str)
            and row["condition"] in conditions
            and type(row.get("value")) is bool
        }
    if recorded.get(group, {}).get("environment") != environment:
        recorded[group] = {"environment": environment, "results": {}}
    return recorded


def read_cache(path: Path) -> dict:
    path.with_suffix(".incoming").unlink(missing_ok=True)
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (FileNotFoundError, json.JSONDecodeError, UnicodeDecodeError):
        return {}


def write_cache(path: Path, recorded: dict) -> None:
    incoming = path.with_suffix(".incoming")
    try:
        incoming.write_text(json.dumps(recorded, sort_keys=True) + "\n")
        incoming.replace(path)
    finally:
        incoming.unlink(missing_ok=True)


@cache
def compilation_condition(
    condition: str,
    group: str,
    *,
    language_mode: str | None = None,
    platform: str | None = None,
    architecture: str | None = None,
    path: str = "",
) -> bool:
    condition = condition.strip()
    group = group.removeprefix("build-")
    group = {"network-smoke": "network", "icloud-smoke": "icloud"}.get(group, group)
    if any(character in condition for character in "\n\r#;{}"):
        raise ValueError(f"编译条件需要单行 Swift 表达式：{condition}")
    catalyst = platform == "macCatalyst" or group == "catalyst"
    native = platform == "macOS" or group == "modules" and platform is None
    architecture = architecture or (os.uname().machine if native or catalyst else "arm64")
    watch = platform == "watchOS"
    sdk_name = "macosx" if native or catalyst else "watchos" if watch else "iphoneos"
    compilation_platform = (
        "macOS" if native else "watchOS" if watch else "macCatalyst" if catalyst else "iOS"
    )
    enabled = set(workflow_conditions(group)) | package_compilation_conditions(
        path, compilation_platform
    )
    configured_language, deployment = compilation_settings(compilation_platform, path)
    language_mode = language_mode or configured_language
    target = (
        f"{architecture}-apple-macosx{deployment}"
        if native
        else f"{architecture}-apple-watchos{deployment}"
        if watch
        else f"{architecture}-apple-ios{deployment}" + ("-macabi" if catalyst else "")
    )
    # 本地包模块由项目依赖图提供；系统框架由所选 SDK 与编译器求值。
    condition = local_import_conditions(condition, path)
    environment_group = "modules" if native else "build-all"
    environment = environment_context(environment_group)
    context_signature = json.dumps([environment, Path(__file__).read_text()], sort_keys=True)
    signature = json.dumps([condition, target, sorted(enabled), language_mode])
    cache_root = ROOT / ".build/static-audit"
    cache_root.mkdir(parents=True, exist_ok=True)
    with (cache_root / "compilation-conditions.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cache_path = cache_root / "compilation-conditions.json"
        previous = read_cache(cache_path)
        conditions = repository_conditions()
        recorded = prepare_cache(previous, environment_group, context_signature, conditions)
        results = recorded[environment_group]["results"]
        if signature in results:
            if recorded != previous:
                write_cache(cache_path, recorded)
            return results[signature]["value"]
        compiler = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", sdk_name, "--show-sdk-path"], text=True
        ).strip()
        sdk_path = Path(sdk)
        frameworks = ["-F", str(sdk_path.parent.parent / "Library/Frameworks")]
        if catalyst:
            frameworks += [
                "-F",
                str(sdk_path / "System/iOSSupport/System/Library/Frameworks"),
                "-I",
                str(sdk_path / "System/iOSSupport/usr/include"),
            ]
        module_cache = ROOT / ".build/compiler-cache/ModuleCache.noindex"
        module_cache.mkdir(parents=True, exist_ok=True)
        source = (
            f"#if "
            f"{condition}"
            f'\n#error("BIT101_CONDITION_TRUE")\n#else\n#error("BIT101_CONDITION_FALSE")\n#endif'
            f"\n"
        )
        with (module_cache.parent / "cache.lock").open("a") as compiler_lock:
            fcntl.flock(compiler_lock, fcntl.LOCK_SH)
            result = subprocess.run(
                [
                    compiler,
                    "-typecheck",
                    "-swift-version",
                    language_mode,
                    "-target",
                    target,
                    "-sdk",
                    sdk,
                    "-module-cache-path",
                    str(module_cache),
                    *frameworks,
                    *[flag for value in sorted(enabled) for flag in ("-D", value)],
                    "-",
                ],
                input=source,
                capture_output=True,
                text=True,
            )
        errors = set(re.findall(r"error: ([^\n]+)", result.stderr))
        if errors not in ({"BIT101_CONDITION_TRUE"}, {"BIT101_CONDITION_FALSE"}):
            raise ValueError(f"Swift 编译条件求值失败：{condition}\n{result.stderr.strip()}")
        value = errors == {"BIT101_CONDITION_TRUE"}
        if condition in conditions:
            results[signature] = {"condition": condition, "value": value}
        if recorded != previous:
            write_cache(cache_path, recorded)
        return value


def source_platforms(path: str) -> tuple[str, ...]:
    from swift_type_index import compilation_unit

    unit = compilation_unit(path)
    if unit in {"BIT101Watch", "BIT101WatchWidgets"}:
        return ("watchOS",)
    if "Modules" in Path(path).parts:
        return ("iOS", "watchOS", "macOS", "macCatalyst")
    if unit == "BIT101-iOS":
        return ("iOS", "macCatalyst")
    return ("iOS",)


@cache
def platform_architectures(platform: str) -> tuple[str, ...]:
    sdk_name = (
        "macosx"
        if platform in {"macOS", "macCatalyst"}
        else "watchos"
        if platform == "watchOS"
        else "iphoneos"
    )
    sdk = Path(
        subprocess.check_output(["xcrun", "--sdk", sdk_name, "--show-sdk-path"], text=True).strip()
    )
    settings = json.loads((sdk / "SDKSettings.json").read_text())
    variants = {"x86_64h": "x86_64", "arm64e": "arm64"}
    base_architectures = (
        architecture.split(".", 1)[0]
        for architecture in settings["SupportedTargets"][
            "iosmac" if platform == "macCatalyst" else sdk_name
        ]["Archs"]
    )
    return tuple(
        dict.fromkeys(
            variants.get(architecture, architecture) for architecture in base_architectures
        )
    )


def source_architectures(platform: str, source: str) -> tuple[str | None, ...]:
    return (
        platform_architectures(platform)
        if re.search(r"\barch\s*\(", mask_literals_and_comments(source))
        else (None,)
    )


def active_network_source(source: str, path: str) -> str:
    sources = [
        active_swift_source(
            source, group, platform=platform, architecture=architecture, path=path
        ).encode()
        for group in ("restore",)
        for platform in source_platforms(path)
        for architecture in source_architectures(platform, source)
    ]
    return bytes(
        next((row[index] for row in sources if row[index] not in b" \r\n"), sources[0][index])
        for index in range(len(sources[0]))
    ).decode()


def active_swift_source(
    source: str,
    group: str,
    *,
    platform: str | None = None,
    architecture: str | None = None,
    path: str = "",
) -> str:
    if "#if" not in source and "#else" not in source and "#endif" not in source:
        return source
    levels = [(True, False)]
    active = []
    code_lines = mask_literals_and_comments(source).split("\n")
    for line, code in zip(source.split("\n"), code_lines):
        masked = re.sub(r"[^\r\n]", lambda match: " " * len(match[0].encode()), line)
        directive = re.match(r"\s*#(if|elseif|else|endif)\b(.*)", code)
        if directive:
            kind, condition = directive.groups()
            if kind in {"if", "elseif"}:
                selected = compilation_condition(
                    condition, group, platform=platform, architecture=architecture, path=path
                )
                if kind == "if":
                    levels.append((levels[-1][0] and selected, selected))
                else:
                    _, taken = levels.pop()
                    levels.append((levels[-1][0] and not taken and selected, taken or selected))
            elif kind == "else":
                _, taken = levels.pop()
                levels.append((levels[-1][0] and not taken, True))
            else:
                levels.pop()
            active.append(masked)
        else:
            active.append(line if levels[-1][0] else masked)
    return "\n".join(active)
