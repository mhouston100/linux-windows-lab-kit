"""Config quoting, stage progress, and percent parsing. No Textual and no lab run."""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import threading
import time
import asyncio
import unittest
from pathlib import Path

from labkit.clipboard import read_clipboard, write_clipboard
from labkit.config import LabConfig, ensure_saved_defaults, example_defaults, load_config, parse_env, write_keys
from labkit.runner import run_script, stage_args
from labkit.stages import STAGES, next_stage, note_progress, stage_percent, stage_state, stages_to_run
from labkit.stages import Stage
from labkit.sudo_auth import start_mount_helper
from labkit.vms import BuildPlan, VmRow, parse_vm_lines, plan_build, reopen_stages, stages_to_reopen

# Menu tests must never ask a real hypervisor about the operator's VMs.
os.environ["LABKIT_SKIP_VM_QUERY"] = "1"


class EnvTests(unittest.TestCase):
    def test_round_trip_keeps_password_and_comments(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            example = root / "example.env"
            example.write_text("# keep me\nLAB_DOMAIN=Corp\nLAB_ADMIN_PASSWORD=\n", encoding="utf-8")
            target = root / "lab.env"
            write_keys(target, example, {"LAB_DOMAIN": "Lab", "LAB_ADMIN_PASSWORD": "p@ss w/ord"})
            text = target.read_text(encoding="utf-8")
            self.assertIn("# keep me", text)
            values = parse_env(text)
            self.assertEqual(values["LAB_DOMAIN"], "Lab")
            self.assertEqual(values["LAB_ADMIN_PASSWORD"], "p@ss w/ord")
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertEqual(text.count("LAB_DOMAIN="), 1)

    def test_load_uses_dest_override(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            (config_dir / "lab.env").write_text("VM_ROOT=/virtualmachines\nLAB_DOMAIN=Corp\n", encoding="utf-8")
            loaded = load_config(root, dest="/tmp/lab-dest")
            self.assertEqual(loaded.work_dir, Path("/tmp/lab-dest"))
            self.assertEqual(loaded.vm_root, Path("/tmp/lab-dest"))
            self.assertEqual(loaded.tmp_dir, Path("/tmp/lab-dest/tmp"))
            self.assertEqual(loaded.source_dir, Path("/tmp/lab-dest/source"))

    def test_work_directory_stays_apart_from_the_vm_directory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            (config_dir / "lab.env").write_text(
                "LAB_WORK_DIR=/data/work\nVM_ROOT=/data/vms\n",
                encoding="utf-8",
            )
            loaded = load_config(root)
            self.assertEqual(loaded.work_dir, Path("/data/work"))
            self.assertEqual(loaded.source_dir, Path("/data/work/source"))
            self.assertEqual(loaded.tmp_dir, Path("/data/work/tmp"))
            self.assertEqual(loaded.vm_root, Path("/data/vms"))

    def test_guest_additions_iso_uses_the_saved_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            (config_dir / "lab.env").write_text(
                "VBOX_GUEST_ADDITIONS_ISO=/opt/custom/VBoxGuestAdditions.iso\n",
                encoding="utf-8",
            )
            loaded = load_config(root)
            self.assertEqual(loaded.guest_additions_iso, "/opt/custom/VBoxGuestAdditions.iso")

    def test_first_start_writes_missing_defaults_and_keeps_saved_lines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            example = config_dir / "lab.env.example"
            example.write_text(
                "# bridges\n"
                "PVE_NODE=pve\n"
                "PVE_BRIDGE=vmbr1\n"
                "PVE_INTERNET_BRIDGE=vmbr0\n"
                "LAB_ADMIN_PASSWORD=\n"
                "# PVE_TOKEN_SECRET=\n",
                encoding="utf-8",
            )
            env_file = config_dir / "lab.env"
            env_file.write_text(
                "# local\nPVE_NODE=proxmox01\nPVE_TOKEN_SECRET=kept-secret\n",
                encoding="utf-8",
            )
            ensure_saved_defaults(root)
            text = env_file.read_text(encoding="utf-8")
            values = parse_env(text)
            self.assertEqual(values["PVE_NODE"], "proxmox01")
            self.assertEqual(values["PVE_BRIDGE"], "vmbr1")
            self.assertEqual(values["PVE_INTERNET_BRIDGE"], "vmbr0")
            self.assertEqual(values["PVE_TOKEN_SECRET"], "kept-secret")
            self.assertNotIn("LAB_ADMIN_PASSWORD", values)
            self.assertIn("# local", text)
            self.assertEqual(text.count("PVE_BRIDGE="), 1)
            ensure_saved_defaults(root)
            self.assertEqual(env_file.read_text(encoding="utf-8"), text)

    def test_example_defaults_include_the_bridges_and_skip_secrets(self) -> None:
        example = Path(__file__).resolve().parents[2] / "config" / "lab.env.example"
        defaults = example_defaults(example)
        self.assertEqual(defaults["PVE_BRIDGE"], "vmbr1")
        self.assertEqual(defaults["PVE_INTERNET_BRIDGE"], "vmbr0")
        self.assertEqual(defaults["PVE_TOKEN_ID"], "root@pam!root")
        self.assertNotIn("PVE_TOKEN_SECRET", defaults)
        self.assertNotIn("PVE_API_HOST", defaults)
        self.assertNotIn("LAB_ADMIN_PASSWORD", defaults)


class StageTests(unittest.TestCase):
    def test_percent_uses_the_whole_number_before_the_dot(self) -> None:
        self.assertEqual(note_progress("convert 59.10%"), 59)
        self.assertEqual(note_progress("done 100%"), 100)
        self.assertIsNone(note_progress("no percent here"))

    def test_blocked_stage_stays_at_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            loaded = load_config(root, dest=str(root / "dest"))
            stage = Stage(2, "phase2", "Convert disks", "phase2.ok", "phase1.ok", ("convert.done", "phase2.ok"))
            self.assertEqual(stage_state(loaded, stage), "blocked")
            self.assertEqual(stage_percent(loaded, stage), 0)
            loaded.markers_dir.mkdir(parents=True)
            (loaded.markers_dir / "phase1.ok").write_text("ok\n", encoding="utf-8")
            self.assertEqual(stage_state(loaded, stage), "ready")

    def test_run_all_starts_extract_before_convert_is_unblocked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            loaded = load_config(root, dest=str(root / "dest"))
            chosen, blocked = stages_to_run(loaded)
            self.assertEqual(blocked, "")
            self.assertEqual([stage.number for stage in chosen], [1, 2, 3, 4, 5, 6, 7, 8])
            servers, _ = stages_to_run(loaded, "servers")
            self.assertEqual([stage.number for stage in servers], [1, 2, 3, 4, 5])
            # The client track waits for the servers to be complete.
            clients, why = stages_to_run(loaded, "clients")
            self.assertEqual(clients, [])
            self.assertIn("servers complete", why)
            loaded.markers_dir.mkdir(parents=True)
            (loaded.markers_dir / "servers-complete.ok").write_text("ok\n", encoding="utf-8")
            clients, why = stages_to_run(loaded, "clients")
            self.assertEqual([stage.number for stage in clients], [6, 7, 8])

    def test_next_stage_starts_at_one_and_moves_forward(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            loaded = load_config(root, dest=str(root / "dest"))
            self.assertEqual(next_stage(loaded).number, 1)
            loaded.markers_dir.mkdir(parents=True)
            (loaded.markers_dir / "phase1.ok").write_text("ok\n", encoding="utf-8")
            self.assertEqual(next_stage(loaded).number, 2)


class RunnerTests(unittest.TestCase):
    def test_reads_percent_lines_without_waiting_for_the_screen(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "stage.sh"
            script.write_text("#!/bin/bash\nprintf 'work 59.10%%\\n'\nexit 0\n", encoding="utf-8")
            script.chmod(0o755)
            config = LabConfig(
                root=root,
                source_dir=root / "source",
                tmp_dir=root / "tmp",
                vm_root=root,
                lab_zip_path=root / "kit.zip",
                hypervisor="virtualbox",
                lab_prefix="HYD",
                lab_network_name="CorpNet",
            )
            lines: list[str] = []
            rc = run_script(config, script, [], lines.append, lambda: False)
            self.assertEqual(rc, 0)
            self.assertEqual(lines, ["work 59.10%"])
            self.assertEqual(note_progress(lines[0]), 59)

    def test_cancel_stops_a_quiet_script(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "stage.sh"
            script.write_text("#!/bin/bash\nsleep 30\n", encoding="utf-8")
            script.chmod(0o755)
            config = LabConfig(
                root=root,
                source_dir=root / "source",
                tmp_dir=root / "tmp",
                vm_root=root,
                lab_zip_path=root / "kit.zip",
                hypervisor="virtualbox",
                lab_prefix="HYD",
                lab_network_name="CorpNet",
            )
            cancel = threading.Event()

            def later() -> None:
                time.sleep(0.3)
                cancel.set()

            threading.Thread(target=later, daemon=True).start()
            started = time.monotonic()
            rc = run_script(config, script, [], lambda _line: None, cancel.is_set)
            self.assertEqual(rc, 130)
            self.assertLess(time.monotonic() - started, 5)


class SudoTests(unittest.TestCase):
    def _fake_sudo(self, root: Path, expected: str) -> Path:
        argv_path = root / "argv"
        stdin_path = root / "stdin"
        fake = root / "sudo"
        fake.write_text(
            "#!/bin/bash\n"
            f"printf '%s\\n' \"$@\" > {argv_path}\n"
            f"cat > {stdin_path}\n"
            f"cmp -s {stdin_path} <(printf '%s\\n' '{expected}') || exit 1\n"
            "dir=\n"
            "prev=\n"
            "for arg in \"$@\"; do\n"
            "  if [[ \"$prev\" == \"--root-helper\" ]]; then dir=\"$arg\"; fi\n"
            "  prev=\"$arg\"\n"
            "done\n"
            "printf '%s\\n' \"$$\" > \"$dir/helper.pid\"\n"
            "while [[ -f \"$dir/run\" ]]; do sleep 0.05; done\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        return fake

    def test_password_starts_helper_and_is_not_an_argument(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake = self._fake_sudo(root, "s3cret")
            helper = start_mount_helper(root / "guest-additions.sh", "s3cret", sudo_bin=str(fake))
            self.assertIsNotNone(helper)
            assert helper is not None
            self.assertNotIn("s3cret", (root / "argv").read_text(encoding="utf-8"))
            self.assertEqual((root / "stdin").read_text(encoding="utf-8"), "s3cret\n")
            self.assertEqual(helper.env["GA_PRIV_HOLD"], "1")
            self.assertTrue((helper.directory / "helper.pid").is_file())
            helper.stop()
            self.assertFalse(helper.directory.exists())

    def test_rejected_password_starts_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake = self._fake_sudo(root, "other")
            self.assertIsNone(start_mount_helper(root / "guest-additions.sh", "s3cret", sudo_bin=str(fake)))

    def test_newline_password_is_not_sent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            marker = root / "ran"
            fake = root / "sudo"
            fake.write_text(f"#!/bin/bash\ntouch {marker}\nexit 0\n", encoding="utf-8")
            fake.chmod(0o755)
            self.assertIsNone(start_mount_helper(root / "unused.sh", "bad\npassword", sudo_bin=str(fake)))
            self.assertFalse(marker.exists())


class ParallelTests(unittest.TestCase):
    def test_missing_setting_means_parallel_and_zero_turns_it_off(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            env = config_dir / "lab.env"
            env.write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            self.assertTrue(load_config(root).parallel)
            env.write_text("LAB_PARALLEL=0\n", encoding="utf-8")
            self.assertFalse(load_config(root).parallel)

    def test_convert_stage_gets_one_parallel_flag(self) -> None:
        stage = next(item for item in STAGES if item.number == 2)
        self.assertIn("--parallel", stage_args(stage, [], skip_smoke=False, parallel=True))
        self.assertIn("--no-parallel", stage_args(stage, [], skip_smoke=False, parallel=False))
        args = stage_args(stage, ["--no-parallel"], skip_smoke=False, parallel=True)
        self.assertNotIn("--parallel", args)
        self.assertEqual(args.count("--no-parallel"), 1)

    def test_phase2_accepts_the_parallel_flag(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        script = repo / "scripts" / "phase2.sh"
        for flag in ("--parallel", "--no-parallel"):
            completed = subprocess.run(
                ["bash", str(script), flag, "-h"],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            output = completed.stdout + completed.stderr
            self.assertEqual(completed.returncode, 0, output)
            self.assertNotIn("Unknown option", output)
            self.assertIn(flag, output)

    def test_virtualbox_is_first_and_its_fields_are_locked(self) -> None:
        from labkit.config import hypervisor_fields, ordered_hypervisors

        names = ordered_hypervisors(Path(__file__).resolve().parents[2])
        self.assertEqual(names[0], "virtualbox")
        fields = {field.key: field for field in hypervisor_fields("virtualbox", "/virtualmachines")}
        self.assertEqual(fields["disk-format"].value, "VDI")
        self.assertFalse(fields["disk-format"].editable)
        self.assertTrue(fields["ga-iso"].editable)
        self.assertTrue(fields["ga-iso"].value)
        self.assertEqual(fields["vm-dir"].value, "/virtualmachines")
        self.assertTrue(fields["vm-dir"].editable)
        self.assertIn("proxmox", names)
        self.assertIn("libvirt", names)
        libvirt = {field.key: field for field in hypervisor_fields("libvirt", "/virtualmachines")}
        self.assertEqual(libvirt["disk-format"].value, "qcow2")
        self.assertFalse(libvirt["disk-format"].editable)
        self.assertEqual(libvirt["uri"].value, "qemu:///system")
        self.assertTrue(libvirt["uri"].editable)
        self.assertEqual(libvirt["vm-dir"].value, "/virtualmachines")
        self.assertTrue(libvirt["virtio-iso"].editable)
        proxmox = {field.key: field for field in hypervisor_fields("proxmox")}
        self.assertEqual(proxmox["disk-format"].value, "qcow2")
        self.assertFalse(proxmox["disk-format"].editable)
        self.assertTrue(proxmox["api-host"].editable)
        self.assertEqual(proxmox["api-host"].value, "")
        self.assertEqual(proxmox["node"].value, "pve")
        self.assertEqual(proxmox["import-storage"].value, "local")
        self.assertEqual(proxmox["storage"].label, "Disk storage")
        self.assertEqual(proxmox["storage"].value, "local-lvm")
        self.assertEqual(proxmox["bridge"].value, "vmbr1")
        self.assertEqual(proxmox["internet-bridge"].value, "vmbr0")
        self.assertEqual(proxmox["token-id"].value, "root@pam!root")
        self.assertTrue(proxmox["token-id"].editable)
        self.assertTrue(proxmox["token-secret"].secret)
        self.assertEqual(proxmox["token-secret"].value, "")
        self.assertEqual(proxmox["virtio-iso"].value, "")
        self.assertTrue(proxmox["virtio-iso"].editable)

class CheckboxTests(unittest.IsolatedAsyncioTestCase):
    async def test_checkbox_starts_on_and_saves_when_cleared(self) -> None:
        from textual.widgets import Checkbox

        from labkit.app import LabApp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            env = config_dir / "lab.env"
            example = config_dir / "lab.env.example"
            env.write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            example.write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            app = LabApp(load_config(root), [])
            async with app.run_test(size=(120, 48)) as pilot:
                from textual.widgets import Input

                box = app.query_one("#parallel", Checkbox)
                self.assertTrue(box.value)
                self.assertIn("Parallel", str(box.render()))
                self.assertGreater(box.size.height, 0)
                self.assertLess(box.region.y, app.query_one("#actions").region.y)
                self.assertEqual(len(app.query("#settings")), 0)
                self.assertEqual(len(app.query("#stage-1")), 0)
                disk = app.query_one("#hv-disk-format", Input)
                self.assertTrue(disk.disabled)
                self.assertEqual(disk.value, "VDI")
                self.assertEqual(app.query_one("#platform-virtualbox").variant, "primary")
                await pilot.click("#parallel")
                await pilot.pause(0.2)
                self.assertFalse(app.cfg.parallel)
                self.assertIn("LAB_PARALLEL=0", env.read_text(encoding="utf-8"))

    async def test_run_next_starts_stage_one(self) -> None:
        from textual.widgets import Input

        from labkit import app as app_module
        from labkit.app import LabApp

        calls: list[str] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            (config_dir / "lab.env").write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            (config_dir / "lab.env.example").write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(load_config(root, dest=str(root / "dest")), [])
                async with app.run_test(size=(120, 48)) as pilot:
                    self.assertEqual(str(app.query_one("#run-next").label), "Run next (1)")
                    work = app.query_one("#work", Input)
                    disk = app.query_one("#hv-disk-format", Input)
                    vm_dir = app.query_one("#hv-vm-dir", Input)
                    iso = app.query_one("#hv-ga-iso", Input)
                    self.assertEqual(work.styles.border.left[0], "tall")
                    self.assertEqual(vm_dir.styles.border.left[0], "tall")
                    self.assertEqual(iso.styles.border.left[0], "tall")
                    self.assertFalse(vm_dir.disabled)
                    self.assertFalse(iso.disabled)
                    self.assertTrue(iso.value)
                    self.assertEqual(disk.styles.border.left[0], "")
                    await pilot.click("#run-next")
                    await pilot.pause(0.5)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, ["phase1.sh"])


_FINGERPRINT = ":".join(["AB"] * 32)


def _proxmox_env(work: Path) -> str:
    iso = work.parent / "virtio-win.iso"
    iso.write_bytes(b"iso")
    return (
        "HYPERVISOR=proxmox\n"
        f"LAB_WORK_DIR={work}\n"
        "PVE_API_HOST=pve.example:8006\n"
        f"PVE_TLS_FINGERPRINT={_FINGERPRINT}\n"
        "PVE_NODE=pve\n"
        "PVE_STORAGE=local\n"
        "PVE_BRIDGE=vmbr0\n"
        "PVE_INTERNET_BRIDGE=vmbr1\n"
        "PVE_TOKEN_ID=labkit@pve!labkit\n"
        "PVE_TOKEN_SECRET=test-secret-value\n"
        f"PVE_VIRTIO_ISO={iso}\n"
    )


class ProxmoxConfigTests(unittest.TestCase):
    def test_settings_round_trip_and_the_secret_stays_out_of_the_summary(self) -> None:
        from labkit.config import load_config, missing_proxmox_settings

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            (root / "config" / "lab.env").write_text(_proxmox_env(root / "work"), encoding="utf-8")
            loaded = load_config(root)
            self.assertEqual(loaded.hypervisor, "proxmox")
            self.assertEqual(loaded.pve_api_host, "pve.example:8006")
            self.assertEqual(loaded.pve_token_secret, "test-secret-value")
            self.assertEqual(missing_proxmox_settings(loaded), [])
            summary = "\n".join(loaded.summary_lines())
            self.assertIn("pve.example:8006", summary)
            self.assertNotIn("test-secret-value", summary)
            loaded.pve_token_secret = ""
            self.assertIn("token secret", missing_proxmox_settings(loaded))

    def test_a_proxmox_run_stops_until_the_virtio_iso_exists(self) -> None:
        from labkit.config import load_config, virtio_iso_block

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            env = _proxmox_env(root / "work")
            (root / "config" / "lab.env").write_text(env, encoding="utf-8")
            loaded = load_config(root)
            self.assertEqual(virtio_iso_block(loaded), "")
            loaded.pve_virtio_iso = ""
            self.assertIn("The run has not started.", virtio_iso_block(loaded))
            loaded.pve_virtio_iso = str(root / "missing.iso")
            self.assertIn("was not found", virtio_iso_block(loaded))

    def test_missing_proxmox_keys_use_the_root_token(self) -> None:
        from labkit.config import load_config

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            (root / "config" / "lab.env").write_text("HYPERVISOR=proxmox\n", encoding="utf-8")
            loaded = load_config(root)
            self.assertEqual(loaded.pve_node, "pve")
            self.assertEqual(loaded.pve_import_storage, "local")
            self.assertEqual(loaded.pve_storage, "local-lvm")
            self.assertFalse(loaded.pve_keep_imports)
            self.assertEqual(loaded.pve_bridge, "vmbr1")
            self.assertEqual(loaded.pve_internet_bridge, "vmbr0")
            self.assertEqual(loaded.pve_token_id, "root@pam!root")
            self.assertEqual(loaded.pve_ssh_user, "root")
            self.assertEqual(loaded.pve_ssh_host, "")
            self.assertEqual(loaded.pve_ssh_port, "22")
            self.assertEqual(loaded.pve_ssh_identity, "")
            self.assertEqual(loaded.pve_api_host, "")
            self.assertEqual(loaded.pve_token_secret, "")
            (root / "config" / "lab.env").write_text(
                "PVE_NODE=node2\nPVE_TOKEN_ID=other@pve!other\n",
                encoding="utf-8",
            )
            overridden = load_config(root)
            self.assertEqual(overridden.pve_node, "node2")
            self.assertEqual(overridden.pve_token_id, "other@pve!other")
            self.assertEqual(overridden.pve_storage, "local-lvm")
            self.assertEqual(overridden.pve_import_storage, "local")
            overridden.pve_api_host = "pve.example:8006"
            overridden.pve_token_secret = "test-secret-value"
            overridden.pve_tls_fingerprint = ""
            from labkit.config import missing_proxmox_settings
            self.assertNotIn("TLS fingerprint", missing_proxmox_settings(overridden))


class ProxmoxApiTests(unittest.TestCase):
    def _fakes(self, root: Path) -> Path:
        bin_dir = root / "bin"
        bin_dir.mkdir()
        openssl = bin_dir / "openssl"
        openssl.write_text(
            "#!/bin/bash\n"
            "if [[ \"$1\" == s_client ]]; then printf 'cert\\n'; exit 0; fi\n"
            "if [[ \"$1\" == x509 && \"$*\" == *fingerprint* ]]; then\n"
            "  printf 'sha256 Fingerprint=%s\\n' \"$FAKE_PVE_FINGERPRINT\"\n"
            "  exit 0\n"
            "fi\n"
            "if [[ \"$1\" == x509 ]]; then printf 'pem\\n'; exit 0; fi\n"
            "exit 1\n",
            encoding="utf-8",
        )
        curl = bin_dir / "curl"
        curl.write_text(
            "#!/bin/bash\n"
            "log=\"${FAKE_PVE_LOG:?}\"\n"
            "printf 'ARGV' >>\"$log\"\n"
            "for arg in \"$@\"; do printf ' %s' \"$arg\" >>\"$log\"; done\n"
            "printf '\\n' >>\"$log\"\n"
            "for arg in \"$@\"; do\n"
            "  if [[ \"$arg\" == *\"$FAKE_PVE_SECRET\"* ]]; then printf 'SECRET-IN-ARGV\\n' >>\"$log\"; fi\n"
            "done\n"
            "cfg=\"\"; out=\"\"\n"
            "args=(\"$@\")\n"
            "i=0\n"
            "while [[ $i -lt ${#args[@]} ]]; do\n"
            "  case \"${args[$i]}\" in\n"
            "    --config) i=$((i+1)); cfg=\"${args[$i]}\" ;;\n"
            "    --output) i=$((i+1)); out=\"${args[$i]}\" ;;\n"
            "    --data) i=$((i+1)); printf 'DATA %s\\n' \"${args[$i]}\" >>\"$log\" ;;\n"
            "    --form|--form-string) i=$((i+1)); printf 'FORM %s\\n' \"${args[$i]}\" >>\"$log\" ;;\n"
            "  esac\n"
            "  i=$((i+1))\n"
            "done\n"
            "method=GET\n"
            "url=\"\"\n"
            "if [[ -n \"$cfg\" ]]; then\n"
            "  if grep -q \"PVEAPIToken=.*${FAKE_PVE_SECRET}\" \"$cfg\"; then printf 'SECRET-IN-CONFIG\\n' >>\"$log\"; fi\n"
            "  if grep -q '^insecure$' \"$cfg\"; then printf 'INSECURE\\n' >>\"$log\"; fi\n"
            "  if grep -q '^cacert ' \"$cfg\"; then printf 'CACERT\\n' >>\"$log\"; fi\n"
            "  parsed=\"$(python3 -c 'import sys\n"
            "method, url = \"GET\", \"\"\n"
            "for line in open(sys.argv[1], encoding=\"utf-8\"):\n"
            "    if line.startswith(\"request = \\\"\"):\n"
            "        method = line.split(\"\\\"\")[1]\n"
            "    if line.startswith(\"url = \\\"\"):\n"
            "        url = line.split(\"\\\"\")[1]\n"
            "print(method)\n"
            "print(url)' \"$cfg\")\"\n"
            "  method=\"${parsed%%$'\\n'*}\"\n"
            "  url=\"${parsed#*$'\\n'}\"\n"
            "fi\n"
            "body='{\"data\":[]}'\n"
            "code=200\n"
            "if [[ \"$url\" == *\"/tasks/\"* ]]; then\n"
            "  body='{\"data\":{\"status\":\"stopped\",\"exitstatus\":\"OK\"}}'\n"
            "elif [[ \"$url\" == *\"/cluster/resources\"* ]]; then\n"
            "  if [[ \"${FAKE_PVE_MODE:-empty}\" == present ]]; then\n"
            "    body='{\"data\":[{\"type\":\"qemu\",\"vmid\":9101,\"name\":\"HYD-DC1\",\"node\":\"pve\",\"status\":\"stopped\"},{\"type\":\"qemu\",\"vmid\":9102,\"name\":\"HYD-CM1\",\"node\":\"pve\",\"status\":\"stopped\"},{\"type\":\"qemu\",\"vmid\":9103,\"name\":\"HYD-GW1\",\"node\":\"pve\",\"status\":\"stopped\"}]}'\n"
            "  fi\n"
            "elif [[ \"$url\" == *\"/version\"* ]]; then\n"
            "  body='{\"data\":{\"version\":\"8.4.0\"}}'\n"
            "elif [[ \"$url\" == *\"/network\"* ]]; then\n"
            "  if [[ \"${FAKE_PVE_MODE:-}\" == noaudit ]]; then\n"
            "    body='{\"data\":null,\"message\":\"Permission check failed (/nodes/pve, Sys.Audit)\"}'\n"
            "    code=403\n"
            "  elif [[ \"${FAKE_PVE_MODE:-}\" == hidden ]]; then\n"
            "    body='{\"data\":[{\"iface\":\"eno1\",\"type\":\"eth\"}]}'\n"
            "  else\n"
            "    body='{\"data\":[{\"iface\":\"vmbr0\",\"type\":\"bridge\"},{\"iface\":\"vmbr1\",\"type\":\"bridge\"}]}'\n"
            "  fi\n"
            "elif [[ \"$url\" == *\"/storage/\"* && \"$url\" == *\"/status\" ]]; then\n"
            "  body='{\"data\":{\"avail\":500000000000}}'\n"
            "elif [[ \"$url\" == *\"/storage/\"* && \"$url\" != *\"/content\"* && \"$url\" != *\"/upload\"* && \"$url\" != *\"/nodes/\"* ]]; then\n"
            "  body='{\"data\":{\"content\":\"import,images\",\"path\":\"/var/lib/vz\",\"type\":\"dir\"}}'\n"
            "elif [[ \"$url\" == *\"/config\"* && \"$method\" == GET ]]; then\n"
            "  if [[ \"${FAKE_PVE_MODE:-empty}\" == present ]]; then\n"
            "    body='{\"data\":{\"sata0\":\"local:9101/vm-9101-disk-0.raw\",\"net0\":\"e1000,bridge=vmbr0\",\"description\":\"Lab kit\"}}'\n"
            "  else\n"
            "    body='{\"data\":{}}'\n"
            "  fi\n"
            "elif [[ \"$method\" == POST || \"$method\" == PUT || \"$method\" == DELETE ]]; then\n"
            "  body='{\"data\":\"UPID:pve:00000001:00000002:00000003:qmcreate:9101:labkit@pve:\"}'\n"
            "fi\n"
            "if [[ -n \"$out\" ]]; then printf '%s' \"$body\" >\"$out\"; fi\n"
            "printf '%s' \"$code\"\n",
            encoding="utf-8",
        )
        state = root / "remote-sizes"
        state.write_text("", encoding="utf-8")
        ssh = bin_dir / "ssh"
        ssh.write_text(
            "#!/bin/bash\n"
            "log=\"${FAKE_PVE_LOG:?}\"\n"
            "cmd=\"${@: -1}\"\n"
            "printf 'SSH %s\\n' \"$cmd\" >>\"$log\"\n"
            f"state={state}\n"
            "if [[ \"$cmd\" == stat\\ * ]]; then\n"
            "  path=\"${cmd##* }\"\n"
            "  size=\"$(awk -F '\\t' -v p=\"$path\" '$1==p {print $2}' \"$state\" | tail -n 1)\"\n"
            "  if [[ \" $* \" == *\" -n \"* ]]; then printf 'SSH-N\\n' >>\"$log\"; fi\n"
            "  if [[ -n \"$size\" ]]; then\n"
            "    if [[ -n \"${FAKE_PVE_STAT_NOISE:-}\" ]]; then printf '==> Using the SSH password entered for this run.\\n'; fi\n"
            "    printf '%s' \"$size\"; exit 0\n"
            "  fi\n"
            "  exit 1\n"
            "fi\n"
            "exit 0\n",
            encoding="utf-8",
        )
        rsync = bin_dir / "rsync"
        rsync.write_text(
            "#!/bin/bash\n"
            "log=\"${FAKE_PVE_LOG:?}\"\n"
            "printf 'RSYNC' >>\"$log\"\n"
            "for arg in \"$@\"; do printf ' %s' \"$arg\" >>\"$log\"; done\n"
            "printf '\\n' >>\"$log\"\n"
            "left=\"${FAKE_PVE_RSYNC_LEFT:-}\"\n"
            "if [[ -n \"$left\" && -f \"$left\" ]]; then\n"
            "  count=\"$(cat \"$left\")\"\n"
            "  if [[ \"$count\" -gt 0 ]]; then\n"
            "    printf '%s' \"$((count - 1))\" >\"$left\"\n"
            "    printf 'rsync connection reset\\n' >&2\n"
            "    exit 255\n"
            "  fi\n"
            "fi\n"
            "src=\"\"; dest=\"\"; skip=0\n"
            "for arg in \"$@\"; do\n"
            "  if [[ \"$skip\" -eq 1 ]]; then skip=0; continue; fi\n"
            "  case \"$arg\" in\n"
            "    -e|--timeout) skip=1; continue ;;\n"
            "    --) continue ;;\n"
            "    -*) continue ;;\n"
            "  esac\n"
            "  if [[ -z \"$src\" ]]; then src=\"$arg\"; else dest=\"$arg\"; fi\n"
            "done\n"
            "dir=\"${dest#*:}\"\n"
            "base=\"$(basename \"$src\")\"\n"
            "bytes=\"$(stat -c %s \"$src\")\"\n"
            f"printf '%s\\t%s\\n' \"${{dir%/}}/$base\" \"$bytes\" >>{state}\n"
            "exit 0\n",
            encoding="utf-8",
        )
        openssl.chmod(0o755)
        curl.chmod(0o755)
        ssh.chmod(0o755)
        rsync.chmod(0o755)
        return bin_dir

    def _run_create(
        self,
        mode: str,
        rsync_fails: int = 0,
        askpass: bool = False,
        stat_noise: bool = False,
    ) -> tuple[subprocess.CompletedProcess[str], str]:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            convert = work / "tmp" / "convert"
            convert.mkdir(parents=True)
            for name in ("HYD-DC1", "HYD-CM1", "HYD-GW1"):
                (convert / f"{name}.qcow2").write_bytes(b"disk")
            env_file = root / "lab.env"
            env_file.write_text(_proxmox_env(work), encoding="utf-8")
            log = root / "curl.log"
            bin_dir = self._fakes(root)
            env = os.environ.copy()
            for key in list(env):
                if key.startswith("LAB_CLI_") or key.startswith("PVE_") or key.startswith("FAKE_PVE_"):
                    env.pop(key)
                if key in {"SSH_ASKPASS", "SSH_ASKPASS_REQUIRE"}:
                    env.pop(key)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["LAB_ENV_FILE"] = str(env_file)
            env["LAB_IDENTITY_FILE"] = str(root / "lab-identity.tsv")
            env["LAB_NONINTERACTIVE"] = "1"
            env["FAKE_PVE_LOG"] = str(log)
            env["FAKE_PVE_SECRET"] = "test-secret-value"
            env["FAKE_PVE_FINGERPRINT"] = _FINGERPRINT
            env["FAKE_PVE_MODE"] = mode
            env["PVE_RSYNC_WAIT"] = "0"
            left = root / "rsync-left"
            left.write_text(str(rsync_fails), encoding="utf-8")
            env["FAKE_PVE_RSYNC_LEFT"] = str(left)
            if askpass:
                env["SSH_ASKPASS"] = "/bin/true"
                env["SSH_ASKPASS_REQUIRE"] = "force"
            if stat_noise:
                env["FAKE_PVE_STAT_NOISE"] = "1"
            completed = subprocess.run(
                ["bash", str(repo / "scripts" / "hypervisors" / "proxmox" / "create-vms.sh"), "--no-prompt", "--no-smoke", "--no-plant"],
                capture_output=True,
                text=True,
                timeout=30,
                env=env,
                check=False,
            )
            return completed, log.read_text(encoding="utf-8") if log.is_file() else ""

    def test_create_imports_three_disks_without_the_secret_on_the_command_line(self) -> None:
        completed, log = self._run_create("empty")
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        data = "\n".join(line for line in log.splitlines() if line.startswith("DATA"))
        self.assertEqual(data.count("import-from%3D") + data.count("import-from="), 3)
        self.assertIn("Removing uploaded", completed.stdout)
        self.assertIn("--partial", log)
        self.assertIn("--append-verify", log)
        self.assertIn("root@pve.example:/var/lib/vz/import/", log)
        self.assertNotIn("/upload", log)
        self.assertRegex(data, r"smbios1=uuid%3D[0-9a-f-]{36}")
        self.assertRegex(data, r"net0=e1000%3D52%3A54%3A00")
        self.assertNotIn("SECRET-IN-ARGV", log)
        argv = "\n".join(line for line in log.splitlines() if line.startswith("ARGV"))
        self.assertNotIn("test-secret-value", argv)
        self.assertIn("SECRET-IN-CONFIG", log)
        self.assertIn("SSH-N", log)
        rsync_lines = [line for line in log.splitlines() if line.startswith("RSYNC")]
        self.assertTrue(rsync_lines)
        for line in rsync_lines:
            self.assertNotIn("ssh -n", line)

    def test_remote_size_ignores_the_login_message(self) -> None:
        completed, _log = self._run_create("empty", stat_noise=True)
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        self.assertNotIn("was not a number", completed.stdout + completed.stderr)

    def test_create_skips_guests_that_already_have_a_disk(self) -> None:
        completed, log = self._run_create("present")
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        self.assertNotIn("import-from=", log)
        self.assertIn("already exists", completed.stdout)

    def test_rsync_retries_a_dropped_copy(self) -> None:
        completed, log = self._run_create("empty", rsync_fails=1)
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        self.assertIn("partial file stays", completed.stdout)
        self.assertEqual(log.count("\nRSYNC") + (1 if log.startswith("RSYNC") else 0), 4)
        self.assertIn("--append-verify", log)

    def test_a_menu_password_is_used_instead_of_a_key_prompt(self) -> None:
        completed, log = self._run_create("empty", askpass=True)
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        self.assertIn("PreferredAuthentications=password", log)
        self.assertIn("Using the SSH password entered for this run.", completed.stdout + completed.stderr)
        self.assertNotIn("BatchMode=yes", log)

    def test_wrong_fingerprint_stops_before_the_api_call(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = self._fakes(root)
            log = root / "curl.log"
            log.write_text("", encoding="utf-8")
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["FAKE_PVE_LOG"] = str(log)
            env["FAKE_PVE_SECRET"] = "test-secret-value"
            env["FAKE_PVE_FINGERPRINT"] = _FINGERPRINT
            script = (
                f"source '{repo}/scripts/lib/common.sh'\n"
                f"source '{repo}/scripts/hypervisors/proxmox/api.sh'\n"
                "PVE_API_HOST=pve.example:8006\n"
                "PVE_TLS_FINGERPRINT=" + ":".join(["CC"] * 32) + "\n"
                "PVE_NODE=pve\n"
                "PVE_STORAGE=local\n"
                "PVE_BRIDGE=vmbr0\n"
                "PVE_INTERNET_BRIDGE=vmbr1\n"
                "PVE_TOKEN_ID=labkit@pve!labkit\n"
                "PVE_TOKEN_SECRET=test-secret-value\n"
                "pve_prepare\n"
            )
            completed = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=15,
                env=env,
                check=False,
            )
            self.assertNotEqual(completed.returncode, 0)
            self.assertIn("fingerprint", completed.stderr.lower())
            self.assertNotIn("SECRET-IN-CONFIG", log.read_text(encoding="utf-8"))

    def test_blank_fingerprint_calls_the_api_without_a_pin(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = self._fakes(root)
            log = root / "curl.log"
            log.write_text("", encoding="utf-8")
            env = os.environ.copy()
            for key in list(env):
                if key.startswith("PVE_") or key.startswith("FAKE_PVE_"):
                    env.pop(key)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["FAKE_PVE_LOG"] = str(log)
            env["FAKE_PVE_SECRET"] = "test-secret-value"
            env["FAKE_PVE_FINGERPRINT"] = _FINGERPRINT
            script = (
                f"source '{repo}/scripts/lib/common.sh'\n"
                f"source '{repo}/scripts/hypervisors/proxmox/api.sh'\n"
                "unset PVE_TLS_FINGERPRINT\n"
                "PVE_API_HOST=pve.example:8006\n"
                "PVE_NODE=pve\n"
                "PVE_STORAGE=local\n"
                "PVE_BRIDGE=vmbr1\n"
                "PVE_INTERNET_BRIDGE=vmbr0\n"
                "PVE_TOKEN_ID=labkit@pve!labkit\n"
                "PVE_TOKEN_SECRET=test-secret-value\n"
                "pve_call GET /version\n"
            )
            completed = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=15,
                env=env,
                check=False,
            )
            recorded = log.read_text(encoding="utf-8")
            self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
            self.assertIn("not checked", completed.stderr)
            self.assertIn("INSECURE", recorded)
            self.assertIn("SECRET-IN-CONFIG", recorded)
            self.assertNotIn("CACERT", recorded)

    def test_connection_check_reads_version_node_storage_and_bridges(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = self._fakes(root)
            log = root / "curl.log"
            log.write_text("", encoding="utf-8")
            env = os.environ.copy()
            for key in list(env):
                if key.startswith("PVE_") or key.startswith("FAKE_PVE_"):
                    env.pop(key)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["FAKE_PVE_LOG"] = str(log)
            env["FAKE_PVE_SECRET"] = "test-secret-value"
            env["FAKE_PVE_FINGERPRINT"] = _FINGERPRINT
            script = (
                f"source '{repo}/scripts/lib/common.sh'\n"
                f"source '{repo}/scripts/hypervisors/proxmox/api.sh'\n"
                "PVE_API_HOST=pve.example:8006\n"
                "PVE_TLS_FINGERPRINT=" + _FINGERPRINT + "\n"
                "PVE_NODE=pve\n"
                "PVE_STORAGE=local\n"
                "PVE_BRIDGE=vmbr1\n"
                "PVE_INTERNET_BRIDGE=vmbr0\n"
                "PVE_TOKEN_ID=labkit@pve!labkit\n"
                "PVE_TOKEN_SECRET=test-secret-value\n"
                "pve_test_connection\n"
            )
            completed = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=15,
                env=env,
                check=False,
            )
            recorded = log.read_text(encoding="utf-8")
            output = completed.stdout + completed.stderr
            self.assertEqual(completed.returncode, 0, output)
            self.assertIn("8.4.0", output)
            self.assertIn("Node pve is reachable", output)
            self.assertIn("allows import", output)
            self.assertIn("vmbr1", output)
            self.assertIn("vmbr0", output)
            self.assertIn("can write /var/lib/vz/import", output)
            self.assertIn("SECRET-IN-CONFIG", recorded)
            self.assertNotIn("SECRET-IN-ARGV", recorded)
            self.assertNotIn("POST", recorded)

            env["FAKE_PVE_MODE"] = "noaudit"
            log.write_text("", encoding="utf-8")
            skipped = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=15,
                env=env,
                check=False,
            )
            skipped_output = skipped.stdout + skipped.stderr
            self.assertEqual(skipped.returncode, 0, skipped_output)
            self.assertIn("Sys.Audit", skipped_output)
            self.assertIn("Node pve is reachable", skipped_output)

            env["FAKE_PVE_MODE"] = "hidden"
            log.write_text("", encoding="utf-8")
            hidden = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=15,
                env=env,
                check=False,
            )
            hidden_output = hidden.stdout + hidden.stderr
            self.assertNotEqual(hidden.returncode, 0, hidden_output)
            self.assertIn("PVESDNUser", hidden_output)
            self.assertIn("/sdn/zones/localnetwork", hidden_output)
            self.assertIn("eno1", hidden_output)


class ProxmoxUiTests(unittest.IsolatedAsyncioTestCase):
    async def test_stage_one_does_not_start_without_the_virtio_iso(self) -> None:
        from labkit import app as app_module
        from labkit.app import LabApp

        calls: list[str] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            config_dir = root / "config"
            config_dir.mkdir()
            text = "\n".join(
                line for line in _proxmox_env(work).splitlines() if not line.startswith("PVE_VIRTIO_ISO=")
            ) + "\n"
            (config_dir / "lab.env").write_text(text, encoding="utf-8")
            (config_dir / "lab.env.example").write_text(text, encoding="utf-8")
            loaded = load_config(root)
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(loaded, [])
                async with app.run_test(size=(120, 60)) as pilot:
                    await pilot.click("#run-next")
                    await pilot.pause(0.3)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, [])
            log_text = (work / "tmp" / "lab.log").read_text(encoding="utf-8")
            self.assertIn("The run has not started.", log_text)
    async def test_proxmox_fields_replace_the_vm_directory(self) -> None:
        from textual.widgets import Input

        from labkit.app import LabApp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            for name in ("virtualbox", "proxmox"):
                backend = root / "scripts" / "hypervisors" / name
                backend.mkdir(parents=True)
                (backend / "load.sh").write_text("# test\n", encoding="utf-8")
            env = config_dir / "lab.env"
            example = config_dir / "lab.env.example"
            text = "HYPERVISOR=virtualbox\nLAB_WORK_DIR=" + str(root / "work") + "\n"
            env.write_text(text, encoding="utf-8")
            example.write_text(text, encoding="utf-8")
            app = LabApp(load_config(root), [])
            async with app.run_test(size=(120, 60)) as pilot:
                await pilot.click("#platform-proxmox")
                await pilot.pause(0.3)
                disk = app.query_one("#hv-disk-format", Input)
                secret = app.query_one("#hv-token-secret", Input)
                host = app.query_one("#hv-api-host", Input)
                token = app.query_one("#hv-token-id", Input)
                self.assertEqual(disk.value, "qcow2")
                self.assertEqual(app.query_one("#hv-node", Input).value, "pve")
                self.assertEqual(app.query_one("#hv-import-storage", Input).value, "local")
                self.assertEqual(app.query_one("#hv-storage", Input).value, "local-lvm")
                from textual.widgets import Checkbox
                self.assertFalse(app.query_one("#hv-keep-imports", Checkbox).value)
                self.assertEqual(app.query_one("#hv-bridge", Input).value, "vmbr1")
                self.assertEqual(app.query_one("#hv-internet-bridge", Input).value, "vmbr0")
                self.assertEqual(token.value, "root@pam!root")
                self.assertEqual(app.query_one("#hv-ssh-user", Input).value, "root")
                self.assertEqual(app.query_one("#hv-ssh-host", Input).value, "")
                self.assertEqual(app.query_one("#hv-ssh-port", Input).value, "22")
                self.assertIn("API host", app.query_one("#hv-ssh-host", Input).placeholder)
                self.assertIn("asks for the password", app.query_one("#hv-ssh-identity", Input).placeholder)
                self.assertFalse(token.disabled)
                self.assertTrue(disk.disabled)
                self.assertEqual(disk.styles.border.left[0], "")
                self.assertTrue(secret.password)
                self.assertEqual(secret.value, "")
                fingerprint = app.query_one("#hv-fingerprint", Input)
                self.assertEqual(host.styles.border.left[0], "tall")
                self.assertIn("Optional", fingerprint.placeholder)
                self.assertIn("Blank skips the check", fingerprint.placeholder)
                fingerprint.value = "aa" * 32
                self.assertTrue(app._save_field("hv-fingerprint"))
                fingerprint.value = ""
                self.assertTrue(app._save_field("hv-fingerprint"))
                self.assertEqual(app.query_one("#hv-settings").border_title, "Proxmox - Edit hypervisor settings here")
                fields = app.query_one("#hv-fields")
                button = app.query_one("#test-connection")
                self.assertGreater(button.region.x, fields.region.x)
                host.value = "pve.example:8006"
                self.assertTrue(app._save_field("hv-api-host"))
                secret.value = "test-secret-value"
                self.assertTrue(app._save_field("hv-token-secret"))
                self.assertEqual(secret.value, "")
            values = parse_env(env.read_text(encoding="utf-8"))
            self.assertEqual(values["HYPERVISOR"], "proxmox")
            self.assertEqual(values["PVE_API_HOST"], "pve.example:8006")
            self.assertEqual(values["PVE_TOKEN_SECRET"], "test-secret-value")
            self.assertEqual(values.get("PVE_TLS_FINGERPRINT", ""), "")
            log_path = root / "work" / "tmp" / "lab.log"
            if log_path.is_file():
                self.assertNotIn("test-secret-value", log_path.read_text(encoding="utf-8"))

    async def test_stage_three_asks_for_the_ssh_password_before_it_starts(self) -> None:
        from unittest.mock import patch

        from textual.widgets import Input

        from labkit import app as app_module
        from labkit.app import LabApp, SshPrompt, SudoPrompt

        calls: list[str] = []
        passed: list[dict[str, str] | None] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            passed.append(extra_env)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            config_dir = root / "config"
            config_dir.mkdir()
            backend = root / "scripts" / "hypervisors" / "proxmox"
            backend.mkdir(parents=True)
            (root / "scripts" / "lib").mkdir(parents=True)
            (root / "scripts" / "lib" / "offline-disk.sh").write_text("# test\n", encoding="utf-8")
            (backend / "load.sh").write_text("# test\n", encoding="utf-8")
            (backend / "test-connection.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            env = config_dir / "lab.env"
            example = config_dir / "lab.env.example"
            text = _proxmox_env(work)
            env.write_text(text, encoding="utf-8")
            example.write_text(text, encoding="utf-8")
            loaded = load_config(root)
            loaded.markers_dir.mkdir(parents=True)
            (loaded.markers_dir / "phase1.ok").write_text("ok\n", encoding="utf-8")
            (loaded.markers_dir / "phase2.ok").write_text("ok\n", encoding="utf-8")
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(loaded, [])
                async with app.run_test(size=(120, 60)) as pilot:
                    self.assertEqual(str(app.query_one("#run-next").label), "Run next (3)")
                    class FakeHelper:
                        env = {"GA_ROOT_DIR": "/nowhere", "GA_PRIV_HOLD": "1"}
                        stopped = False

                        def stop(self) -> None:
                            FakeHelper.stopped = True

                    with (
                        patch("labkit.app.login_error", return_value=None),
                        patch("labkit.app.start_mount_helper", return_value=FakeHelper()),
                    ):
                        await pilot.click("#run-next")
                        await pilot.pause(0.3)
                        self.assertIsInstance(app.screen, SshPrompt)
                        self.assertEqual(calls, [])
                        app.screen.query_one("#ssh-password", Input).value = "ssh-secret"
                        await pilot.click("#ssh-continue")
                        await pilot.pause(0.5)
                        # Stage 3 mounts each disk to plant the guest agent, so root is asked once.
                        self.assertIsInstance(app.screen, SudoPrompt)
                        self.assertEqual(calls, [])
                        app.screen.query_one("#sudo-password", Input).value = "root-secret"
                        await pilot.click("#sudo-continue")
                        await pilot.pause(0.5)
                    self.assertNotIsInstance(app.screen, (SshPrompt, SudoPrompt))
                    self.assertTrue(FakeHelper.stopped)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, ["phase3.sh"])
            self.assertIsNotNone(passed[0])
            assert passed[0] is not None
            self.assertIn("SSH_ASKPASS", passed[0])
            self.assertEqual(passed[0].get("GA_ROOT_DIR"), "/nowhere")
            self.assertNotIn("ssh-secret", " ".join(passed[0].values()))
            self.assertNotIn("root-secret", " ".join(passed[0].values()))
            self.assertNotIn("ssh-secret", env.read_text(encoding="utf-8"))
            self.assertFalse(Path(passed[0]["SSH_ASKPASS"]).exists())

    async def test_a_rejected_ssh_password_does_not_start_the_stage(self) -> None:
        from unittest.mock import patch

        from textual.widgets import Input

        from labkit import app as app_module
        from labkit.app import LabApp, SshPrompt

        calls: list[str] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            config_dir = root / "config"
            config_dir.mkdir()
            (config_dir / "lab.env").write_text(_proxmox_env(work), encoding="utf-8")
            (config_dir / "lab.env.example").write_text(_proxmox_env(work), encoding="utf-8")
            loaded = load_config(root)
            loaded.markers_dir.mkdir(parents=True)
            (loaded.markers_dir / "phase1.ok").write_text("ok\n", encoding="utf-8")
            (loaded.markers_dir / "phase2.ok").write_text("ok\n", encoding="utf-8")
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(loaded, [])
                async with app.run_test(size=(120, 60)) as pilot:
                    with patch("labkit.app.login_error", return_value="Password was not accepted."):
                        await pilot.click("#run-next")
                        await pilot.pause(0.3)
                        app.screen.query_one("#ssh-password", Input).value = "ssh-secret"
                        await pilot.click("#ssh-continue")
                        await pilot.pause(0.5)
                        self.assertIsInstance(app.screen, SshPrompt)
                        await pilot.click("#ssh-cancel")
                        await pilot.pause(0.3)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, [])

    async def test_connection_check_asks_for_the_ssh_password_first(self) -> None:
        from unittest.mock import patch

        from textual.widgets import Input

        from labkit import app as app_module
        from labkit.app import LabApp, SshPrompt

        calls: list[str] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            backend = root / "scripts" / "hypervisors" / "proxmox"
            backend.mkdir(parents=True)
            (backend / "load.sh").write_text("# test\n", encoding="utf-8")
            (backend / "test-connection.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            text = _proxmox_env(root / "work")
            (config_dir / "lab.env").write_text(text, encoding="utf-8")
            (config_dir / "lab.env.example").write_text(text, encoding="utf-8")
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(load_config(root), [])
                async with app.run_test(size=(120, 60)) as pilot:
                    with patch("labkit.app.login_error", return_value=None):
                        await pilot.click("#test-connection")
                        await pilot.pause(0.3)
                        self.assertIsInstance(app.screen, SshPrompt)
                        self.assertEqual(calls, [])
                        app.screen.query_one("#ssh-password", Input).value = "ssh-secret"
                        await pilot.click("#ssh-continue")
                        await pilot.pause(0.5)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, ["test-connection.sh"])


class SshAuthTests(unittest.TestCase):
    def test_the_password_lives_only_in_the_askpass_file(self) -> None:
        from labkit.ssh_auth import start_ssh_session

        session = start_ssh_session("ssh-secret")
        self.assertIsNotNone(session)
        assert session is not None
        try:
            self.assertNotIn("ssh-secret", " ".join(session.env.values()))
            askpass = Path(session.env["SSH_ASKPASS"])
            self.assertEqual(askpass.stat().st_mode & 0o777, 0o700)
            completed = subprocess.run([str(askpass)], capture_output=True, text=True, check=False)
            self.assertEqual(completed.stdout, "ssh-secret\n")
        finally:
            session.stop()
        self.assertFalse(askpass.exists())

    def test_login_error_names_a_rejected_password(self) -> None:
        from labkit.ssh_auth import login_error, start_ssh_session

        session = start_ssh_session("ssh-secret")
        self.assertIsNotNone(session)
        assert session is not None
        try:
            with tempfile.TemporaryDirectory() as tmp:
                binary = Path(tmp) / "ssh"
                binary.write_text(
                    "#!/bin/sh\nprintf '%s\\n' 'Permission denied (publickey,password).' >&2\nexit 255\n",
                    encoding="utf-8",
                )
                binary.chmod(0o755)
                old = os.environ.get("PATH", "")
                os.environ["PATH"] = f"{tmp}:{old}"
                try:
                    self.assertEqual(
                        login_error(session, "root", "pve.example", "22"),
                        "Password was not accepted.",
                    )
                finally:
                    os.environ["PATH"] = old
        finally:
            session.stop()


class GuestAgentTests(unittest.TestCase):
    def test_iso_listing_keeps_the_driver_and_skips_the_debug_file(self) -> None:
        script = Path(__file__).resolve().parents[2] / "scripts" / "hypervisors" / "proxmox" / "guest-agent.sh"
        listing = "\n".join((
            "-r-xr-xr-x  2 0 0 0 Jan 13  2025 vioserial/w11/amd64/vioser.inf link to vioserial/2k25/amd64/vioser.inf",
            "-r-xr-xr-x  2 0 0 2623 Jan 13  2025 vioserial/2k25/amd64/vioser.inf",
            "-r-xr-xr-x  2 0 0 92312 Jan 30  2025 vioserial/2k25/amd64/vioser.sys",
            "-r-xr-xr-x  2 0 0 12066 Jan 30  2025 vioserial/2k25/amd64/vioser.cat",
            "-r-xr-xr-x  2 0 0 1257472 Jan 14  2025 vioserial/2k25/amd64/vioser.pdb",
            "-r--r--r--  1 0 0 11770368 Jan 20  2025 guest-agent/qemu-ga-x86_64.msi",
        ))
        completed = subprocess.run(
            ["bash", "-c", f'source "{script}"; pve_ga_pick_from_listing'],
            input=listing + "\n",
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(
            completed.stdout.splitlines(),
            [
                "vioserial/2k25/amd64/vioser.cat",
                "vioserial/2k25/amd64/vioser.inf",
                "vioserial/2k25/amd64/vioser.sys",
                "guest-agent/qemu-ga-x86_64.msi",
            ],
        )

    def test_install_script_installs_the_agent_and_clears_autologon(self) -> None:
        text = (
            Path(__file__).resolve().parents[2]
            / "scripts"
            / "hypervisors"
            / "proxmox"
            / "install-guest-agent.ps1"
        ).read_text(encoding="utf-8")
        self.assertIn("qemu-ga-x86_64.msi", text)
        self.assertIn("vioser.inf", text)
        self.assertIn("AutoAdminLogon", text)
        self.assertIn("DefaultPassword", text)
        self.assertNotIn("Remove-PveStartupHook", text)

    def test_first_boot_script_covers_the_lab_lan(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        script = (repo / "scripts" / "guest" / "first-boot.ps1").read_text(encoding="utf-8")
        net = (repo / "config" / "guest-network.tsv").read_text(encoding="utf-8")
        self.assertIn("guest-network.tsv", script)
        self.assertIn("Get-LabShortName", script)
        self.assertIn("Test-LabGuestName", script)
        self.assertIn("RemoteAccess", script)
        self.assertIn("Add-DhcpServerInDC", script)
        self.assertIn("HYD-GW1", net)
        self.assertIn("HYD-DC1", net)
        self.assertIn("10.0.0.1", net)
        self.assertIn("10.0.0.2", net)

    def test_registry_records_set_runonce_and_a_one_shot_autologon(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        script = (
            f'source "{repo}/scripts/hypervisors/proxmox/guest-agent.sh"; '
            "pve_ga_registry_records LabAdmin Corp 'p w'"
        )
        completed = subprocess.run(["bash", "-c", script], capture_output=True, check=False)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        fields = completed.stdout.split(b"\0")
        self.assertEqual(fields.pop(), b"")
        self.assertEqual(len(fields) % 4, 0)
        records = {
            (fields[i].decode(), fields[i + 1].decode()): (fields[i + 2].decode(), fields[i + 3].decode())
            for i in range(0, len(fields), 4)
        }
        run_once = r"Microsoft\Windows\CurrentVersion\RunOnce"
        winlogon = r"Microsoft\Windows NT\CurrentVersion\Winlogon"
        self.assertIn("first-boot.ps1", records[(run_once, "PveGuestAgent")][1])
        self.assertEqual(records[(winlogon, "AutoAdminLogon")], ("sz", "1"))
        self.assertEqual(records[(winlogon, "DefaultUserName")], ("sz", "LabAdmin"))
        self.assertEqual(records[(winlogon, "DefaultDomainName")], ("sz", "Corp"))
        self.assertEqual(records[(winlogon, "DefaultPassword")], ("sz", "p w"))
        self.assertEqual(records[(winlogon, "AutoLogonCount")], ("dword", "1"))

    def test_runtime_directory_is_reused_and_the_blank_pin_note_is_not_on_stdout(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = os.environ.copy()
            env["TMPDIR"] = str(root)
            script = (
                f"source '{repo}/scripts/lib/common.sh'\n"
                f"source '{repo}/scripts/hypervisors/proxmox/api.sh'\n"
                "PVE_API_HOST=pve.example:8006; PVE_TLS_FINGERPRINT=; PVE_NODE=pve\n"
                "PVE_STORAGE=local; PVE_BRIDGE=vmbr0; PVE_INTERNET_BRIDGE=vmbr1\n"
                "PVE_TOKEN_ID=labkit@pve!labkit; PVE_TOKEN_SECRET=x\n"
                "pve_prepare 2>/dev/null\n"
                "for i in 1 2 3; do out=\"$(pve_prepare 2>/dev/null)\"; [[ -z \"$out\" ]] || exit 3; done\n"
            )
            completed = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=15, env=env, check=False
            )
            self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
            self.assertEqual(len(list(root.glob("lab-pve.*"))), 1)
            self.assertEqual(completed.stdout.count("TLS fingerprint is blank"), 0)

    def test_hold_patterns_are_per_guest_and_can_be_switched_off(self) -> None:
        repo = Path(__file__).resolve().parents[2]

        def patterns(guest: str, hold: str) -> list[str]:
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'ROOT_DIR="{repo}"; PVE_HOLD={hold}; '
                    f'source "{repo}/scripts/hypervisors/proxmox/guest-agent.sh"; pve_ga_hold_patterns {guest}',
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            return completed.stdout.split()

        cm = patterns("HYD-CM1", "1")
        self.assertIn("^MSSQL", cm)
        self.assertIn("^SMS_", cm)
        self.assertEqual(patterns("HYD-DC1", "1"), [])
        self.assertEqual(patterns("HYD-CM1", "0"), [])

    def test_hive_tool_holds_only_matching_automatic_services(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        dll = repo / "tools" / "HiveSet" / "bin" / "Release" / "net10.0" / "HiveSet.dll"
        if not dll.is_file():
            self.skipTest("HiveSet is not built")
        completed = subprocess.run(
            ["dotnet", str(dll), "--self-test"], capture_output=True, text=True, timeout=60, check=False
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("hive self-test ok", completed.stdout)

    def test_agent_exec_runs_the_program_and_returns_its_output(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "curl.log"
            fake = root / "curl"
            fake.write_text(
                "#!/bin/bash\n"
                f"log={log}\n"
                "printf 'ARGV' >>\"$log\"; for a in \"$@\"; do printf ' %s' \"$a\" >>\"$log\"; done; printf '\\n' >>\"$log\"\n"
                "cfg=''; out=''; args=(\"$@\"); i=0\n"
                "while [[ $i -lt ${#args[@]} ]]; do\n"
                "  case \"${args[$i]}\" in --config) i=$((i+1)); cfg=\"${args[$i]}\";; --output) i=$((i+1)); out=\"${args[$i]}\";; esac\n"
                "  i=$((i+1))\n"
                "done\n"
                "if grep -q 'exec-status' \"$cfg\"; then\n"
                "  body='{\"data\":{\"exited\":1,\"exitcode\":3,\"out-data\":\"Restored 2 services, 1 did not start.\\n\"}}'\n"
                "else\n"
                "  body='{\"data\":{\"pid\":42}}'\n"
                "fi\n"
                "printf '%s' \"$body\" >\"$out\"; printf 200\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            env = os.environ.copy()
            env["TMPDIR"] = str(root)
            env["PVE_CURL"] = str(fake)
            script = (
                f"source '{repo}/scripts/lib/common.sh'\n"
                f"source '{repo}/scripts/hypervisors/proxmox/api.sh'\n"
                "PVE_API_HOST=pve.example:8006; PVE_TLS_FINGERPRINT=; PVE_NODE=pve\n"
                "PVE_STORAGE=local; PVE_BRIDGE=vmbr0; PVE_INTERNET_BRIDGE=vmbr1\n"
                "PVE_TOKEN_ID=labkit@pve!labkit; PVE_TOKEN_SECRET=x\n"
                "set +e\n"
                "out=\"$(pve_agent_exec 9102 30 powershell.exe -File 'C:\\a b.ps1' 2>/dev/null)\"; rc=$?\n"
                "printf '%s|%s' \"$rc\" \"$out\"\n"
            )
            completed = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=30, env=env, check=False
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(completed.stdout, "3|Restored 2 services, 1 did not start.")
            recorded = log.read_text(encoding="utf-8")
            self.assertIn("--data-urlencode command=powershell.exe", recorded)
            self.assertIn("--data-urlencode command=-File", recorded)
            self.assertEqual(recorded.count("ARGV"), 2)

    def test_restore_script_reads_the_saved_start_types(self) -> None:
        text = (
            Path(__file__).resolve().parents[2]
            / "scripts"
            / "hypervisors"
            / "proxmox"
            / "restore-held-services.ps1"
        ).read_text(encoding="utf-8")
        self.assertIn("held-services.tsv", text)
        self.assertIn("-Name 'Start'", text)
        self.assertIn("Start-Service", text)

    def test_the_kit_account_is_fixed_and_lab_env_cannot_change_it(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "lab.env"
            env_file.write_text(
                "LAB_ADMIN_USER=Other\nLAB_ADMIN_PASSWORD=stale-value\nLAB_DOMAIN=Elsewhere\n",
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["LAB_ENV_FILE"] = str(env_file)
            env["LAB_ADMIN_PASSWORD"] = "from-environment"
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'source "{repo}/scripts/lib/config.sh"; load_config 0 >/dev/null 2>&1; '
                    'printf "%s|%s|%s" "$LAB_DOMAIN" "$LAB_ADMIN_USER" "$LAB_ADMIN_PASSWORD"',
                ],
                capture_output=True,
                text=True,
                env=env,
                cwd=tmp,
                check=False,
            )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(completed.stdout, "Corp|LabAdmin|P@ssw0rd")

    def test_agent_wait_needs_a_steady_agent(self) -> None:
        text = (
            Path(__file__).resolve().parents[2] / "scripts" / "hypervisors" / "proxmox" / "api.sh"
        ).read_text(encoding="utf-8")
        wait = text.split("pve_wait_agent()", 1)[1].split("pve_read_storage()", 1)[0]
        self.assertIn("PVE_AGENT_STABLE", wait)
        self.assertIn("stopped answering", wait)
        self.assertIn("install.log", wait)

    def test_task_poll_waits_twenty_seconds_and_retries(self) -> None:
        text = (
            Path(__file__).resolve().parents[2] / "scripts" / "hypervisors" / "proxmox" / "api.sh"
        ).read_text(encoding="utf-8")
        wait = text.split("pve_wait_task()", 1)[1].split("pve_follow()", 1)[0]
        soft = text.split("pve_call()", 1)[1].split("pve_expect()", 1)[0]
        self.assertIn("PVE_CALL_SOFT", wait)
        self.assertIn("of 6", wait)
        self.assertIn('-ge 6', wait)
        self.assertIn("pause=$((20 - (now - began)))", wait)
        self.assertNotIn("sleep 2", wait)
        self.assertIn("2 minutes", wait)
        self.assertIn('[[ "${PVE_CALL_SOFT:-}" == 1 ]]', soft)
        self.assertIn("return 1", soft)

    def test_agent_ping_uses_post(self) -> None:
        text = (
            Path(__file__).resolve().parents[2] / "scripts" / "hypervisors" / "proxmox" / "api.sh"
        ).read_text(encoding="utf-8")
        ready = text.split("pve_agent_ready()", 1)[1].split("pve_wait_agent()", 1)[0]
        self.assertIn('POST "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/agent/ping"', ready)
        self.assertNotIn("pve_call GET", ready)

    def test_each_stage_script_checks_the_virtio_iso_before_work(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        for number in range(1, 8):
            text = (repo / "scripts" / f"phase{number}.sh").read_text(encoding="utf-8")
            self.assertIn("require_virtio_iso", text)
        with tempfile.TemporaryDirectory() as tmp:
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'source "{repo}/scripts/lib/config.sh"; HYPERVISOR=proxmox; PVE_VIRTIO_ISO=; require_virtio_iso',
                ],
                capture_output=True,
                text=True,
                check=False,
                cwd=tmp,
            )
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("The run has not started.", completed.stderr)


class ClipboardTests(unittest.TestCase):
    def test_wayland_tools_read_and_write_the_desktop_clipboard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "copied"
            paste = root / "wl-paste"
            copy = root / "wl-copy"
            paste.write_text("#!/bin/sh\nprintf '%s' 'pve.example:8006'\n", encoding="utf-8")
            copy.write_text(
                "#!/bin/sh\ncat > \"$CLIP_OUT\"\n",
                encoding="utf-8",
            )
            paste.chmod(0o755)
            copy.chmod(0o755)
            env = {
                "PATH": f"{root}:/usr/bin",
                "WAYLAND_DISPLAY": "wayland-test",
                "CLIP_OUT": str(out),
            }
            self.assertEqual(read_clipboard(environ=env), "pve.example:8006")
            self.assertTrue(write_clipboard("labkit@pve!labkit", environ=env))
            self.assertEqual(out.read_text(encoding="utf-8"), "labkit@pve!labkit")

    def test_kde_klipper_is_used_when_the_wayland_tools_are_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "copied"
            qdbus = root / "qdbus6"
            qdbus.write_text(
                "#!/bin/sh\n"
                "case \"$3\" in\n"
                "  *getClipboardContents*) printf '%s\\n' 'copied-host' ;;\n"
                "  *setClipboardContents*) printf '%s' \"$4\" > \"$CLIP_OUT\" ;;\n"
                "esac\n"
                "exit 0\n",
                encoding="utf-8",
            )
            qdbus.chmod(0o755)
            env = {"PATH": str(root), "CLIP_OUT": str(out), "WAYLAND_DISPLAY": "wayland-test"}
            self.assertEqual(read_clipboard(environ=env), "copied-host")
            self.assertTrue(write_clipboard("labkit@pve!labkit", environ=env))
            self.assertEqual(out.read_text(encoding="utf-8"), "labkit@pve!labkit")


class ClipboardUiTests(unittest.IsolatedAsyncioTestCase):
    async def test_ctrl_v_and_ctrl_c_use_the_desktop_clipboard(self) -> None:
        from unittest.mock import patch

        from textual.widgets import Input
        from textual.widgets.input import Selection

        from labkit.app import LabApp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            text = "LAB_WORK_DIR=" + str(root / "work") + "\n"
            (config_dir / "lab.env").write_text(text, encoding="utf-8")
            (config_dir / "lab.env.example").write_text(text, encoding="utf-8")
            app = LabApp(load_config(root), [])
            async with app.run_test(size=(120, 40)) as pilot:
                field = app.query_one("#kit", Input)
                field.focus()
                field.value = ""
                with patch("labkit.app.read_clipboard", return_value="pasted-kit.zip"):
                    await pilot.press("ctrl+v")
                self.assertEqual(field.value, "pasted-kit.zip")
                field.selection = Selection(0, len(field.value))
                with patch("labkit.app.write_clipboard", return_value=True) as write:
                    await pilot.press("ctrl+c")
                write.assert_called_once_with("pasted-kit.zip")


class ImportPlanTests(unittest.TestCase):
    def test_keep_falls_back_when_the_uploads_do_not_fit_together(self) -> None:
        from labkit.import_plan import ImportPlanError, plan

        mode, message = plan(
            [("HYD-DC1.qcow2", 26), ("HYD-CM1.qcow2", 54)],
            import_free=60,
            disk_free=400,
            import_name="local",
            disk_name="local-lvm",
            keep=True,
        )
        self.assertEqual(mode, "delete")
        self.assertIn("removes each upload", message)

        mode, message = plan(
            [("HYD-DC1.qcow2", 26), ("HYD-CM1.qcow2", 54)],
            import_free=200,
            disk_free=400,
            import_name="local",
            disk_name="local-lvm",
            keep=True,
        )
        self.assertEqual(mode, "keep")
        self.assertIn("local", message)

        with self.assertRaises(ImportPlanError) as raised:
            plan(
                [("HYD-CM1.qcow2", 54)],
                import_free=40,
                disk_free=400,
                import_name="local",
                disk_name="local-lvm",
                keep=False,
            )
        self.assertIn("HYD-CM1.qcow2", str(raised.exception))

        with self.assertRaises(ImportPlanError) as raised:
            plan(
                [("HYD-DC1.qcow2", 26), ("HYD-CM1.qcow2", 54)],
                import_free=200,
                disk_free=50,
                import_name="local",
                disk_name="local-lvm",
                keep=False,
            )
        self.assertIn("local-lvm", str(raised.exception))

    def test_import_directory_uses_the_storage_path_and_content_dirs(self) -> None:
        from labkit.import_plan import ImportPlanError, import_directory

        self.assertEqual(import_directory({"path": "/mnt/pve/share"}), "/mnt/pve/share/import")
        self.assertEqual(
            import_directory({"path": "/var/lib/vz", "content-dirs": "iso=template/iso,import=incoming"}),
            "/var/lib/vz/incoming",
        )
        with self.assertRaises(ImportPlanError):
            import_directory({"type": "lvmthin", "vgname": "pve"})
        with self.assertRaises(ImportPlanError):
            import_directory({"path": "/var/lib/vz", "content-dirs": "import=../secret"})


if __name__ == "__main__":
    unittest.main()


class DnsForwarderTests(unittest.IsolatedAsyncioTestCase):
    repo = Path(__file__).resolve().parents[2]

    def _detect(self, resolvectl_output: str, fallback: str | None = None) -> str:
        """Run lab_dns_detect with a stub resolvectl printing RESOLVECTL_OUTPUT."""
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "resolvectl"
            stub.write_text(f"#!/bin/sh\ncat <<'OUT'\n{resolvectl_output}\nOUT\n", encoding="utf-8")
            stub.chmod(0o755)
            env = {"PATH": f"{tmp}:/usr/bin:/bin"}
            if fallback is not None:
                env["LAB_DNS_FALLBACK"] = fallback
            completed = subprocess.run(
                ["bash", "-c", 'source "$1"; lab_dns_detect', "t", str(self.repo / "scripts" / "lib" / "dns.sh")],
                capture_output=True, text=True, env=env, check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            return completed.stdout.strip()

    def test_clean_accepts_ipv4_lists_and_rejects_anything_else(self) -> None:
        from labkit.config import dns_forwarders_clean

        self.assertEqual(dns_forwarders_clean(""), "")
        self.assertEqual(dns_forwarders_clean(" 8.8.8.8, 1.1.1.1 "), "8.8.8.8,1.1.1.1")
        self.assertEqual(dns_forwarders_clean("8.8.8.8 1.1.1.1,8.8.8.8"), "8.8.8.8,1.1.1.1")
        for bad in ("256.1.1.1", "dns.google", "1.2.3", "8.8.8.8,::1"):
            self.assertIsNone(dns_forwarders_clean(bad), bad)

    def test_detect_keeps_servers_a_guest_can_reach_then_the_fallback(self) -> None:
        output = "\n".join((
            "Global: 127.0.0.53",
            "Link 6 (wlan0): 192.168.1.1 fe80::1%wlan0",
            "Link 9 (tailscale0): 100.100.100.100",
            "Link 4 (virbr-hyd): 10.0.0.2 169.254.1.1",
            "Link 7 (eno1): 192.168.1.1 9.9.9.9",
        ))
        self.assertEqual(self._detect(output), "192.168.1.1,9.9.9.9,1.1.1.1")
        self.assertEqual(self._detect("Global: 127.0.0.53"), "1.1.1.1")
        self.assertEqual(self._detect("Link 2 (eno1): 1.1.1.1"), "1.1.1.1")
        self.assertEqual(self._detect("Link 2 (eno1): 192.168.1.1", fallback=""), "192.168.1.1")

    def test_configured_list_is_checked_and_planted_for_first_boot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            win = Path(tmp) / "Windows"
            win.mkdir()
            script = (
                'log(){ :; }; warn(){ :; }; die(){ echo "$*" >&2; exit 1; }; '
                f'ROOT_DIR="{self.repo}"; source "{self.repo}/scripts/lib/first-boot.sh"; fb_stage_files "$1"'
            )
            env = {"PATH": "/usr/bin:/bin", "LAB_DNS_FORWARDERS": " 9.9.9.9 ,1.1.1.1"}
            completed = subprocess.run(["bash", "-c", script, "t", str(win)],
                                       capture_output=True, text=True, env=env, check=False)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            planted = (win / "Temp" / "lab-kit" / "dns-forwarders.txt").read_bytes()
            self.assertEqual(planted, b"9.9.9.9\r\n1.1.1.1\r\n")
            env["LAB_DNS_FORWARDERS"] = "9.9.9.9,dns.google"
            completed = subprocess.run(["bash", "-c", script, "t", str(win)],
                                       capture_output=True, text=True, env=env, check=False)
            self.assertNotEqual(completed.returncode, 0)
            self.assertIn("not IPv4: dns.google", completed.stderr)

    async def test_menu_saves_a_valid_list_and_restores_a_bad_one(self) -> None:
        from textual.widgets import Input

        from labkit.app import LabApp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            env = config_dir / "lab.env"
            env.write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            (config_dir / "lab.env.example").write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            app = LabApp(load_config(root), [])
            async with app.run_test(size=(110, 40)) as pilot:
                box = app.query_one("#dns", Input)
                box.value = "9.9.9.9, 1.1.1.1"
                self.assertTrue(app._save_field("dns"))
                await pilot.pause(0.1)
                self.assertIn("LAB_DNS_FORWARDERS=9.9.9.9,1.1.1.1", env.read_text(encoding="utf-8"))
                self.assertEqual(box.value, "9.9.9.9,1.1.1.1")
                box.value = "9.9.9.9,dns.google"
                self.assertFalse(app._save_field("dns"))
                self.assertEqual(box.value, "9.9.9.9,1.1.1.1")
                self.assertIn("LAB_DNS_FORWARDERS=9.9.9.9,1.1.1.1", env.read_text(encoding="utf-8"))


class FinalStateTests(unittest.IsolatedAsyncioTestCase):
    def test_stage_four_starts_the_servers_and_does_not_stop_them(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        verify = (repo / "scripts" / "verify-phase4.sh").read_text(encoding="utf-8")
        self.assertIn('lab-ctl.sh" start', verify)
        self.assertIn("--servers", verify)
        self.assertNotIn('lab-ctl.sh" stop', verify)
        self.assertNotIn("lab-stopped.done", (repo / "scripts" / "lib" / "status.sh").read_text(encoding="utf-8"))

    def test_setting_defaults_on_and_accepts_on_or_off_only(self) -> None:
        repo = Path(__file__).resolve().parents[2]

        def resolved(value: str | None, cli: str = "") -> subprocess.CompletedProcess[str]:
            env = os.environ.copy()
            env.pop("LAB_FINAL_STATE", None)
            if value is not None:
                env["LAB_FINAL_STATE"] = value
            if cli:
                env["LAB_CLI_FINAL_STATE"] = cli
            return subprocess.run(
                ["bash", "-c", f'source "{repo}/scripts/lib/config.sh"; resolve_paths 0 >/dev/null; printf %s "$LAB_FINAL_STATE"'],
                capture_output=True, text=True, env=env, check=False,
            )

        self.assertEqual(resolved(None).stdout, "on")
        self.assertEqual(resolved("no").stdout, "off")
        self.assertEqual(resolved("off", cli="on").stdout, "on")
        bad = resolved("maybe")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("on or off", bad.stderr)

    async def test_checkbox_saves_off_and_run_next_ends_with_the_final_step(self) -> None:
        from textual.widgets import Checkbox

        from labkit import app as app_module
        from labkit.app import LabApp

        calls: list[str] = []

        def fake_run(config, script, args, on_line, cancelled, extra_env=None) -> int:
            calls.append(Path(script).name)
            return 0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            env = config_dir / "lab.env"
            iso = root / "virtio-win.iso"
            iso.write_bytes(b"iso")
            # libvirt: stage 4 mounts nothing, so no sudo prompt.
            env.write_text(f"LAB_DOMAIN=Corp\nHYPERVISOR=libvirt\nLIBVIRT_VIRTIO_ISO={iso}\n", encoding="utf-8")
            (config_dir / "lab.env.example").write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            loaded = load_config(root, dest=str(root / "dest"))
            loaded.markers_dir.mkdir(parents=True)
            for number in range(1, 4):
                (loaded.markers_dir / f"phase{number}.ok").write_text("ok\n", encoding="utf-8")
            original = app_module.run_script
            app_module.run_script = fake_run
            try:
                app = LabApp(loaded, [])
                async with app.run_test(size=(120, 48)) as pilot:
                    box = app.query_one("#final-state", Checkbox)
                    self.assertTrue(box.value)
                    box.value = False
                    await pilot.pause(0.2)
                    self.assertFalse(app.cfg.final_state_on)
                    self.assertIn("LAB_FINAL_STATE=off", env.read_text(encoding="utf-8"))
                    await pilot.click("#run-next")
                    await pilot.pause(0.5)
            finally:
                app_module.run_script = original
            self.assertEqual(calls, ["phase4.sh", "lab-finish.sh"])


class IdentityTests(unittest.TestCase):
    def _bash(self, root: Path, body: str) -> subprocess.CompletedProcess[str]:
        repo = Path(__file__).resolve().parents[2]
        script = (
            f'set -euo pipefail; source "{repo}/scripts/lib/config.sh"; '
            f'export LAB_IDENTITY_FILE="{root}/lab-identity.tsv" TMP_DIR="{root}/tmp" LAB_DC=HYD-DC1 LAB_PREFIX=HYD LAB_DOMAIN=Corp LAB_ADMIN_USER=LabAdmin; '
            'ga_hive_record() { printf "%s|%s|%s|%s\\n" "$1" "$2" "$3" "$4"; }; '
            + body
        )
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=False)

    def test_identity_is_recorded_once_and_reused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first = self._bash(root, 'lab_identity_ensure HYD-GW1 2; echo "$ID_UUID $ID_MAC1 $ID_MAC2"')
            self.assertEqual(first.returncode, 0, first.stderr)
            again = self._bash(root, 'lab_identity_ensure HYD-GW1 2; echo "$ID_UUID $ID_MAC1 $ID_MAC2"')
            self.assertEqual(first.stdout.split()[-3:], again.stdout.split()[-3:])
            uuid, mac1, mac2 = again.stdout.split()[-3:]
            self.assertRegex(uuid, r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
            self.assertRegex(mac1, r"^52:54:00(:[0-9a-f]{2}){3}$")
            self.assertNotEqual(mac1, mac2)
            one = self._bash(root, 'lab_identity_ensure HYD-DC1 1; echo "$ID_MAC2"; lab_mac_plain "$ID_MAC1"')
            self.assertEqual(one.stdout.split()[-2], "-")
            self.assertRegex(one.stdout.split()[-1], r"^525400[0-9A-F]{6}$")
            rows = [r for r in (root / "lab-identity.tsv").read_text().splitlines() if r and not r.startswith("#")]
            self.assertEqual([r.split("\t")[0] for r in rows], ["HYD-GW1", "HYD-DC1"])

    def test_domain_controller_starts_a_generation_the_members_join(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run = self._bash(root, 'lab_build_prepare HYD-GW1:2 HYD-DC1:1; '
                                   'lab_build_field HYD-DC1 3; lab_build_field HYD-GW1 3; '
                                   'lab_build_pending HYD-GW1 && echo pending')
            self.assertEqual(run.returncode, 0, run.stderr)
            dc_gen, gw_gen, pending = run.stdout.split()[-3:]
            self.assertEqual(dc_gen, gw_gen)
            self.assertEqual(pending, "pending")
            later = self._bash(root, 'lab_build_prepare HYD-CM1:1; lab_build_field HYD-CM1 3')
            self.assertEqual(later.stdout.split()[-1], dc_gen)

    def test_tattoo_and_system_records(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run = self._bash(root, 'lab_build_prepare HYD-DC1:1 HYD-GW1:2; '
                                   'lab_tattoo_lines HYD-GW1 Gateway; echo ---; '
                                   'lab_system_records HYD-GW1; echo ---; lab_system_records HYD-DC1; echo ---; '
                                   'lab_vm_description HYD-GW1 Gateway')
            self.assertEqual(run.returncode, 0, run.stderr)
            tattoo, member, dc, desc = run.stdout.split("---\n")
            self.assertIn("VMName=HYD-GW1\n", tattoo)
            self.assertIn("Role=Gateway\n", tattoo)
            self.assertRegex(tattoo, r"BuildDate=\d{4}-\d\d-\d\dT")
            self.assertRegex(tattoo, r"Mac2=52:54:00")
            # HiveSet cannot create keys on Linux: offline records must only
            # name keys Windows ships with.
            self.assertNotIn("LabKit", member + dc)
            self.assertIn("fDenyTSConnections|dword|0", member)
            self.assertIn("DisablePasswordChange|dword|1", member)
            self.assertIn("fDenyTSConnections|dword|0", dc)
            self.assertNotIn("DisablePasswordChange", dc)
            self.assertIn("Gateway | domain=", desc)
            self.assertIn("| built=", desc)
            self.assertNotIn("P@ss", run.stdout)

    def test_dhcp_exclusion_defaults_to_the_host_address(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run = self._bash(root, 'unset LAB_DHCP_EXCLUDE; resolve_paths 0 >/dev/null; lab_dhcp_exclude; '
                                   'LAB_DHCP_EXCLUDE=none; echo "[$(lab_dhcp_exclude)]"; '
                                   'LAB_DHCP_EXCLUDE=10.0.0.250; lab_dns_apply_ps 1.1.1.1')
            self.assertEqual(run.returncode, 0, run.stderr)
            lines = run.stdout.splitlines()
            self.assertEqual(lines[0], "10.0.0.250")
            self.assertEqual(lines[1], "[]")
            self.assertIn("Add-DhcpServerv4ExclusionRange", lines[2])
            self.assertIn("Set-DnsServerForwarder -IPAddress 1.1.1.1", lines[2])
            bad = self._bash(root, 'LAB_DHCP_EXCLUDE=10.0.0.x lab_dhcp_exclude')
            self.assertNotEqual(bad.returncode, 0)


def _row(name: str, state: str, kind: str = "server", wanted: bool = True, disk: bool = True) -> VmRow:
    return VmRow(name, kind, name, state, "2026-12-29T10:00:00+11:00", disk, wanted)


class BuildPlanTests(unittest.TestCase):
    def test_missing_servers_are_built_and_reopen_stage_three_on(self) -> None:
        rows = [_row("HYD-DC1", "running"), _row("HYD-GW1", "missing"), _row("HYD-CM1", "running"),
                _row("HYD-CLIENT1", "missing", "client", wanted=False)]
        plan = plan_build(rows, set(), "HYD-DC1")
        self.assertEqual(plan.build, ["HYD-GW1"])
        self.assertEqual(plan.rebuild, [])
        self.assertEqual(plan.env(), {})
        # Only the server track: the clients are untouched.
        self.assertEqual([stage.number for stage in stages_to_reopen(plan)], [3, 4, 5])

    def test_ticked_vms_are_rebuilt_but_never_the_dc_alone(self) -> None:
        rows = [_row("HYD-DC1", "running"), _row("HYD-GW1", "poweroff"), _row("HYD-CM1", "running")]
        plan = plan_build(rows, {"HYD-DC1", "HYD-CM1"}, "HYD-DC1")
        self.assertEqual(plan.rebuild, ["HYD-CM1"])
        self.assertEqual(plan.env(), {"LAB_REBUILD": "HYD-CM1"})
        self.assertIn("Deleted and built again: HYD-CM1", plan.summary())

    def test_missing_dc_next_to_other_vms_needs_rebuild_all(self) -> None:
        rows = [_row("HYD-DC1", "missing"), _row("HYD-GW1", "running"), _row("HYD-CM1", "missing"),
                _row("HYD-CLIENT1", "running", "client")]
        guarded = plan_build(rows, set(), "HYD-DC1")
        self.assertTrue(guarded.dc_guard)
        self.assertTrue(guarded.empty)
        full = plan_build(rows, set(), "HYD-DC1", rebuild_all=True)
        self.assertFalse(full.dc_guard)
        self.assertEqual(full.rebuild, ["HYD-GW1", "HYD-CLIENT1"])
        self.assertEqual(full.build, ["HYD-DC1", "HYD-GW1", "HYD-CM1", "HYD-CLIENT1"])
        self.assertEqual(full.env()["LAB_REBUILD_ALL"], "1")

    def test_fresh_lab_is_not_guarded_and_wanted_clients_are_built(self) -> None:
        rows = [_row("HYD-DC1", "missing"), _row("HYD-GW1", "missing"),
                _row("HYD-CLIENT1", "missing", "client", wanted=True),
                _row("HYD-CLIENT3", "missing", "client", wanted=False)]
        plan = plan_build(rows, set(), "HYD-DC1")
        self.assertFalse(plan.dc_guard)
        self.assertEqual(plan.build, ["HYD-DC1", "HYD-GW1", "HYD-CLIENT1"])
        self.assertTrue(plan.servers and plan.clients)

    def test_a_missing_converted_disk_reopens_conversion(self) -> None:
        rows = [_row("HYD-DC1", "running"), _row("HYD-CM1", "missing", disk=False)]
        plan = plan_build(rows, set(), "HYD-DC1")
        self.assertTrue(plan.needs_convert)
        self.assertEqual(stages_to_reopen(plan)[0].number, 2)

    def test_parse_skips_log_lines_and_reopen_removes_markers(self) -> None:
        text = "==> Loading\nHYD-DC1\tserver\tHYD-DC1\trunning\t-\tyes\tyes\nbad line\n"
        rows = parse_vm_lines(text)
        self.assertEqual([row.name for row in rows], ["HYD-DC1"])
        self.assertTrue(rows[0].disk_ready)
        self.assertEqual(rows[0].status_text(), "running")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").mkdir()
            loaded = load_config(root, dest=str(root / "dest"))
            loaded.markers_dir.mkdir(parents=True)
            for marker in ("phase2.ok", "phase3.ok", "create-vms.done", "servers-complete.ok", "clients-built.ok"):
                (loaded.markers_dir / marker).write_text("ok\n", encoding="utf-8")
            plan = plan_build([_row("HYD-DC1", "running"), _row("HYD-GW1", "missing")], set(), "HYD-DC1")
            removed = reopen_stages(loaded, stages_to_reopen(plan))
            self.assertEqual(sorted(path.name for path in removed), ["create-vms.done", "phase3.ok", "servers-complete.ok"])
            self.assertTrue((loaded.markers_dir / "phase2.ok").is_file())
            self.assertTrue((loaded.markers_dir / "clients-built.ok").is_file())


class RebuildShellTests(unittest.TestCase):
    """lab_rebuild_apply and lab-vms.sh against a fake hypervisor."""

    def _bash(self, body: str, env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        repo = Path(__file__).resolve().parents[2]
        script = (
            f'set -euo pipefail; source "{repo}/scripts/lib/config.sh"; LAB_PREFIX=HYD; LAB_DC=HYD-DC1; '
            'EXISTS=" ${EXISTS:-} "; hv_vm_exists() { [[ "$EXISTS" == *" $1 "* ]]; }; '
            'hv_delete_vm() { echo "delete $1"; }; hv_delete_vm_disk() { echo "disk $1"; }; ' + body
        )
        env = os.environ.copy()
        for key in ("LAB_REBUILD", "LAB_REBUILD_ALL", "LAB_CLIENTS"):
            env.pop(key, None)
        env.update(env_extra or {})
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, check=False)

    def test_rebuild_deletes_only_the_named_servers_in_stage_three(self) -> None:
        run = self._bash("lab_rebuild_apply servers", {
            "EXISTS": "HYD-DC1 HYD-GW1 HYD-CM1 HYD-CLIENT1", "LAB_REBUILD": "HYD-CM1,HYD-CLIENT1"})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("delete HYD-CM1\ndisk HYD-CM1", run.stdout)
        self.assertNotIn("HYD-CLIENT1", run.stdout.replace("Rebuilding: HYD-CM1", ""))
        clients = self._bash("lab_rebuild_apply clients", {
            "EXISTS": "HYD-DC1 HYD-GW1 HYD-CM1 HYD-CLIENT1", "LAB_REBUILD": "HYD-CM1,HYD-CLIENT1"})
        self.assertIn("delete HYD-CLIENT1", clients.stdout)
        self.assertNotIn("delete HYD-CM1", clients.stdout)

    def test_dc_alone_is_refused_and_a_missing_dc_is_guarded(self) -> None:
        alone = self._bash("lab_rebuild_apply servers", {"EXISTS": "HYD-DC1 HYD-GW1", "LAB_REBUILD": "HYD-DC1"})
        self.assertNotEqual(alone.returncode, 0)
        self.assertIn("only rebuilt together with the whole lab", alone.stderr)
        guarded = self._bash("lab_rebuild_apply servers", {"EXISTS": "HYD-GW1"})
        self.assertNotEqual(guarded.returncode, 0)
        self.assertIn("HYD-DC1 is missing but HYD-GW1 still exist", guarded.stderr)
        fresh = self._bash("lab_rebuild_apply servers", {"EXISTS": ""})
        self.assertEqual(fresh.returncode, 0, fresh.stderr)
        everything = self._bash("lab_rebuild_apply servers", {"EXISTS": "HYD-GW1 HYD-CLIENT3", "LAB_REBUILD_ALL": "1"})
        self.assertEqual(everything.returncode, 0, everything.stderr)
        self.assertIn("delete HYD-GW1", everything.stdout)
        self.assertIn("delete HYD-CLIENT3", everything.stdout)

    def test_bad_names_stop_the_run(self) -> None:
        run = self._bash("lab_rebuild_apply servers", {"EXISTS": "HYD-DC1", "LAB_REBUILD": "OTHER-VM"})
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("not a lab VM", run.stderr)
        clients = self._bash("lab_rebuild_apply servers", {"EXISTS": "HYD-DC1", "LAB_CLIENTS": "HYD-CLIENT9"})
        self.assertNotEqual(clients.returncode, 0)
        self.assertIn("not in config/clients.tsv", clients.stderr)

    def test_lab_vms_lists_every_vm_with_a_fake_virsh(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake = bin_dir / "virsh"
            fake.write_text(
                "#!/usr/bin/env bash\n"
                'name="${@: -1}"\n'
                'case "$name" in HYD-DC1) [[ "$3" == domstate ]] && echo running; exit 0;; '
                'HYD-CLIENT2) [[ "$3" == domstate ]] && echo "shut off"; exit 0;; esac\n'
                "exit 1\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            work = root / "work"
            (work / "tmp" / "convert").mkdir(parents=True)
            (work / "tmp" / "convert" / "HYD-DC1.qcow2").write_bytes(b"x")
            env_file = root / "lab.env"
            env_file.write_text(
                f"HYPERVISOR=libvirt\nLAB_WORK_DIR={work}\nLIBVIRT_URI=test:///fake\nLAB_CLIENTS=HYD-CLIENT1\n",
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["LAB_ENV_FILE"] = str(env_file)
            env["LAB_NONINTERACTIVE"] = "1"
            env["LAB_IDENTITY_FILE"] = str(root / "lab-identity.tsv")
            for key in list(env):
                if key.startswith("LAB_CLI_"):
                    env.pop(key)
            done = subprocess.run(["bash", str(repo / "scripts" / "lab-vms.sh")],
                                  capture_output=True, text=True, env=env, check=False, timeout=60)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            rows = {row.name: row for row in parse_vm_lines(done.stdout)}
            self.assertEqual(list(rows)[:3], ["HYD-DC1", "HYD-GW1", "HYD-CM1"])
            self.assertEqual(rows["HYD-DC1"].state, "running")
            self.assertTrue(rows["HYD-DC1"].disk_ready)
            self.assertEqual(rows["HYD-GW1"].state, "missing")
            self.assertFalse(rows["HYD-GW1"].disk_ready)
            self.assertEqual(rows["HYD-CLIENT2"].state, "poweroff")
            self.assertTrue(rows["HYD-CLIENT1"].wanted)
            self.assertFalse(rows["HYD-CLIENT2"].wanted)
            self.assertEqual(rows["HYD-CLIENT3"].label, "Workgroup Client 1")


class VmGridTests(unittest.IsolatedAsyncioTestCase):
    async def test_grid_locks_missing_servers_and_the_dc_and_saves_clients(self) -> None:
        from textual.widgets import Checkbox

        from labkit.app import LabApp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_dir = root / "config"
            config_dir.mkdir()
            repo = Path(__file__).resolve().parents[2]
            for name in ("topology.tsv", "clients.tsv"):
                (config_dir / name).write_text((repo / "config" / name).read_text(encoding="utf-8"), encoding="utf-8")
            env = config_dir / "lab.env"
            env.write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            (config_dir / "lab.env.example").write_text("LAB_DOMAIN=Corp\n", encoding="utf-8")
            app = LabApp(load_config(root, dest=str(root / "dest")), [])
            async with app.run_test(size=(120, 60)) as pilot:
                rows = [_row("HYD-DC1", "running"), _row("HYD-GW1", "missing"), _row("HYD-CM1", "running"),
                        _row("HYD-CLIENT1", "missing", "client", wanted=False),
                        _row("HYD-CLIENT2", "running", "client", wanted=False)]
                app._apply_vms(rows, "")
                await pilot.pause(0.1)
                dc = app.query_one("#vm-HYD-DC1", Checkbox)
                gw = app.query_one("#vm-HYD-GW1", Checkbox)
                cm = app.query_one("#vm-HYD-CM1", Checkbox)
                c1 = app.query_one("#vm-HYD-CLIENT1", Checkbox)
                self.assertTrue(dc.disabled)
                self.assertFalse(dc.value)
                self.assertTrue(gw.disabled and gw.value)
                self.assertFalse(cm.disabled or cm.value)
                self.assertFalse(c1.value)
                self.assertIn("not built", str(c1.label))
                c1.value = True
                cm.value = True
                await pilot.pause(0.2)
                self.assertIn("LAB_CLIENTS=HYD-CLIENT1", env.read_text(encoding="utf-8"))
                self.assertEqual(app._rebuild_ticks, {"HYD-CM1"})
                self.assertNotIn("HYD-CM1", env.read_text(encoding="utf-8"))
                plan = plan_build(app._vm_rows, set(app._rebuild_ticks), app.cfg.dc_name, clients=set(app.cfg.clients))
                self.assertEqual(plan.rebuild, ["HYD-CM1"])
                self.assertEqual(plan.build, ["HYD-GW1", "HYD-CM1", "HYD-CLIENT1"])


class ClientTests(unittest.TestCase):
    def _bash(self, root: Path, body: str, extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        repo = Path(__file__).resolve().parents[2]
        script = (
            f'set -euo pipefail; source "{repo}/scripts/lib/config.sh"; '
            f'export LAB_IDENTITY_FILE="{root}/lab-identity.tsv" TMP_DIR="{root}/tmp" LAB_DC=HYD-DC1 LAB_PREFIX=HYD '
            'LAB_DOMAIN=Corp LAB_ADMIN_USER=LabAdmin LAB_WINDOWS_TIMEZONE="AUS Eastern Standard Time"; '
            + body
        )
        env = os.environ.copy()
        env["LAB_ADMIN_PASSWORD"] = "P@ss<w>&'rd"
        env.update(extra or {})
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, check=False)

    def test_servers_complete_needs_each_server_built_checked_and_snapshotted(self) -> None:
        fakes = ('hv_vm_exists() { [[ " $EXISTING " == *" $1 "* ]]; }; '
                 'hv_snapshot_has() { [[ " $SNAPPED " == *" $1 "* ]]; }; ')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tmp").mkdir()
            (root / "tmp" / "vm-builds.tsv").write_text(
                "HYD-DC1\tb\tg\t2026-12-29T10:00:00+11:00\tlabkit-clean@x\n"
                "HYD-GW1\tb\tg\t2026-12-29T10:00:00+11:00\t-\n"
                "HYD-CM1\tb\tg\t-\t-\n",
                encoding="utf-8",
            )
            run = self._bash(root, fakes + 'lab_servers_complete; echo "rc=$?"',
                             {"EXISTING": "HYD-DC1 HYD-GW1 HYD-CM1", "SNAPPED": ""})
            self.assertIn("HYD-GW1 has no labkit-clean snapshot", run.stdout)
            self.assertIn("HYD-CM1 was not checked", run.stdout)
            self.assertNotIn("HYD-DC1", run.stdout.replace("rc=", ""))
            # A snapshot already in the hypervisor counts; snapshots off needs only the checks.
            snapped = self._bash(root, fakes + 'lab_servers_complete || true',
                                 {"EXISTING": "HYD-DC1 HYD-GW1 HYD-CM1", "SNAPPED": "HYD-GW1"})
            self.assertNotIn("HYD-GW1", snapped.stdout)
            off = self._bash(root, fakes + 'lab_servers_complete || true',
                             {"EXISTING": "HYD-DC1 HYD-GW1", "SNAPPED": "", "LAB_SNAPSHOTS": "off"})
            self.assertIn("HYD-CM1 is not built", off.stdout)
            self.assertNotIn("snapshot", off.stdout)

    def test_client_targets_are_missing_wanted_clients_and_rebuilds(self) -> None:
        fakes = 'hv_vm_exists() { [[ " $EXISTING " == *" $1 "* ]]; }; '
        with tempfile.TemporaryDirectory() as tmp:
            run = self._bash(Path(tmp), fakes + "lab_client_targets",
                             {"EXISTING": "HYD-CLIENT1 HYD-CLIENT2", "LAB_CLIENTS": "HYD-CLIENT1,HYD-CLIENT3",
                              "LAB_REBUILD": "HYD-CLIENT2"})
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout.split(), ["HYD-CLIENT2", "HYD-CLIENT3"])

    def test_client_build_checks_before_deleting_and_removes_unfinished_clients(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        text = (repo / "scripts" / "build-clients.sh").read_text(encoding="utf-8")
        text = text[text.index("set -euo pipefail"):]  # the code, not the header
        order = [text.index(marker) for marker in (
            "lab_require_servers_complete", "lab_check_memory", "hv_client_preflight",
            "trap remove_unfinished EXIT", "lab_rebuild_apply clients", "create-clients.sh",
        )]
        self.assertEqual(order, sorted(order))
        self.assertIn("first-boot.log", text)
        extract = (repo / "scripts" / "extract-lab.sh").read_text(encoding="utf-8")
        self.assertEqual(extract.count("-not WindowsParent.vhdx"), 2)

    def test_answer_file_is_valid_xml_with_the_short_name(self) -> None:
        import xml.etree.ElementTree as ET

        with tempfile.TemporaryDirectory() as tmp:
            run = self._bash(Path(tmp), "lab_client_unattend HYD-CLIENT3")
            self.assertEqual(run.returncode, 0, run.stderr)
            tree = ET.fromstring(run.stdout)
            ns = {"u": "urn:schemas-microsoft-com:unattend"}
            names = [e.text for e in tree.iterfind(".//u:ComputerName", ns)]
            self.assertEqual(names, ["CLIENT3"])
            values = [e.text for e in tree.iterfind(".//u:Value", ns)]
            self.assertEqual(values, ["P@ss<w>&'rd", "P@ss<w>&'rd"])
            zones = {e.text for e in tree.iterfind(".//u:TimeZone", ns)}
            self.assertEqual(zones, {"AUS Eastern Standard Time"})
            self.assertIn(r"C:\Windows\Temp\lab-kit\first-boot.ps1", run.stdout)

    def test_settings_carry_the_join_only_for_domain_clients(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            domain = self._bash(root, "lab_client_settings HYD-CLIENT1", {"LAB_CLIENT_DOMAIN_FQDN": "corp.example"})
            self.assertEqual(domain.returncode, 0, domain.stderr)
            self.assertIn("kind=domain\n", domain.stdout)
            self.assertIn("domain=corp.example\n", domain.stdout)
            self.assertIn("netbios=Corp\n", domain.stdout)
            crlf = self._bash(root, "lab_client_settings HYD-CLIENT1 | grep -c $'\\r$'", {"LAB_CLIENT_DOMAIN_FQDN": "corp.example"})
            self.assertEqual(crlf.stdout.strip(), "6")
            workgroup = self._bash(root, "lab_client_settings HYD-CLIENT4")
            self.assertEqual(workgroup.returncode, 0, workgroup.stderr)
            self.assertIn("kind=workgroup", workgroup.stdout)
            self.assertNotIn("password", workgroup.stdout)
            missing = self._bash(root, "lab_client_settings HYD-CLIENT2")
            self.assertNotEqual(missing.returncode, 0)

    def test_plant_writes_only_while_the_build_is_pending(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            win = root / "Windows"
            (win / "System32" / "config").mkdir(parents=True)
            (win / "System32" / "config" / "SYSTEM").write_bytes(b"hive")
            fakes = ('ga_hive_tool() { GA_HIVE_TOOL=x; }; dotnet() { cat >> "$TMP_DIR/hive.log"; }; '
                     'ga_hive_record() { printf "%s|%s|%s|%s\\n" "$@"; }; ')
            first = self._bash(root, fakes + f'lab_client_plant_mounted HYD-CLIENT3 "{win}"; echo none',
                               {"LAB_CLIENT_DOMAIN_FQDN": "corp.example"})
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertFalse((win / "Panther" / "unattend.xml").exists())
            run = self._bash(root, fakes + 'lab_build_prepare HYD-DC1:1 HYD-CLIENT3:1; '
                             f'lab_client_plant_mounted HYD-CLIENT3 "{win}"; lab_client_plant_mounted HYD-DC1 "{win}"')
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("<ComputerName>CLIENT3</ComputerName>", (win / "Panther" / "unattend.xml").read_text())
            self.assertIn("kind=workgroup", (win / "Temp" / "lab-kit" / "client.txt").read_text())
            # Set by the answer file: HiveSet cannot create keys offline.
            self.assertIn("PreventDeviceEncryption /t REG_DWORD /d 1", (win / "Panther" / "unattend.xml").read_text())
            self.assertFalse((root / "tmp" / "hive.log").exists())

    def test_memory_check_fails_warns_or_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            short = self._bash(root, 'hv_host_memory() { echo "6000 32000"; }; lab_check_memory 8192')
            self.assertNotEqual(short.returncode, 0)
            self.assertIn("Not enough memory", short.stderr)
            close = self._bash(root, 'hv_host_memory() { echo "11000 32000"; }; lab_check_memory 8192')
            self.assertEqual(close.returncode, 0, close.stderr)
            self.assertIn("would be left", close.stderr)
            fine = self._bash(root, 'hv_host_memory() { echo "40000 64000"; }; lab_check_memory 8192')
            self.assertEqual(fine.returncode, 0)
            self.assertNotIn("WARNING", fine.stderr)

    def test_trust_check_never_logs_the_password(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            run = self._bash(Path(tmp), 'lab_guest_ps() { cat; }; lab_check_trust HYD-CM1 || true; '
                             'lab_trust_ps | grep -c "Test-ComputerSecureChannel -Repair"')
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertNotIn("P@ss", run.stdout + run.stderr)
            self.assertEqual(run.stdout.strip().splitlines()[-1], "1")

    def test_client_only_plan_reopens_the_client_stage(self) -> None:
        rows = [_row("HYD-DC1", "running"), _row("HYD-CLIENT2", "missing", "client", wanted=True)]
        plan = plan_build(rows, set(), "HYD-DC1")
        self.assertEqual(plan.build, ["HYD-CLIENT2"])
        self.assertFalse(plan.servers)
        self.assertEqual([stage.number for stage in stages_to_reopen(plan)], [6, 7, 8])


class DhcpReservationTests(unittest.TestCase):
    def test_reservations_cover_dhcp_guests_and_record_leases(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ident = root / "lab-identity.tsv"
            ident.write_text(
                "# name\tuuid\tmac1\tmac2\tip\n"
                "HYD-DC1\t11111111-1111-4111-8111-111111111111\t52:54:00:00:00:01\t-\t-\n"
                "HYD-GW1\t22222222-2222-4222-8222-222222222222\t52:54:00:00:00:02\t52:54:00:00:00:03\t-\n"
                "HYD-CM1\t33333333-3333-4333-8333-333333333333\t52:54:00:00:00:04\t-\t10.0.0.60\n"
                "HYD-CLIENT1\t44444444-4444-4444-8444-444444444444\t52:54:00:00:00:05\t-\t-\n",
                encoding="utf-8",
            )
            script = (
                f'set -euo pipefail; source "{repo}/scripts/lib/config.sh"; '
                f'export LAB_IDENTITY_FILE="{ident}" LAB_PREFIX=HYD; '
                'lab_dhcp_guests; echo ---; lab_dhcp_reservations_ps; echo; echo ---; '
                "lab_dhcp_record_leases $'DNS forwarders: 1.1.1.1\\nLEASE HYD-CLIENT1 10.0.0.77\\r\\nLEASE OTHER 10.0.0.9'; "
                "lab_identity_row HYD-CLIENT1"
            )
            run = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=False)
            self.assertEqual(run.returncode, 0, run.stderr)
            guests, ps, after = run.stdout.split("---\n")
            self.assertEqual(guests.split("\n")[:2], ["HYD-CM1 52:54:00:00:00:04 10.0.0.60", "HYD-CLIENT1 52:54:00:00:00:05 -"])
            self.assertNotIn("HYD-DC1", guests)
            self.assertNotIn("HYD-GW1", guests)
            self.assertIn("m='52-54-00-00-00-04';ip='10.0.0.60'", ps)
            self.assertIn("v='HYD-CLIENT1';n='CLIENT1'", ps)
            self.assertIn("Add-DhcpServerv4Reservation", ps)
            self.assertIn("Recorded 10.0.0.77 for HYD-CLIENT1", after)
            self.assertTrue(after.strip().endswith("10.0.0.77"))
            self.assertNotIn("OTHER", ident.read_text(encoding="utf-8"))



@unittest.skipUnless(shutil.which("qemu-img"), "needs qemu-img")
class TidyTests(unittest.TestCase):
    def test_tidy_removes_only_what_can_be_made_again(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            convert = work / "tmp" / "convert"
            zpaq = work / "tmp" / "zpaq"
            extract = work / "source" / "extract"
            organized = work / "tmp" / "organized" / "disks"
            for folder in (convert, extract, organized):
                folder.mkdir(parents=True)
            for name in ("HYD-DC1", "HYD-GW1", "HYD-CM1"):
                (zpaq / name / "Virtual Hard Disks").mkdir(parents=True)
                (zpaq / name / "Virtual Hard Disks" / f"{name}.VHDX").write_bytes(b"x")
                (organized / f"{name}.VHDX").symlink_to(zpaq / name / "Virtual Hard Disks" / f"{name}.VHDX")
            (zpaq / "ServerParent.vhdx").write_bytes(b"x")
            (zpaq / "WindowsParent.vhdx").write_bytes(b"x")
            archive = extract / "Microsoft365DeviceLabKit.zpaq"
            archive.write_bytes(b"x")
            kit = root / "kit.zip"
            kit.write_bytes(b"zip")

            def qcow(name: str) -> None:
                subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", str(convert / f"{name}.qcow2"), "1M"], check=True)

            qcow("HYD-DC1")
            qcow("HYD-GW1")
            (convert / "HYD-CM1.flat.vhdx").write_bytes(b"x")
            (convert / "ServerParent.qcow2").write_bytes(b"x")
            (convert / "conversion-map.tsv").write_text("source\n", encoding="utf-8")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (bin_dir / "virsh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (bin_dir / "virsh").chmod(0o755)
            env_file = root / "lab.env"
            env_file.write_text(f"HYPERVISOR=libvirt\nLAB_WORK_DIR={work}\nLAB_ZIP_PATH={kit}\nLIBVIRT_URI=test:///fake\n",
                                encoding="utf-8")
            env = {k: v for k, v in os.environ.items() if not k.startswith("LAB_")}
            env.update({"PATH": f"{bin_dir}:{os.environ['PATH']}", "LAB_ENV_FILE": str(env_file), "LAB_NONINTERACTIVE": "1"})

            def tidy(*args: str) -> subprocess.CompletedProcess[str]:
                done = subprocess.run(["bash", str(repo / "scripts" / "tidy-work.sh"), *args],
                                      capture_output=True, text=True, env=env, check=False, timeout=60)
                self.assertEqual(done.returncode, 0, done.stderr)
                return done

            dry = tidy("--dry-run")
            self.assertIn("Would remove", dry.stdout)
            self.assertTrue((zpaq / "HYD-DC1").is_dir())
            tidy()
            # DC1 and GW1 are converted; CM1 is not, so its source and the parent stay.
            self.assertFalse((zpaq / "HYD-DC1").exists())
            self.assertFalse((zpaq / "HYD-GW1").exists())
            self.assertTrue((zpaq / "HYD-CM1").is_dir())
            self.assertTrue((zpaq / "ServerParent.vhdx").is_file())
            self.assertTrue((zpaq / "WindowsParent.vhdx").is_file())
            self.assertTrue(archive.is_file())
            self.assertFalse((convert / "HYD-CM1.flat.vhdx").exists())
            self.assertFalse((convert / "ServerParent.qcow2").exists())
            self.assertTrue((convert / "conversion-map.tsv").is_file())
            self.assertFalse((organized / "HYD-DC1.VHDX").is_symlink())
            self.assertTrue((organized / "HYD-CM1.VHDX").is_symlink())
            # With the kit ZIP gone the archive is the only copy, so it stays.
            qcow("HYD-CM1")
            qcow("WindowsParent")
            kit.unlink()
            tidy()
            self.assertFalse((zpaq / "ServerParent.vhdx").exists())
            self.assertFalse((zpaq / "WindowsParent.vhdx").exists())
            self.assertTrue(archive.is_file())
            kit.write_bytes(b"zip")
            tidy()
            self.assertFalse(archive.exists())
            self.assertTrue(all((convert / f"{n}.qcow2").is_file() for n in ("HYD-DC1", "HYD-GW1", "HYD-CM1", "WindowsParent")))
            self.assertIn("Nothing to tidy", tidy().stdout)

    def test_stage_two_extracts_again_and_writes_whole_disks_only(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        phase2 = (repo / "scripts" / "phase2.sh").read_text(encoding="utf-8")
        self.assertLess(phase2.index("--step zpaq --force"), phase2.index("inventory-disks.sh\" --no-prompt"))
        self.assertLess(phase2.index("verify-phase2.sh\""), phase2.index("tidy-work.sh\""))
        convert = (repo / "scripts" / "convert-disks.sh").read_text(encoding="utf-8")
        self.assertNotIn('"$src" "$out"', convert)
        self.assertEqual(convert.count('mv -f -- "$part" "$out"'), 2)
        self.assertIn("tidy-work.sh", (repo / "scripts" / "phase6.sh").read_text(encoding="utf-8"))

class SnapshotTests(unittest.TestCase):
    def _run(self, root: Path, args: list[str], extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        repo = Path(__file__).resolve().parents[2]
        bin_dir = root / "bin"
        bin_dir.mkdir(exist_ok=True)
        fake = bin_dir / "virsh"
        fake.write_text(
            "#!/usr/bin/env bash\n"
            'echo "$*" >> "$FAKE_VIRSH_LOG"\n'
            'case "$3" in\n'
            '  dominfo) [[ "$4" == HYD-DC1 || "$4" == HYD-CM1 ]] && exit 0; exit 1;;\n'
            '  domstate) [[ "$4" == HYD-DC1 || "$4" == HYD-CM1 ]] && { echo "shut off"; exit 0; }; exit 1;;\n'
            '  domblklist) printf " Type   Device   Target   Source\\n file   disk     sda      /vm/$4.qcow2\\n"; exit 0;;\n'
            '  snapshot-list) exit 0;;\n'
            '  version) echo "Running against daemon: 12.10.0"; exit 0;;\n'
            "esac\nexit 0\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        work = root / "work"
        (work / "tmp").mkdir(parents=True, exist_ok=True)
        env_file = root / "lab.env"
        env_file.write_text(f"HYPERVISOR=libvirt\nLAB_WORK_DIR={work}\nLIBVIRT_URI=test:///fake\n", encoding="utf-8")
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["LAB_ENV_FILE"] = str(env_file)
        env["LAB_NONINTERACTIVE"] = "1"
        env["LAB_IDENTITY_FILE"] = str(root / "lab-identity.tsv")
        env["FAKE_VIRSH_LOG"] = str(root / "virsh.log")
        for key in list(env):
            if key.startswith("LAB_CLI_") or key in {"LAB_SNAPSHOTS", "LAB_RUN_STARTED"}:
                env.pop(key)
        env.update(extra or {})
        return subprocess.run(["bash", str(repo / "scripts" / "lab-ctl.sh"), *args],
                              capture_output=True, text=True, env=env, check=False, timeout=60)

    def test_revert_refuses_the_dc_and_needs_a_snapshot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dc = self._run(root, ["revert", "HYD-DC1"])
            self.assertNotEqual(dc.returncode, 0)
            self.assertIn("not reverted on its own", dc.stderr)
            cm = self._run(root, ["revert", "HYD-CM1"])
            self.assertNotEqual(cm.returncode, 0)
            self.assertIn("has no labkit-clean snapshot", cm.stderr)
            other = self._run(root, ["revert", "HYD-GW1"])
            self.assertIn("does not exist", other.stderr)

    def test_auto_takes_checked_vms_of_one_track_and_records_them(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            builds = root / "work" / "tmp" / "vm-builds.tsv"
            builds.parent.mkdir(parents=True)
            builds.write_text(
                "# name\tbuilt_at\tdomain_generation\tverified_at\tsnapshot\n"
                "HYD-DC1\t2026-12-01T10:00:00+11:00\tg\t2026-12-01T11:00:00+11:00\t-\n"
                "HYD-CM1\t2026-12-01T10:00:00+11:00\tg\t-\t-\n",
                encoding="utf-8",
            )
            run = self._run(root, ["snapshot", "--help"])
            self.assertIn("labkit-clean", run.stdout)
            script = str(Path(__file__).resolve().parents[2] / "scripts" / "lab-snapshot.sh")
            env = {**os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}", "LAB_ENV_FILE": str(root / "lab.env"),
                   "LAB_NONINTERACTIVE": "1", "FAKE_VIRSH_LOG": str(root / "virsh.log")}
            env.pop("LAB_SNAPSHOTS", None)
            bare = subprocess.run(["bash", script, "auto"], capture_output=True, text=True, check=False, env=env, timeout=60)
            self.assertNotEqual(bare.returncode, 0)
            self.assertIn("auto servers|clients", bare.stderr)
            # Clients: none exist, nothing to do.
            clients = subprocess.run(["bash", script, "auto", "clients"], capture_output=True, text=True,
                                     check=False, env=env, timeout=60)
            self.assertEqual(clients.returncode, 0, clients.stderr)
            self.assertIn("already has its labkit-clean snapshot", clients.stdout)
            # Servers: DC1 was checked, CM1 was not.
            servers = subprocess.run(["bash", script, "auto", "servers"], capture_output=True, text=True,
                                     check=False, env=env, timeout=60)
            self.assertEqual(servers.returncode, 0, servers.stderr)
            log = (root / "virsh.log").read_text(encoding="utf-8")
            self.assertIn("snapshot-create-as --domain HYD-DC1", log)
            self.assertNotIn("snapshot-create-as --domain HYD-CM1", log)
            self.assertRegex(builds.read_text(encoding="utf-8"), r"HYD-DC1\t.*\tlabkit-clean@")
            # A second run finds nothing left to snapshot.
            again = subprocess.run(["bash", script, "auto", "servers"], capture_output=True, text=True,
                                   check=False, env=env, timeout=60)
            self.assertIn("already has its labkit-clean snapshot", again.stdout)
            off = subprocess.run(["bash", script, "auto", "servers"], capture_output=True, text=True,
                                 check=False, env={**env, "LAB_SNAPSHOTS": "off"}, timeout=60)
            self.assertIn("no labkit-clean snapshots", off.stdout)


class TerminalLookTests(unittest.TestCase):
    def test_checkbox_shows_brackets_by_state(self) -> None:
        from labkit.app import LabApp, LabCheckbox

        async def run() -> None:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "config").mkdir()
                app = LabApp(load_config(root), [])
                async with app.run_test(size=(110, 60)) as pilot:
                    await pilot.pause(0.2)
                    box = app.query_one("#final-state", LabCheckbox)
                    box.value = True
                    self.assertEqual(box._button.plain, "[X] ")
                    box.value = False
                    self.assertEqual(box._button.plain, "[ ] ")

        asyncio.run(run())

    def test_color_system_is_raised_for_truecolor_terms_over_ssh(self) -> None:
        from unittest.mock import patch

        from labkit import __main__ as main

        cases = {
            ("alacritty", ""): "truecolor",
            ("xterm-ghostty", ""): "truecolor",
            ("xterm-kitty", ""): "truecolor",
            ("xterm-256color", ""): None,
            ("alacritty", "truecolor"): None,
        }
        for (term, colorterm), want in cases.items():
            env = {"TERM": term, "COLORTERM": colorterm}
            with patch.dict(os.environ, env, clear=False):
                os.environ.pop("TEXTUAL_COLOR_SYSTEM", None)
                main._pick_color_system()
                self.assertEqual(os.environ.get("TEXTUAL_COLOR_SYSTEM"), want, (term, colorterm))
                os.environ.pop("TEXTUAL_COLOR_SYSTEM", None)
