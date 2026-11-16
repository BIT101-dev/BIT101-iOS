"""Exchange and maintain shared CI compilation caches."""

from functools import cache
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[2]
REPORT = ROOT / ".build/extended-automation/validation-evidence.json"
REQUIRED_JOBS = {"validation-plan", "static-audit", "release-build", "catalyst-tests", "ios-tests"}
CACHE_FLAVORS = {"release-build", "catalyst-tests", "simulator-app"}
CACHE_ROOT = ROOT / ".build/compiler-cache"
CACHE_STORE = "CompilationCache.noindex"
CACHE_METADATA = "compilation-cache.json"
CACHE_TOOLS = frozenset({"swift-syntax-indexer", "swift-syntax-indexer-inputs.json"})
RESULT_FILE = ROOT / ".build/extended-automation/ci-validation-result.json"


@cache
def read_validation_result(repo: str, artifact_id: int) -> dict | None:
    from io import BytesIO

    try:
        payload = subprocess.check_output(
            ["gh", "api", f"repos/{repo}/actions/artifacts/{artifact_id}/zip"]
        )
        with zipfile.ZipFile(BytesIO(payload)) as archive:
            return json.loads(archive.read(RESULT_FILE.name))
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.SubprocessError):
        return None


@cache
def cache_identity() -> dict:
    from validation_environment import environment_context, toolchain_identity

    context = environment_context("build-release")
    return dict(toolchain=toolchain_identity(context), architecture=context["host"]["architecture"])


def export_cache(flavor: str) -> None:
    from validation_artifacts import update_cache_metadata

    if flavor not in CACHE_FLAVORS:
        raise ValueError("编译缓存需要登记的构建分组。")
    if not (CACHE_ROOT / CACHE_STORE).is_dir():
        raise ValueError("编译完成后需要生成原生缓存。")
    update_cache_metadata(
        CACHE_ROOT / CACHE_METADATA, dict(identity=cache_identity(), flavor=flavor)
    )
    files = [
        *(CACHE_ROOT / CACHE_STORE).rglob("*"),
        *(CACHE_ROOT / name for name in CACHE_TOOLS | {CACHE_METADATA}),
    ]
    size = sum(path.stat().st_size for path in files if path.is_file())
    print(f"编译缓存原始文件：{size / 1024**3:.2f} GiB。")


def extract_cache_member(archive: zipfile.ZipFile, row: zipfile.ZipInfo, target: Path) -> None:
    if row.is_dir():
        target.mkdir(parents=True, exist_ok=True)
    else:
        target.parent.mkdir(parents=True, exist_ok=True)
        with archive.open(row) as source, target.open("wb") as output:
            shutil.copyfileobj(source, output)
        if row.filename == "swift-syntax-indexer":
            target.chmod(0o755)


def restore_cache_payload(payload, flavor: str) -> bool:
    from pathlib import PurePosixPath

    with zipfile.ZipFile(payload) as archive:
        metadata = json.loads(archive.read(CACHE_METADATA))
        if metadata.get("identity") != cache_identity() or metadata.get("flavor") != flavor:
            return False
        members = [row for row in archive.infolist() if row.filename != CACHE_METADATA]
        if not any(not row.is_dir() for row in members):
            raise ValueError("原生缓存需要包含编译数据。")
        tools = CACHE_TOOLS.intersection(row.filename for row in members)
        if tools and tools != CACHE_TOOLS:
            raise ValueError("检查工具与输入指纹需要成对恢复。")
        for row in members:
            path = PurePosixPath(row.filename)
            if (
                path.is_absolute()
                or ".." in path.parts
                or not (
                    path.parts[:1] == (CACHE_STORE,)
                    and (row.is_dir() or len(path.parts) >= 2)
                    or row.filename in CACHE_TOOLS
                    and not row.is_dir()
                )
                or (row.external_attr >> 16) & 0o170000 == 0o120000
            ):
                raise ValueError("缓存产物需要保持固定目录及普通文件。")
        destination = CACHE_ROOT / CACHE_STORE
        try:
            for row in members:
                extract_cache_member(archive, row, CACHE_ROOT / row.filename)
        except BaseException:
            shutil.rmtree(destination, ignore_errors=True)
            for name in CACHE_TOOLS:
                (CACHE_ROOT / name).unlink(missing_ok=True)
            raise
    return True


def trusted_cache_run(run: dict, repo: str) -> bool:
    return (
        run.get("event") in {"push", "workflow_dispatch"}
        and run.get("head_branch") == "main"
        and (run.get("head_repository") or {}).get("full_name") == repo
        and run.get("path") == ".github/workflows/ci.yml"
    )


def native_cache_available(path: Path) -> bool:
    return path.is_dir() and any(
        item.is_file()
        and (item.name == "data" or item.name.startswith("data."))
        and item.stat().st_size
        for item in path.rglob("*")
    )


def restore_cache(flavor: str) -> None:
    import fcntl

    if flavor not in CACHE_FLAVORS:
        raise ValueError("编译缓存需要登记的构建分组。")
    CACHE_ROOT.mkdir(parents=True, exist_ok=True)
    with (CACHE_ROOT / "cache.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        (CACHE_ROOT / "compilation-cache-download").unlink(missing_ok=True)
        if native_cache_available(CACHE_ROOT / CACHE_STORE):
            print("编译缓存：复用工作区原生产物。")
            return
        try:
            (CACHE_ROOT / "compilation-cache.log").write_text("")
            restore_remote_cache(flavor)
        except (
            subprocess.SubprocessError,
            OSError,
            ValueError,
            KeyError,
            zipfile.BadZipFile,
        ) as error:
            from command_output import bounded_text, character_limit

            detail = getattr(error, "stderr", None) or str(error)
            if isinstance(detail, bytes):
                detail = detail.decode(errors="replace")
            diagnostic = CACHE_ROOT / "compilation-cache.log"
            try:
                with diagnostic.open("a") as log:
                    log.write(detail + "\n")
            except OSError as log_error:
                detail += f"；诊断保存受阻：{log_error}"
            reason, _ = bounded_text(detail.strip().replace("\n", " "), character_limit())
            print(f"编译缓存：沿当前源码重新编译（{reason}）；诊断：{diagnostic}")


def restore_remote_cache(flavor: str) -> None:
    repo = repository()
    artifacts = [
        row
        for page in api_pages(
            f"repos/{repo}/actions/artifacts?name=compilation-cache-{flavor}&per_page=100"
        )
        for row in page["artifacts"]
        if row["name"] == "compilation-cache-" + flavor and not row["expired"]
    ]
    for artifact in sorted(artifacts, key=lambda row: row["id"], reverse=True):
        run = json.loads(
            subprocess.check_output(
                ["gh", "api", f"repos/{repo}/actions/runs/{artifact['workflow_run']['id']}"],
                text=True,
            )
        )
        if not trusted_cache_run(run, repo):
            continue
        commit = run["head_sha"]
        if not re.fullmatch("[0-9a-f]{40}", commit):
            continue
        if subprocess.run(
            ["git", "merge-base", "--is-ancestor", commit, "HEAD"], cwd=ROOT, capture_output=True
        ).returncode:
            continue
        if not cache_result_matches(repo, run, flavor):
            continue
        payload = CACHE_ROOT / "compilation-cache-download"
        try:
            download_cache_payload(repo, artifact["id"], payload)
            if restore_cache_payload(payload, flavor):
                print("编译缓存：已恢复工具链匹配的原生数据。")
                return
        finally:
            payload.unlink(missing_ok=True)
    print("编译缓存：首次建立当前分组的原生数据。")


def cache_result_matches(repo: str, run: dict, flavor: str) -> bool | None:
    from validation_inputs import CI_RESULT_ARTIFACTS

    group = {"release-build": "release", "catalyst-tests": "catalyst", "simulator-app": "app"}[
        flavor
    ]
    artifact_name = CI_RESULT_ARTIFACTS[group]
    artifact = next(
        (
            row
            for page in api_pages(f"repos/{repo}/actions/runs/{run['id']}/artifacts")
            for row in page["artifacts"]
            if row["name"] == artifact_name and not row.get("expired")
        ),
        None,
    )
    if artifact is None:
        return False
    result = read_validation_result(repo, artifact["id"])
    if result is None:
        return None
    if (
        not isinstance(result, dict)
        or result.get("schemaVersion") != 1
        or result.get("commit") != run["head_sha"]
        or result.get("run") != str(run["id"])
    ):
        return False
    groups = result.get("groups")
    if not isinstance(groups, dict):
        return False
    row = groups.get(group)
    if not isinstance(row, dict) or not isinstance(row.get("environment"), dict):
        return False
    environment = row["environment"]
    if not isinstance(environment.get("host"), dict):
        return False
    identity = cache_identity()
    return (
        row.get("passed") is True
        and environment.get("toolchain") == identity["toolchain"]
        and environment.get("host", {}).get("architecture") == identity["architecture"]
    )


def prune_caches() -> None:
    repo = repository()
    artifacts = [
        row
        for page in api_pages(f"repos/{repo}/actions/artifacts?per_page=100")
        for row in page["artifacts"]
    ]
    retained, runs = set(), {}
    for row in sorted(artifacts, key=lambda value: value["id"], reverse=True):
        shared_host = row["name"] == "ui-test-host" and str(row["workflow_run"]["id"]) == os.getenv(
            "GITHUB_RUN_ID"
        )
        if row.get("expired") or not (shared_host or row["name"].startswith("compilation-cache-")):
            continue
        run_id = row["workflow_run"]["id"]
        if not shared_host and run_id not in runs:
            runs[run_id] = json.loads(
                subprocess.check_output(
                    ["gh", "api", f"repos/{repo}/actions/runs/{run_id}"], text=True
                )
            )
        if (
            not shared_host
            and str(run_id) != os.getenv("GITHUB_RUN_ID")
            and runs[run_id].get("status")
            in {"queued", "in_progress", "waiting", "requested", "pending"}
        ):
            continue
        flavor = row["name"].removeprefix("compilation-cache-")
        remove = (
            shared_host
            or flavor not in CACHE_FLAVORS
            or not trusted_cache_run(runs[run_id], repo)
            or row["name"] in retained
        )
        if not remove:
            matches = cache_result_matches(repo, runs[run_id], flavor)
            if matches is None:
                continue
            remove = not matches
        if remove:
            deleted = subprocess.run(
                ["gh", "api", "-X", "DELETE", f"repos/{repo}/actions/artifacts/{row['id']}"],
                capture_output=True,
                text=True,
            )
            if deleted.returncode and "(HTTP 404)" not in deleted.stderr:
                deleted.check_returncode()
        else:
            retained.add(row["name"])


def download_cache_payload(repo: str, artifact_id: int, destination: Path) -> None:
    from concurrent.futures import ThreadPoolExecutor
    import io
    import time

    endpoint = f"repos/{repo}/actions/artifacts/{artifact_id}/zip"
    deadline = time.monotonic() + 5 * 60
    length = stream_cache_range(endpoint, 0, 0, io.BytesIO(), deadline)
    count = min(os.cpu_count() or 1, length)
    with destination.open("wb") as output:
        output.truncate(length)

    def read_part(index):
        start, end = length * index // count, length * (index + 1) // count - 1
        with destination.open("r+b") as output:
            output.seek(start)
            stream_cache_range(endpoint, start, end, output, deadline, total=length)

    with ThreadPoolExecutor() as pool:
        list(pool.map(read_part, range(count)))


def stream_cache_range(
    endpoint: str, start: int, end: int, output, deadline: float, *, total: int | None = None
) -> int:
    import http.client
    from threading import Timer
    import time

    command = [
        "gh",
        "api",
        "--allow-escape-sequences",
        "--include",
        "-H",
        f"Range: bytes={start}-{end}",
        endpoint,
    ]
    CACHE_ROOT.mkdir(parents=True, exist_ok=True)
    with (
        (CACHE_ROOT / "compilation-cache.log").open("ab") as diagnostic,
        subprocess.Popen(command, stdout=subprocess.PIPE, stderr=diagnostic) as process,
    ):
        timer = Timer(max(0, deadline - time.monotonic()), process.kill)
        timer.start()
        try:
            status = process.stdout.readline(http.client._MAXLINE + 1).split()
            if len(status) < 2 or status[1] != b"206":
                observed = status[1].decode(errors="replace") if len(status) > 1 else "未收到状态"
                raise ValueError(f"编译缓存响应需要 HTTP 206，实际为 {observed}。")
            headers = http.client.parse_headers(process.stdout)
            size = re.fullmatch(
                rf"bytes {start}-{end}/([1-9][0-9]*)", headers.get("Content-Range", "")
            )
            if size is None or int(size[1]) <= end or total is not None and int(size[1]) != total:
                raise ValueError("编译缓存响应需要匹配请求的分段范围。")
            remaining = end - start + 1
            while remaining:
                block = process.stdout.read(min(shutil.COPY_BUFSIZE, remaining))
                if not block:
                    raise ValueError("编译缓存分段需要包含请求的全部字节。")
                output.write(block)
                remaining -= len(block)
            if process.stdout.read(1):
                raise ValueError("编译缓存分段需要遵循请求的字节界限。")
            process.wait(timeout=max(0, deadline - time.monotonic()))
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, command)
            return int(size[1])
        except (http.client.HTTPException, ValueError) as error:
            if time.monotonic() >= deadline:
                raise subprocess.TimeoutExpired(command, 0) from error
            if isinstance(error, http.client.HTTPException):
                raise ValueError("编译缓存响应需要完整且有界的 HTTP 头。") from error
            raise
        finally:
            timer.cancel()
            if process.poll() is None:
                process.kill()


def repository() -> str:
    value = (
        os.getenv("GITHUB_REPOSITORY")
        or subprocess.check_output(
            ["gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner"],
            cwd=ROOT,
            text=True,
        ).strip()
    )
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", value):
        raise ValueError("证据交换需要有效 GitHub 仓库身份。")
    return value


def api_pages(endpoint: str) -> list[dict]:
    return json.loads(
        subprocess.check_output(
            ["gh", "api", "--paginate", "--slurp", endpoint], cwd=ROOT, text=True
        )
    )
