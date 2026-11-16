#!/usr/bin/env python3
"""Hold workflow locks until their process group finishes."""

from contextlib import ExitStack
import fcntl
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True
_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _entry = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _entry not in sys.path:
        sys.path.insert(0, _entry)

SCRIPT = str(Path(__file__).absolute())


def group_members(groups: set[int]) -> dict[int, tuple[str, bool]]:
    if not groups:
        return {}
    snapshot = subprocess.check_output(
        ["ps", "-ww", "-axo", "uid=,pid=,pgid=,stat=,args="], text=True, start_new_session=True
    )
    members = {}
    for line in snapshot.splitlines():
        fields = line.split(None, 4)
        if len(fields) < 5:
            continue
        try:
            owner, pid, group = map(int, fields[:3])
        except ValueError:
            continue
        if owner != os.getuid() or group not in groups or fields[3].startswith("Z"):
            continue
        program, _, arguments = fields[4].partition(" ")
        supervisor = Path(program).name.lower().startswith(
            "python"
        ) and arguments.lstrip().removeprefix("-B ").startswith(SCRIPT + " ")
        members[pid] = (fields[3], supervisor)
    return members


def active_member_states(groups: set[int], *, workers_only: bool = False) -> dict[int, str]:
    return {
        pid: state
        for pid, (state, supervisor) in group_members(groups).items()
        if pid != os.getpid() and (not workers_only or not supervisor)
    }


def active_members(groups: set[int], *, workers_only: bool = False) -> set[int]:
    return set(active_member_states(groups, workers_only=workers_only))


def signal_groups(groups: set[int], signum: int, *, workers_only: bool = False) -> None:
    members = group_members(groups)
    workers = {
        pid for pid, (_, supervisor) in members.items() if pid != os.getpid() and not supervisor
    }
    supervisors = {
        pid for pid, (_, supervisor) in members.items() if pid != os.getpid() and supervisor
    }
    # 锁持有者先接收退出请求并汇总子进程；强制回收先结束工作进程。
    if workers_only:
        targets = workers
    elif signum == signal.SIGKILL:
        targets = workers or supervisors
    else:
        targets = supervisors or workers
    for pid in targets:
        try:
            os.kill(pid, signum)
        except ProcessLookupError:
            pass
        except PermissionError:
            if pid in active_members(groups):
                raise


def descendant_processes(root: int) -> dict[int, int]:
    snapshot = subprocess.check_output(["ps", "-axo", "uid=,pid=,ppid=,pgid="], text=True)
    rows = [tuple(map(int, line.split())) for line in snapshot.splitlines() if line.strip()]
    descendants = {root}
    while True:
        expanded = descendants | {pid for _, pid, parent, _ in rows if parent in descendants}
        if expanded == descendants:
            break
        descendants = expanded
    return {
        pid: group for owner, pid, _, group in rows if owner == os.getuid() and pid in descendants
    }


def descendant_groups(root: int) -> set[int]:
    return set(descendant_processes(root).values())


def stop_process_tree(root: int, *, grace_seconds: float = 5) -> None:
    members = descendant_processes(root)
    groups = set(members.values())
    remaining = active_members(groups) & members.keys()
    deadline = time.monotonic() + grace_seconds
    forced = False
    while remaining:
        if not forced or time.monotonic() >= deadline:
            sig = signal.SIGKILL if forced else signal.SIGTERM
            for pid in remaining:
                try:
                    os.kill(pid, sig)
                except ProcessLookupError:
                    pass
            if forced:
                deadline = math.inf
            forced = True
        time.sleep(0.1)
        remaining = active_members(groups) & members.keys()


def stop_groups(
    groups: set[int],
    *,
    grace_seconds: float = 5,
    workers_only: bool = False,
    signum: int = signal.SIGTERM,
) -> None:
    if not active_members(groups, workers_only=workers_only):
        return
    signal_groups(groups, signum, workers_only=workers_only)
    deadline = time.monotonic() + grace_seconds
    forced = False
    announced = False
    while active_members(groups, workers_only=workers_only):
        if forced and not announced:
            states = active_member_states(groups, workers_only=workers_only)
            if states:
                print(
                    "[等待] 强制结束后仍有进程；保留工作流锁，等待系统完成回收："
                    + ", ".join(f"{pid} ({state})" for pid, state in sorted(states.items())),
                    file=sys.stderr,
                    flush=True,
                )
                announced = True
        if not forced and time.monotonic() >= deadline:
            signal_groups(groups, signal.SIGKILL, workers_only=workers_only)
            forced = True
        time.sleep(0.1)


def finish_process_group(group: int, *, grace_seconds: float = 5) -> bool:
    if not active_members({group}):
        return True
    stop_groups({group}, grace_seconds=grace_seconds)
    print("[失败] 前台任务结束后遗留进程，已完成回收。", file=sys.stderr)
    return False


def supervise(
    command: list[str],
    environment: dict,
    *,
    owns_process_group: bool,
    deadline: float,
    grace_seconds: float = 5 * 60,
    clock=time.monotonic,
) -> int:
    interrupted = None

    def interrupt(signum, _frame):
        nonlocal interrupted
        interrupted = signum

    previous = {
        signum: signal.signal(signum, interrupt) for signum in (signal.SIGINT, signal.SIGTERM)
    }
    process = None
    finished = False
    parent = os.getppid()
    try:
        process = subprocess.Popen(command, env=environment, start_new_session=owns_process_group)
        while True:
            if os.getppid() != parent and interrupted is None:
                interrupted = signal.SIGTERM
                print("[中断] 上级进程已退出，正在结束所属任务。", file=sys.stderr, flush=True)
            expired = clock() >= deadline
            if interrupted is not None or expired:
                if expired:
                    print("[超时] 工作流已达到执行额度，正在恢复与结束。", flush=True)
                group = process.pid if owns_process_group else os.getpgrp()
                children = descendant_groups(process.pid) - {group}
                signal_groups(children, signal.SIGTERM)
                stop_groups(
                    {group} | children,
                    grace_seconds=grace_seconds,
                    workers_only=not owns_process_group,
                    signum=interrupted or signal.SIGTERM,
                )
                process.wait()
                finished = True
                return 124 if expired else 128 + interrupted
            try:
                status = process.wait(timeout=0.1)
            except subprocess.TimeoutExpired:
                continue
            if interrupted is not None or os.getppid() != parent or clock() >= deadline:
                continue
            status = status if status >= 0 else 128 - status
            if owns_process_group and not finish_process_group(
                process.pid, grace_seconds=grace_seconds
            ):
                status = status or 1
            finished = True
            return status
    finally:
        if process is not None and not finished:
            group = process.pid if owns_process_group else os.getpgrp()
            children = descendant_groups(process.pid) - {group}
            signal_groups(children, signal.SIGTERM)
            stop_groups(
                {group} | children,
                grace_seconds=grace_seconds,
                workers_only=not owns_process_group,
                signum=interrupted or signal.SIGTERM,
            )
            process.wait()
        for signum, handler in previous.items():
            signal.signal(signum, handler)


def capture_command(command: list[str], *, cwd=None, timeout=60) -> subprocess.CompletedProcess:
    process = subprocess.Popen(
        command,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        try:
            output, error = process.communicate(timeout=timeout)
            status = process.returncode
        except subprocess.TimeoutExpired:
            stop_groups({process.pid} | descendant_groups(process.pid), grace_seconds=0)
            output, error = process.communicate()
            status = 124
            error += f"\n[超时] 命令达到 {timeout:g} 秒执行期限。\n"
        return subprocess.CompletedProcess(command, status, output, error)
    finally:
        if process.poll() is None:
            stop_groups({process.pid} | descendant_groups(process.pid), grace_seconds=0)
            process.wait()


def limit_ui_workflow(script_path: str, parameters: list[str]) -> int:
    from validation_policy import UI_WORKFLOW_TIMEOUT_SECONDS

    timeout = float(os.environ.get("BIT101_WORKFLOW_TIMEOUT_SECONDS", UI_WORKFLOW_TIMEOUT_SECONDS))
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("工作流额度需要有限正数。")
    timeout = min(timeout, UI_WORKFLOW_TIMEOUT_SECONDS)
    deadline = time.monotonic() + timeout
    inherited = float(os.environ.get("BIT101_WORKFLOW_DEADLINE", deadline))
    if not math.isfinite(inherited) or inherited <= 0:
        raise ValueError("工作流截止时间需要有限正数。")
    deadline = min(deadline, inherited)
    environment = dict(
        os.environ,
        BIT101_UI_WORKFLOW_LIMIT_HELD="1",
        BIT101_WORKFLOW_TIMEOUT_SECONDS=str(timeout),
        BIT101_WORKFLOW_DEADLINE=str(deadline),
    )
    script = Path(script_path)
    return supervise(
        ["zsh", "-c", script.read_text(), str(script), *parameters],
        environment,
        owns_process_group=True,
        deadline=deadline,
        grace_seconds=0,
    )


def _acquire_single_lock(lock_file, script_name: str, deadline: float) -> bool:
    announced = False
    while True:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            if not announced:
                print(
                    f"[等待] {script_name}：另一个项目任务正在运行，结束后自动继续。",
                    flush=True,
                )
                announced = True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                print("[超时] 当前任务排队等待超时；请在前一任务结束后重新运行。", flush=True)
                return False
            time.sleep(min(0.1, remaining))


def _acquire_locks_and_run(
    pairs: list[tuple[str, str]], script_path: str, params: list[str]
) -> int:
    timeout = float(os.environ.get("BIT101_WORKFLOW_TIMEOUT_SECONDS", 45 * 60))
    deadline = float(os.environ.get("BIT101_WORKFLOW_DEADLINE", time.monotonic() + timeout))
    if not math.isfinite(timeout) or timeout <= 0 or not math.isfinite(deadline):
        raise ValueError("工作流额度与截止时间需要有限正数。")
    script = Path(script_path)
    flags = {"BIT101_WORKFLOW_DEADLINE": str(deadline)}
    with ExitStack() as stack:
        for raw_path, flag in pairs:
            flags[flag] = "1"
            if os.environ.get(flag) == "1":
                continue
            lock_path = Path(raw_path)
            lock_path.parent.mkdir(parents=True, exist_ok=True)
            handle = stack.enter_context(lock_path.open("a"))
            if not _acquire_single_lock(handle, script.name, deadline):
                return 124
        owns_process_group = not any(
            os.environ.get(name) == "1"
            for name in ("BIT101_DEVICE_WORKFLOW_LOCK_HELD", "BIT101_EXTENDED_TESTS_LOCK_HELD")
        )
        environment = dict(os.environ, **flags)
        return supervise(
            ["zsh", "-c", script.read_text(), str(script), *params],
            environment,
            owns_process_group=owns_process_group,
            deadline=deadline,
        )


def main(arguments: list[str]) -> int:
    if arguments[:1] == ["limit-ui"]:
        return limit_ui_workflow(arguments[1], arguments[2:])
    if arguments[:1] == ["capture"]:
        result = capture_command(arguments[1:])
        sys.stdout.write(result.stdout)
        sys.stderr.write(result.stderr)
        return result.returncode
    if arguments[:1] == ["terminate-groups"]:
        stop_groups({int(value) for value in arguments[1:] if int(value) > 0})
        return 0
    if len(arguments) == 2 and arguments[0] == "finish-group":
        return 0 if finish_process_group(int(arguments[1])) else 1
    if arguments[:1] == ["acquire-locks"]:
        sep = arguments.index("--")
        flat = arguments[1:sep]
        pairs = [(flat[idx], flat[idx + 1]) for idx in range(0, len(flat), 2)]
        return _acquire_locks_and_run(pairs, arguments[sep + 1], arguments[sep + 2 :])
    lock_path, flag, script_path, *parameters = arguments
    return _acquire_locks_and_run([(lock_path, flag)], script_path, parameters)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
