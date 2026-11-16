"""Declarative CI workflow, Xcode project configuration, and audit entrypoint checks."""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess

from validation_compilation import declared_condition_findings
from validation_inputs import read_manifest
from validation_policy import workflow_timeout_seconds

REQUIRED_CI_JOBS = frozenset(
    {
        "validation-plan",
        "static-audit",
        "release-build",
        "catalyst-tests",
        "ios-app-tests",
        "ios-tests",
        "release-acceptance",
        "merge-acceptance",
        "compiler-cache-cleanup",
    }
)


def _load_yaml(path: Path) -> dict:
    raw = subprocess.check_output(
        [
            ("ruby"),
            ("-ryaml"),
            ("-rjson"),
            ("-e"),
            ("puts JSON.generate(YAML.load_file(ARGV[0]))"),
            str(path),
        ],
        text=True,
    )
    loaded = json.loads(raw)
    if not isinstance(loaded, dict):
        raise ValueError("YAML 顶层需要映射结构")
    return loaded


def ci_wiring_findings(workflow_path: Path, *, ui_only: bool = False) -> list[str]:
    label = workflow_path.name
    try:
        data = _load_yaml(workflow_path)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        return [f"{label}: CI 工作流 YAML 解析失败：{error}"]

    errors: list[str] = []
    jobs = data.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        return [f"{label}: 缺少有效 jobs 定义"]

    if not ui_only:
        missing = sorted(REQUIRED_CI_JOBS - jobs.keys())
        if missing:
            errors.append(f"{label}: 缺少必需 CI 任务：{', '.join(missing)}")

    max_minutes = workflow_timeout_seconds(("audit", "modules")) // 60 + 15
    for job_name, job in jobs.items():
        if not isinstance(job, dict):
            errors.append(f"{label}:{job_name}: 任务定义需要映射结构")
            continue
        if not ui_only:
            timeout = job.get("timeout-minutes")
            if type(timeout) is not int or not 1 <= timeout <= max_minutes:
                errors.append(f"{label}:{job_name}: 需要设置合理的 timeout-minutes")
        steps = job.get("steps")
        if not isinstance(steps, list):
            continue
        upload_names: list[str] = []
        for step in steps:
            if not isinstance(step, dict):
                continue
            run_cmd = step.get("run")
            if isinstance(run_cmd, str):
                if re.search(r"\bopen\s+-a\s+Simulator\b", run_cmd):
                    errors.append(
                        f"{label}:{job_name}: CI 测试保持无界面运行，勿打开 Simulator.app"
                    )
                if job_name == "static-audit" and "release-network-smoke" in run_cmd:
                    errors.append(f"{label}:{job_name}: 静态检查任务不混入网络采样")
            uses = step.get("uses")
            with_cfg = step.get("with")
            if isinstance(uses, str) and "upload-artifact" in uses and isinstance(with_cfg, dict):
                artifact_name = with_cfg.get("name")
                if isinstance(artifact_name, str):
                    upload_names.append(artifact_name)
        if not ui_only and job_name == "ios-app-tests":
            if not (
                {("validation-ios-app-tests"), ("validation-${{ github.job }}")} & set(upload_names)
            ):
                errors.append(f"{label}:ios-app-tests: 需要上传 validation-ios-app-tests 诊断")
            if "validation-ios-test-shards-app-0" in upload_names:
                errors.append(f"{label}:ios-app-tests: 存在重复分片诊断上传步骤")
    return errors


def project_build_setting_findings(root: Path, project: dict) -> list[str]:
    errors: list[str] = []
    objects = project["objects"]
    project_cfg_ids = objects[objects[project["rootObject"]]["buildConfigurationList"]][
        "buildConfigurations"
    ]
    has_string_catalogs = any(
        path.suffix in {".xcstrings", ".strings"}
        for folder in (
            "BIT101-iOS",
            "Modules",
            "BIT101ScheduleWidgets",
            "BIT101Watch",
            "BIT101WatchWidgets",
        )
        if (root / folder).is_dir()
        for path in (root / folder).rglob("*")
    )
    for identifier in project_cfg_ids:
        cfg = objects[identifier]
        settings = cfg.get("buildSettings", {})
        if cfg.get("isa") != "XCBuildConfiguration" or "SWIFT_COMPILATION_MODE" not in settings:
            continue
        expected = "DEBUG $(inherited)" if cfg.get("name") == "Debug" else "$(inherited)"
        if settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS") != expected:
            errors.append("App 工程编译条件需要保持纯净 Debug 与 Release 配置")
        if not has_string_catalogs:
            for flag in ("STRING_CATALOG_GENERATE_SYMBOLS", "SWIFT_EMIT_LOC_STRINGS"):
                if settings.get(flag) == "YES":
                    errors.append(f"project.pbxproj: 无本地化目录时应关闭 {flag} 以加速编译")
    return list(dict.fromkeys(errors))


def audit_wiring_findings(
    root: Path, scheme_inventory_findings, extension_dependency_findings
) -> list[str]:
    errors: list[str] = []
    audit_path = root / "Scripts/run-static-audit.sh"
    if not audit_path.is_file():
        errors.append("Scripts/run-static-audit.sh: 静态检查入口不存在")
    else:
        audit_source = audit_path.read_text(encoding="utf-8")
        for marker, message in (
            ("npm audit --audit-level=high", "依赖漏洞检查缺失"),
            ("audit_runner.py", "静态检查协调器未接入"),
            ("artifact-hygiene", "编译缓存与产物维护检查缺失"),
        ):
            if marker not in audit_source:
                errors.append(f"Scripts/run-static-audit.sh: {message}")
        if "release-network-smoke" in audit_source:
            errors.append(
                "Scripts/run-static-audit.sh: 静态检查负责本地规则，网络验证通过独立入口执行"
            )

    hook_path = root / ".githooks/pre-commit"
    if not hook_path.is_file() or "audit_runner.py --staged" not in hook_path.read_text(
        encoding="utf-8"
    ):
        errors.append(".githooks/pre-commit: 提交前检查需要接入 audit_runner.py --staged")

    for name in (
        "run-extended-tests.sh",
        "run_icloud_cross_device_smoke.sh",
        "release-network-smoke.sh",
    ):
        script_path = root / "Scripts" / name
        if script_path.is_file() and (
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS="
        ) in script_path.read_text(encoding="utf-8"):
            errors.append(f"{name}: 编译条件统一在 App 工程声明")

    workflow_path = root / ".github/workflows/ci.yml"
    if not workflow_path.is_file():
        errors.append(".github/workflows/ci.yml: CI 工作流不存在")
    else:
        errors.extend(ci_wiring_findings(workflow_path))
        for extra in sorted(workflow_path.parent.glob("*")):
            if extra != workflow_path and extra.suffix in {".yml", ".yaml"}:
                errors.extend(ci_wiring_findings(extra, ui_only=True))

    project = json.loads(
        subprocess.check_output(
            [
                "plutil",
                "-convert",
                "json",
                "-o",
                "-",
                str(root / "BIT101-iOS.xcodeproj/project.pbxproj"),
            ],
            text=True,
        )
    )
    package = read_manifest(root)
    errors.extend(declared_condition_findings(package, project))
    errors.extend(project_build_setting_findings(root, project))
    errors.extend(
        scheme_inventory_findings(
            {
                path.name: path.read_text(encoding="utf-8")
                for path in (root / "BIT101-iOS.xcodeproj/xcshareddata/xcschemes").glob(
                    "*.xcscheme"
                )
            }
        )
    )
    errors.extend(extension_dependency_findings(project))
    return errors
