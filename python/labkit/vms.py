"""Per-VM state for the menu's VM grid, and what a run has to build.

scripts/lab-vms.sh asks the hypervisor about every lab VM. This module reads
its lines, then works out a build plan from them and the operator's choices:
missing servers are always built, clients are built when LAB_CLIENTS names
them, and an existing VM ticked in the grid is deleted and built again in
this run only. The domain controller is never rebuilt on its own.
"""

from __future__ import annotations

import os
import subprocess
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from labkit.config import LabConfig
from labkit.stages import STAGES, Stage

# States lab-vms.sh prints for a VM that is registered.
_PRESENT = {"running", "poweroff", "paused"}


@dataclass(frozen=True)
class VmRow:
    name: str
    kind: str  # server or client
    label: str
    state: str  # running, poweroff, paused, missing, unknown, or the hypervisor's word
    built: str  # ISO build time from the kit's records, or "-"
    disk_ready: bool  # the converted disk it is built from is on this machine
    wanted: bool  # servers always; clients when LAB_CLIENTS names them

    @property
    def exists(self) -> bool:
        return self.state != "missing"

    @property
    def is_client(self) -> bool:
        return self.kind == "client"

    def status_text(self) -> str:
        """Short state for the grid: state, and the build date when known."""
        state = {"poweroff": "off", "missing": "not built"}.get(self.state, self.state)
        if self.exists and self.built not in {"", "-"}:
            try:
                day = datetime.fromisoformat(self.built).strftime("%-d %b")
            except ValueError:
                day = self.built[:10]
            return f"{state} · {day}"
        return state


def parse_vm_lines(text: str) -> list[VmRow]:
    rows: list[VmRow] = []
    for line in text.splitlines():
        parts = line.split("\t")
        if len(parts) != 7 or parts[1] not in {"server", "client"}:
            continue
        name, kind, label, state, built, disk, wanted = parts
        rows.append(VmRow(name, kind, label, state, built, disk == "yes", wanted == "yes"))
    return rows


def load_vms(config: LabConfig, timeout: int = 90) -> tuple[list[VmRow], str]:
    """Rows from lab-vms.sh, or no rows and the reason it failed."""
    if os.environ.get("LABKIT_SKIP_VM_QUERY") == "1":
        return [], "The VM list was not read (LABKIT_SKIP_VM_QUERY)."
    script = config.root / "scripts" / "lab-vms.sh"
    env = os.environ.copy()
    env.update(config.cli_env())
    env["LAB_NONINTERACTIVE"] = "1"
    try:
        done = subprocess.run(
            ["bash", str(script)],
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            stdin=subprocess.DEVNULL,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return [], f"The VM list could not be read: {exc}"
    rows = parse_vm_lines(done.stdout)
    if done.returncode != 0 or not rows:
        reason = (done.stderr.strip().splitlines() or ["no output"])[-1]
        return [], f"The VM list could not be read: {reason}"
    return rows, ""


@dataclass
class BuildPlan:
    build: list[str] = field(default_factory=list)  # created in this run (missing or rebuilt)
    rebuild: list[str] = field(default_factory=list)  # existing VMs deleted first
    rebuild_all: bool = False
    dc_guard: bool = False  # DC missing while other lab VMs exist, and not rebuild_all
    needs_convert: bool = False  # a server to build has no converted disk here
    servers: bool = False  # server work: stages 3 onward run again
    clients: bool = False  # client work: the client stage runs again

    @property
    def empty(self) -> bool:
        return not self.build

    def env(self) -> dict[str, str]:
        extra: dict[str, str] = {}
        if self.rebuild:
            extra["LAB_REBUILD"] = ",".join(self.rebuild)
        if self.rebuild_all:
            extra["LAB_REBUILD_ALL"] = "1"
        return extra

    def summary(self) -> list[str]:
        lines: list[str] = []
        fresh = [name for name in self.build if name not in self.rebuild]
        if self.rebuild:
            lines.append("Deleted and built again: " + ", ".join(self.rebuild))
        if fresh:
            lines.append("Built: " + ", ".join(fresh))
        return lines


def plan_build(
    rows: list[VmRow],
    ticked: set[str],
    dc: str,
    rebuild_all: bool = False,
    clients: set[str] | None = None,
) -> BuildPlan:
    """What this run builds.

    ticked: existing VMs the operator ticked to rebuild. clients: the wanted
    clients, when they changed since the rows were read (the menu's grid).
    """
    if clients is not None:
        rows = [
            VmRow(r.name, r.kind, r.label, r.state, r.built, r.disk_ready, r.name in clients) if r.is_client else r
            for r in rows
        ]
    plan = BuildPlan(rebuild_all=rebuild_all)
    by_name = {row.name: row for row in rows}
    dc_row = by_name.get(dc)
    others_exist = any(row.exists for row in rows if row.name != dc)
    if dc_row is not None and not dc_row.exists and others_exist and not rebuild_all:
        plan.dc_guard = True
        return plan
    for row in rows:
        if rebuild_all:
            if row.exists:
                plan.rebuild.append(row.name)
                plan.build.append(row.name)
            elif not row.is_client or row.wanted:
                plan.build.append(row.name)
            continue
        if row.exists:
            if row.name in ticked and row.name != dc and row.state in _PRESENT:
                plan.rebuild.append(row.name)
                plan.build.append(row.name)
        elif row.state == "missing" and (not row.is_client or row.wanted):
            plan.build.append(row.name)
    for name in plan.build:
        row = by_name[name]
        if row.is_client:
            plan.clients = True
        else:
            plan.servers = True
            if not row.disk_ready:
                plan.needs_convert = True
    if plan.rebuild_all and any(by_name[name].is_client for name in plan.rebuild):
        plan.servers = True
    return plan


def stages_to_reopen(plan: BuildPlan) -> list[Stage]:
    """Stages whose markers are cleared so the run does this plan's work.

    Conversion skips disks that are already there, and creation skips VMs that
    exist, so running these again only touches the VMs in the plan.
    """
    numbers: set[int] = set()
    if plan.servers:
        # Create, check and snapshot again; the client track waits on that.
        numbers.update(stage.number for stage in STAGES if stage.track == "servers" and stage.number >= 3)
        if plan.needs_convert:
            numbers.add(2)
    if plan.clients:
        numbers.update(stage.number for stage in STAGES if stage.track == "clients")
    return [stage for stage in STAGES if stage.number in numbers]


def reopen_stages(config: LabConfig, stages: list[Stage]) -> list[Path]:
    """Remove the markers of these stages. Returns the files removed."""
    removed: list[Path] = []
    for stage in stages:
        for marker in stage.markers:
            path = config.markers_dir / marker
            if path.is_file():
                path.unlink()
                removed.append(path)
    return removed


def _tsv_rows(path: Path) -> list[list[str]]:
    if not path.is_file():
        return []
    rows: list[list[str]] = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if parts[0] == "name":
            continue
        rows.append(parts)
    return rows


def lab_vm_list(root: Path) -> list[tuple[str, str, str]]:
    """(name, kind, label) for every lab VM on paper: topology servers, then clients."""
    vms = [(parts[0], "server", parts[0]) for parts in _tsv_rows(root / "config" / "topology.tsv")]
    for parts in _tsv_rows(root / "config" / "clients.tsv"):
        label = parts[2] if len(parts) > 2 and parts[2] else parts[0]
        vms.append((parts[0], "client", label))
    return vms


def unknown_rows(root: Path, clients: tuple[str, ...]) -> list[VmRow]:
    """Rows before (or without) a hypervisor answer: state unknown."""
    return [
        VmRow(name, kind, label, "unknown", "-", False, kind == "server" or name in clients)
        for name, kind, label in lab_vm_list(root)
    ]
