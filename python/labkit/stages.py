"""Stage list shared by the menu and the command-line runner."""

from __future__ import annotations

import re
from dataclasses import dataclass

from labkit.config import LabConfig

_PERCENT = re.compile(r"([0-9]{1,3})(?:\.[0-9]+)?%")


@dataclass(frozen=True)
class Stage:
    number: int
    script: str
    title: str
    checkpoint: str
    requires: str | None
    markers: tuple[str, ...]
    needs_sudo: bool = False
    track: str = "servers"

    def block_reason(self, config: LabConfig) -> str:
        if self.requires and not marker_present(config, self.requires):
            if self.requires == "servers-complete.ok":
                return "The client track needs the servers complete. Finish the server track (stages 1-5) first."
            return f"{self.title} is blocked. Finish the stage it depends on first."
        return ""


# Two tracks. The server track (1-5) ends with every server built, checked
# and snapshotted: the servers are complete. The client track (6-8) needs that
# and only builds clients: their disk, the VMs, then their snapshots.
STAGES: tuple[Stage, ...] = (
    Stage(1, "phase1", "Extract the kit", "phase1.ok", None,
          ("zip.done", "zpaq.done", "setup.done", "organize.done", "phase1.ok")),
    Stage(2, "phase2", "Convert server disks", "phase2.ok", "phase1.ok",
          ("convert.done", "phase2.ok")),
    Stage(3, "phase3", "Create servers", "phase3.ok", "phase2.ok",
          ("create-vms.done", "phase3.ok"), needs_sudo=True),
    Stage(4, "phase4", "Start and check servers", "servers-checked.ok", "phase3.ok",
          ("servers-started.done", "servers-checked.ok"), needs_sudo=True),
    Stage(5, "phase5", "Snapshot servers", "servers-complete.ok", "servers-checked.ok",
          ("servers-complete.ok",)),
    Stage(6, "phase6", "Client disk", "client-disk.ok", "servers-complete.ok",
          ("client-extract.done", "client-convert.done", "client-disk.ok"), track="clients"),
    Stage(7, "phase7", "Build clients", "clients-built.ok", "client-disk.ok",
          ("clients-built.ok",), needs_sudo=True, track="clients"),
    Stage(8, "phase8", "Snapshot clients", "clients-complete.ok", "clients-built.ok",
          ("clients-complete.ok",), track="clients"),
)

TRACKS = ("servers", "clients")


# The last step of a run that started the lab (stage 4 on): leave it in LAB_FINAL_STATE.
FINISH = Stage(99, "lab-finish", "Final state", "", None, ())


def needs_finish(stages: list[Stage]) -> bool:
    """True when the run starts the lab, so its final state has to be applied."""
    return any(stage.number >= 4 and stage.number != FINISH.number for stage in stages)


def stage_needs_sudo(stage: Stage, hypervisor: str) -> bool:
    """True when the stage mounts a guest disk on this machine.

    VirtualBox mounts the disks in stages 3 and 4 (the first start). Proxmox
    and libvirt plant the guest agent while they create the guests. Every
    backend plants a client's disk in stage 7.
    """
    if hypervisor in {"proxmox", "libvirt"}:
        return stage.number in {3, 7}
    return stage.needs_sudo


def track_stages(track: str | None = None) -> tuple[Stage, ...]:
    """The stages of one track, or every stage."""
    if track is None:
        return STAGES
    return tuple(stage for stage in STAGES if stage.track == track)


def stages_to_run(config: LabConfig, track: str | None = None) -> tuple[list[Stage], str]:
    """Stages Run all (or one track) should start, in order.

    A later stage that is only waiting on an earlier one is included.
    The message is set when the first remaining stage cannot start.
    """
    chosen: list[Stage] = []
    for stage in track_stages(track):
        if stage_state(config, stage) == "done":
            continue
        reason = stage.block_reason(config)
        if reason and not chosen:
            return [], reason
        chosen.append(stage)
    return chosen, ""


def next_stage(config: LabConfig, track: str | None = None) -> Stage | None:
    """The first stage that has not finished. Stage 1 when nothing has run."""
    for stage in track_stages(track):
        if stage_state(config, stage) != "done":
            return stage
    return None


def stage_by_number(number: int) -> Stage:
    for stage in STAGES:
        if stage.number == number:
            return stage
    raise KeyError(number)


def marker_present(config: LabConfig, name: str) -> bool:
    return (config.markers_dir / name).is_file()


def stage_state(config: LabConfig, stage: Stage, running: int | None = None) -> str:
    if marker_present(config, stage.checkpoint):
        return "done"
    if running == stage.number:
        return "running"
    if stage.block_reason(config):
        return "blocked"
    return "ready"


def stage_percent(config: LabConfig, stage: Stage, running: int | None = None, live: int | None = None) -> int:
    state = stage_state(config, stage, running)
    if state == "done":
        return 100
    if state == "blocked":
        return 0
    have = sum(1 for name in stage.markers if marker_present(config, name))
    total = len(stage.markers) or 1
    percent = have * 100 // total
    if running == stage.number and live is not None and live > percent:
        percent = live
    if running == stage.number and percent == 0:
        percent = 3
    if running == stage.number and percent >= 100:
        percent = 99
    return percent


def note_progress(line: str) -> int | None:
    match = _PERCENT.search(line)
    if not match:
        return None
    value = int(match.group(1))
    return 100 if value > 100 else value
