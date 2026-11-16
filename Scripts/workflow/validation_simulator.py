"""Local iOS Simulator device cache, inventory, and runtime maintenance."""

import json
from pathlib import Path
import shutil
import subprocess


def clean_device_caches(identifiers: list[str]) -> None:
    inventory = json.loads(
        subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"], text=True)
    )
    devices = {device["udid"]: device for rows in inventory["devices"].values() for device in rows}
    if not identifiers or set(identifiers) - devices.keys():
        raise ValueError("缓存清理需要指定实际存在的设备。")
    root = Path.home() / "Library/Developer/CoreSimulator/Devices"
    removed = 0
    for identifier in dict.fromkeys(identifiers):
        if devices[identifier]["state"] != "Shutdown":
            subprocess.run(
                ["xcrun", "simctl", "shutdown", identifier], check=True, capture_output=True
            )
        data = root / identifier / "data"
        folders = [data / "Library/Caches", data / "tmp"]
        for container in (data / "Containers/Data/Application").glob("*"):
            folders.extend([container / "Library/Caches", container / "tmp"])
        for folder in folders:
            if not folder.is_dir():
                continue
            removed += (
                int(subprocess.check_output(["du", "-sk", str(folder)], text=True).split()[0])
                * 1024
            )
            for child in folder.iterdir():
                if child.is_symlink() or child.is_file():
                    child.unlink()
                else:
                    shutil.rmtree(child)
    print(f"模拟器缓存与临时文件已回收：{removed / 1024**3:.2f} GiB；App、登录与设置数据保留。")


def remove_devices(identifiers: list[str]) -> None:
    inventory = json.loads(
        subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True)
    )
    devices = {device["udid"]: device for rows in inventory["devices"].values() for device in rows}
    selected = list(dict.fromkeys(identifiers))
    if not selected or set(selected) - devices.keys():
        raise ValueError("设备移除需要列出实际存在的目标设备。")
    if any(devices[identifier]["state"] != "Shutdown" for identifier in selected):
        raise ValueError("请先关闭所选设备，再执行移除。")
    for identifier in selected:
        subprocess.run(["xcrun", "simctl", "delete", identifier], check=True, capture_output=True)
    print(f"已移除指定模拟器：{len(selected)} 台。")


def remove_runtime_images(identifiers: set[str]) -> None:
    images = json.loads(
        subprocess.check_output(["xcrun", "simctl", "runtime", "list", "--json"], text=True)
    )
    removed = 0
    for identifier, image in images.items():
        if image["runtimeIdentifier"] in identifiers:
            subprocess.run(["xcrun", "simctl", "runtime", "delete", identifier], check=True)
            removed += image["sizeBytes"]
    print(f"运行时已回收，系统登记大小 {removed / 1024**3:.2f} GiB。")


def _upgrade_runtimes(
    data: dict,
    older: list[dict],
    targets: list[dict],
    matching_targets,
    identifiers: list[str] | None,
) -> None:
    devices = {
        device["udid"]: runtime for runtime, rows in data["devices"].items() for device in rows
    }
    allowed = {row["identifier"] for row in [*older, *targets]}
    if not identifiers or any(devices.get(identifier) not in allowed for identifier in identifiers):
        raise ValueError("运行时升级需要列出所选平台的目标设备。")
    plan = []
    for runtime in older:
        for device in data["devices"].get(runtime["identifier"], []):
            if device["udid"] not in identifiers:
                continue
            matches = matching_targets(runtime, device)
            if not matches:
                raise ValueError(
                    f"{device['name']} 的目标运行时需要支持 {device['deviceTypeIdentifier']}。"
                )
            plan.append((device, max(matches, key=lambda row: row["buildversion"])))
    for device, target in plan:
        if device["state"] == "Booted":
            subprocess.run(
                ["xcrun", "simctl", "shutdown", device["udid"]], check=True, capture_output=True
            )
        subprocess.run(
            ["xcrun", "simctl", "upgrade", device["udid"], target["identifier"]], check=True
        )
        print(f"已升级 {device['name']} → {target['name']}，保留设备数据。", flush=True)
    record = Path(__file__).resolve().parents[2] / (
        ".build/extended-automation/simulator-device.json"
    )
    refreshed = json.loads(
        subprocess.check_output([("xcrun"), ("simctl"), ("list"), ("--json")], text=True)
    )
    actual = {
        row["udid"]: runtime for runtime, rows in refreshed["devices"].items() for row in rows
    }
    if any(actual.get(device["udid"]) != target["identifier"] for device, target in plan):
        raise ValueError("设备升级需要保留原标识并进入目标运行时。")
    if record.is_file():
        owned = json.loads(record.read_text())
        if runtime := actual.get(owned["identifier"]):
            owned["runtime"] = runtime
            record.write_text(json.dumps(owned) + "\n")
    print(f"运行时迁移完成：{len(plan)} 台设备。")


def manage_runtimes(
    action: str, version: str, platform_name: str = "iOS", identifiers: list[str] | None = None
) -> None:
    if platform_name not in {"iOS", "watchOS", "tvOS", "visionOS"}:
        raise ValueError("运行时维护需要指定 iOS、watchOS、tvOS 或 visionOS。")
    data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True))
    target_version = tuple(map(int, version.split(".")))
    selected = [row for row in data["runtimes"] if row["name"].split()[0] == platform_name]
    targets = [row for row in selected if row["isAvailable"] and row["version"] == version]
    if not targets:
        raise ValueError(f"{platform_name} {version} 运行时需要先安装并可用。")
    older = [row for row in selected if tuple(map(int, row["version"].split("."))) < target_version]

    def matching_targets(runtime, device):
        device_type = device["deviceTypeIdentifier"]
        return [
            row
            for row in targets
            if row["name"].split()[0] == runtime["name"].split()[0]
            and any(kind["identifier"] == device_type for kind in row["supportedDeviceTypes"])
        ]

    if action == "upgrade":
        _upgrade_runtimes(data, older, targets, matching_targets, identifiers)
        refreshed = json.loads(
            subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True)
        )
        if all(not refreshed["devices"].get(row["identifier"]) for row in older):
            manage_runtimes("prune", version, platform_name)
    elif action == "prune":
        if any(data["devices"].get(row["identifier"]) for row in older):
            raise ValueError("旧运行时的全部设备需要先完成迁移。")
        remove_runtime_images({row["identifier"] for row in older})
    else:
        raise ValueError("运行时维护动作需要为 upgrade 或 prune。")
