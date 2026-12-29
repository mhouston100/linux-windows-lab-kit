"""Command line for the lab kit menu and for running stages without the screen."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

from labkit.config import LabConfig, ensure_saved_defaults, load_config, virtio_iso_block
from labkit.runner import run_script, stage_args
from labkit.stages import FINISH, marker_present, needs_finish, stage_by_number, stages_to_run, track_stages
from labkit.vms import load_vms, plan_build, reopen_stages, stages_to_reopen

ROOT = Path(__file__).resolve().parents[2]


# Terminals that draw 24-bit colour but whose TERM does not say so. Over SSH
# COLORTERM is not passed on, and Rich then falls back to 16 colours.
_TRUECOLOR_TERMS = ("alacritty", "foot", "ghostty", "kitty", "wezterm", "contour", "rio", "konsole", "-direct")


def _pick_color_system() -> None:
    """Set TEXTUAL_COLOR_SYSTEM before Textual loads, unless it is set already."""
    if os.environ.get("TEXTUAL_COLOR_SYSTEM") or os.environ.get("COLORTERM", "").lower() in ("truecolor", "24bit"):
        return
    term = os.environ.get("TERM", "")
    if any(name in term for name in _TRUECOLOR_TERMS):
        os.environ["TEXTUAL_COLOR_SYSTEM"] = "truecolor"
        return
    if term.endswith("256color"):
        return
    try:
        colors = int(subprocess.run(["tput", "colors"], capture_output=True, text=True, check=False).stdout.strip() or 0)
    except (OSError, ValueError):
        colors = 0
    if colors >= 256:
        os.environ["TEXTUAL_COLOR_SYSTEM"] = "256"


def _print_status(config: LabConfig) -> int:
    """The marker checklist stays in Bash. This only launches it."""
    env = os.environ.copy()
    env.update(config.cli_env())
    env["LAB_NONINTERACTIVE"] = "1"
    env["LAB_LOG_CAPTURE"] = "1"
    script = """
set -euo pipefail
source scripts/lib/config.sh
source scripts/lib/status.sh
load_config 0
print_checklist
lab_count_tasks
if [[ "$LAB_TODO_N" -eq 0 ]]; then
  printf 'status: ok (exit 0) — nothing outstanding\\n'
  exit 0
fi
printf 'status: incomplete (exit 1) — %s outstanding\\n' "$LAB_TODO_N" >&2
exit 1
"""
    result = subprocess.run(["bash", "-c", script], cwd=config.root, env=env, check=False)
    return result.returncode


def _run_blocking(config: LabConfig, jobs: list, forward: list[str], extra: dict[str, str] | None = None) -> int:
    blocked = virtio_iso_block(config)
    if blocked:
        print(blocked, file=sys.stderr)
        return 1

    def on_line(line: str) -> None:
        print(line, flush=True)

    for stage, args in jobs:
        if stage.number == FINISH.number:
            print("Applying the final state", flush=True)
        else:
            print(f"Starting stage {stage.number} — {stage.title}", flush=True)
        script = config.root / "scripts" / f"{stage.script}.sh"
        rc = run_script(config, script, args, on_line, lambda: False, extra or None)
        if rc != 0:
            print(f"status: failed (exit {rc})", file=sys.stderr)
            return rc
    return 0


def _plan(config: LabConfig, rebuild: set[str], rebuild_all: bool, extra: dict[str, str]) -> int:
    """Reopen the stages that missing or rebuilt VMs need. 0, or 1 to stop."""
    rows, error = load_vms(config)
    if not rows:
        if rebuild or rebuild_all:
            print(error or "The VM list could not be read.", file=sys.stderr)
            return 1
        if error and "LABKIT_SKIP_VM_QUERY" not in error:
            print(error + " Missing VMs are not detected.", file=sys.stderr)
        return 0
    known = {row.name for row in rows}
    unknown = sorted(rebuild - known)
    if unknown:
        print("Not lab VMs: " + ", ".join(unknown), file=sys.stderr)
        return 1
    if config.dc_name in rebuild and not rebuild_all:
        print(f"{config.dc_name} is only rebuilt with the whole lab: use --rebuild-all.", file=sys.stderr)
        return 1
    plan = plan_build(rows, rebuild, config.dc_name, rebuild_all=rebuild_all)
    if plan.dc_guard:
        others = ", ".join(row.name for row in rows if row.exists and row.name != config.dc_name)
        print(
            f"{config.dc_name} is missing, but {others} still exist and belong to the old domain. "
            "Use --rebuild-all to rebuild the whole lab, or restore the domain controller.",
            file=sys.stderr,
        )
        return 1
    for line in plan.summary():
        print(line, flush=True)
    reopen_stages(config, stages_to_reopen(plan))
    extra.update(plan.env())
    return 0


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    kit: str | None = None
    dest: str | None = None
    forward: list[str] = []
    extra: dict[str, str] = {}
    rebuild: set[str] = set()
    rebuild_all = False
    command = ""
    index = 0
    while index < len(args):
        item = args[index]
        if item in {"--kit", "--source"} and index + 1 < len(args):
            kit = args[index + 1]
            index += 2
            continue
        if item in {"--dest", "--destination"} and index + 1 < len(args):
            dest = args[index + 1]
            index += 2
            continue
        if item == "--rebuild" and index + 1 < len(args):
            rebuild.update(name for name in args[index + 1].replace(" ", "").split(",") if name)
            index += 2
            continue
        if item == "--rebuild-all":
            rebuild_all = True
            index += 1
            continue
        if item in {"--leave-off", "--leave-running"}:
            extra["LAB_CLI_FINAL_STATE"] = "off" if item == "--leave-off" else "on"
            index += 1
            continue
        if item in {"-h", "--help"}:
            print(
                "Usage: lab.sh [--kit ZIP] [--dest DIR] [--leave-off|--leave-running]\n"
                "              [--rebuild NAME[,NAME]] [--rebuild-all]\n"
                "              [menu|status|servers|clients|all|phase1|...|phase8]\n"
                "The menu is the Textual screen. Stages still run the Bash scripts.\n"
                "servers runs the server track (stages 1-5): extract, convert, create, check, snapshot.\n"
                "clients runs the client track (stages 6-8) once the servers are complete.\n"
                "all runs both. A run that starts the lab ends in LAB_FINAL_STATE (on by default);\n"
                "--leave-off stops it. Missing servers and every LAB_CLIENTS client are built.\n"
                "--rebuild deletes those VMs and builds them again (never the domain controller alone).\n"
                "--rebuild-all deletes every lab VM and builds the whole lab: a new domain."
            )
            return 0
        if item in {"menu", "status", "all", "servers", "clients"} or (item.startswith("phase") and item[5:].isdigit()):
            command = item
        else:
            forward.append(item)
        index += 1

    ensure_saved_defaults(ROOT)
    config = load_config(ROOT, kit=kit, dest=dest)
    if not command:
        command = "menu" if sys.stdin.isatty() and sys.stdout.isatty() else "status"

    if command == "status":
        return _print_status(config)
    if command == "menu":
        _pick_color_system()
        try:
            from labkit.app import LabApp
        except ImportError:
            print(
                "The menu needs Textual. From the repo root:\n"
                "  python3 -m venv .venv && .venv/bin/pip install -r requirements.txt",
                file=sys.stderr,
            )
            return 1
        app = LabApp(config, forward)
        app.run()
        return 0
    if command in {"all", "servers", "clients"} or command.startswith("phase"):
        if _plan(config, rebuild, rebuild_all, extra):
            return 1
    if command in {"all", "servers", "clients"}:
        track = None if command == "all" else command
        chosen, blocked = stages_to_run(config, track)
        if blocked:
            print(blocked, file=sys.stderr)
            return 1
        chosen_numbers = {stage.number for stage in chosen}
        for stage in track_stages(track):
            if stage.number not in chosen_numbers:
                print(f"Stage {stage.number} already done — skipped.")
        if not chosen:
            print("Nothing left to do.")
            return 0
        jobs = [(stage, stage_args(stage, forward, skip_smoke=True, parallel=config.parallel)) for stage in chosen]
        if needs_finish(chosen):
            jobs.append((FINISH, stage_args(FINISH, forward, skip_smoke=True)))
        rc = _run_blocking(config, jobs, forward, extra)
        if rc == 0 and all(marker_present(config, stage.checkpoint) for stage in track_stages(track)):
            print("status: ok (exit 0)")
        return rc
    number = int(command.removeprefix("phase"))
    stage = stage_by_number(number)
    reason = stage.block_reason(config)
    if reason:
        print(reason, file=sys.stderr)
        return 1
    jobs = [(stage, stage_args(stage, forward, skip_smoke=False, parallel=config.parallel))]
    if needs_finish([stage]):
        jobs.append((FINISH, stage_args(FINISH, forward, skip_smoke=False)))
    return _run_blocking(config, jobs, forward, extra)


if __name__ == "__main__":
    raise SystemExit(main())
