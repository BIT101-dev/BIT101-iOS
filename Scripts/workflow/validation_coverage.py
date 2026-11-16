"""Simulator helper setup and line-coverage threshold evaluation."""

from pathlib import Path
import plistlib
import stat
import subprocess

from validation_guide import (
    APP_COVERAGE_FLOOR,
    IOS_MODULE_COVERAGE_FLOORS,
    MODULE_COVERAGE_FLOORS,
    UI_PRODUCTION_MODULES,
)


def restore_test_host_permissions(products: Path) -> None:
    for directory in products.iterdir():
        if not directory.name.endswith(("-iphonesimulator", "-watchsimulator")):
            continue
        for info in directory.rglob("Info.plist"):
            metadata = plistlib.loads(info.read_bytes())
            if name := metadata.get("CFBundleExecutable"):
                executable = info.parent / name
                executable.chmod(
                    executable.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH
                )


def prepare_simulator_photos(device: str, root: Path) -> None:
    marker = ["xcrun", "simctl", "spawn", device, "defaults"]
    domain = "BIT101-dev.BIT101-ui-presets"
    ready = subprocess.run([*marker, "read", domain, "photosReady"], capture_output=True, text=True)
    if ready.returncode == 0 and ready.stdout.strip() == "1":
        return
    subprocess.run(
        [
            "xcrun",
            "simctl",
            "addmedia",
            device,
            str(root / "BIT101-iOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"),
        ],
        check=True,
    )
    subprocess.run([*marker, "write", domain, "photosReady", "-bool", "true"], check=True)


def capture_preview_diagnostics(device: str, derived: Path) -> None:
    with (derived / "simulator.log").open("a") as log:
        try:
            subprocess.run(
                [
                    "xcrun",
                    "simctl",
                    "spawn",
                    device,
                    "log",
                    "show",
                    "--last",
                    "1h",
                    "--style",
                    "compact",
                    "--predicate",
                    (
                        'subsystem BEGINSWITH "com.apple.quicklook" OR process CONTAINS[c] "QuickL'
                        'ook" OR eventMessage CONTAINS[c] "com.apple.quicklook"'
                    ),
                ],
                stdout=log,
                stderr=subprocess.STDOUT,
                timeout=60,
            )
        except (OSError, subprocess.SubprocessError) as error:
            print(f"系统预览诊断：{error}", file=log)


def guide_floors(group: str, guide: dict | None = None) -> dict[str, int]:
    guide = guide or {}
    current = MODULE_COVERAGE_FLOORS if group == "modules" else IOS_MODULE_COVERAGE_FLOORS
    if group == "ui":
        current = {name: current[name] for name in UI_PRODUCTION_MODULES}
    if group == "catalyst":
        current = {
            name: value for name, value in current.items() if name != "ScheduleActivityModels"
        }
    prefix = "" if group == "modules" else "Catalyst/" if group == "catalyst" else "iOS/"
    target_group = "all" if group in {"ui", "catalyst"} else group
    floors = {
        prefix + name: max(value, guide.get(target_group, {}).get(name, value))
        for name, value in current.items()
    }
    if group in {"all", "ui", "catalyst"}:
        floors["BIT101-iOS.app"] = max(
            APP_COVERAGE_FLOOR, guide.get("all", {}).get("BIT101-iOS.app", APP_COVERAGE_FLOOR)
        )
    return floors


def percentages(coverage: dict) -> dict[str, int]:
    return {
        name: row["coveredLines"] * 100 // row["executableLines"]
        for name, row in coverage.items()
        if type(row.get("coveredLines")) is int
        and type(row.get("executableLines")) is int
        and row["executableLines"] > 0
    }


def drifts(coverage: dict, floors: dict) -> list[str]:
    current = percentages(coverage)
    return [
        f"{name}: {current[name]}% < {floor}%"
        for name, floor in floors.items()
        if name in current and current[name] < floor
    ]
