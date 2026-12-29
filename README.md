NOTE: This was written almost entirely by Cursor. I didn't really want to make this project, I was just trying to get a working lab on Linux and I got sick of the bullshit Microsoft trial versions expiring. This should ease that process of re-staging the dev lab quickly.

# Linux Windows Lab Kit

Bash scripts that build a Windows lab on a Linux host from a Microsoft lab ZIP you already have. You supply the archive and the licenses. The repository holds the orchestration only.

- **Three servers.** A domain controller, a Configuration Manager server, and a gateway. They share a lab LAN. The gateway also has a path to the Internet.
- **Six stages.** Extract the archive, convert the Hyper-V disks, create the virtual machines, write the lab account notes, start the machines in order, then check that cleanup will not delete the lab by accident.
- **One screen.** `./scripts/lab.sh` opens a Python menu. Pick the hypervisor, check the settings, then Run all or Run next. Reset and Quit are there too. The keys `a`, `n`, `c`, and `q` do the same things. The stage scripts stay Bash.
- **It picks up where it stopped.** A finished step is skipped until you reset or pass `--force`. Reset removes this lab only. The ZIP and any other virtual machines stay.
- **Platforms**
  - [libvirt](docs/libvirt.md) — local QEMU/KVM. Live run created, started, and stopped the three servers; first-boot set LAN, RRAS, and DHCP
  - [VirtualBox](docs/virtualbox.md) — local VDI; Guest Additions plant
  - [Proxmox](docs/proxmox.md) — API create/start/stop; rsync disks; virtio-win ISO required. Nested under VirtualBox fails; finish on KVM
  - VMware Workstation — pending

The project is independent. It is not affiliated with, endorsed by, or redistributed by Microsoft. You supply the lab ZIP and any licenses the software inside it requires. This repository contains orchestration, templates, and two small .NET tools. It does not contain Windows media, product keys, or passwords.

`HYPERVISOR` in `config/lab.env` selects the backend (`libvirt`, `virtualbox`, or `proxmox`). Shared stages live in `scripts/`. Each backend is under `scripts/hypervisors/` and `config/hypervisors/`. Guides: [libvirt](docs/libvirt.md), [VirtualBox](docs/virtualbox.md), [Proxmox](docs/proxmox.md). `docs/SPEC.md` is the short design note.

## What the lab is

The archive this kit was written against is the Windows 11 25H2 evaluation lab (`Win11_25H2_Lab.zip`, about 32 GB). The scripts follow the lab shape described in that kit's setup guide, restated here in our own words.

| Name | Role | Memory | CPUs | Networks |
|------|------|--------|------|----------|
| HYD-DC1 | Active Directory, DNS, DHCP, Certificate Services | 4 GB | 2 | CorpNet |
| HYD-CM1 | Configuration Manager, SQL Server, WSUS, WDS, ADK | 8 GB | 4 | CorpNet |
| HYD-GW1 | Remote Access, the lab's path to the Internet | 4 GB | 2 | CorpNet and Internet |

CorpNet is the lab LAN. Only the gateway has a second adapter, so the lab can reach the Internet. How those two networks are attached depends on the hypervisor. See [VirtualBox](docs/virtualbox.md), [Proxmox](docs/proxmox.md), or [libvirt](docs/libvirt.md).

The domain, account, and network names come from configuration. The defaults are domain `Corp`, user `LabAdmin`, prefix `HYD`, and network `CorpNet`. The password is whatever you set in `config/lab.env`. The scripts never print it and the file is gitignored.

Client VMs (two domain-joined and two workgroup Windows 11 machines built from `WindowsParent`) are built by the client track when they are ticked in the menu. Bare-metal Autopilot and OSD seats in the original guide are out of scope, and so is the Configuration Manager client on the lab clients (install or push it after the build).

## What a run actually does

`./scripts/lab.sh` is the entry point. On a terminal it opens the Python menu and stays there. Press a key; Enter is not required.

| Key | Action |
|-----|--------|
| `a` | Run every stage that has not passed yet, in order: the server track, then the client track. Stage 3 does not boot a VM |
| `s` | Run the server track (stages 1–5) |
| `l` | Run the client track (stages 6–8). It needs the servers complete |
| `n` | Run the next unfinished stage, starting at stage 1. Stage 3 boots the gateway briefly |
| `c` | Reset this lab, after you confirm |
| `q` | Leave the menu |

The screen is a stack of titled boxes. Hypervisor choice is first, with VirtualBox in the first spot. The next box is that platform's settings. Under it are the lab settings: kit, work directory, domain, account, password, Parallel disks, and Leave lab running after build. Fields you can change are text boxes. Fields you cannot change are plain text. Parallel disks is on unless you turn it off. It converts independent server disks at the same time. The machines still boot one after another. Leave lab running after build is on by default; clear it to have the run stop the lab when it finishes (`LAB_FINAL_STATE=off`). Leaving a field writes `config/lab.env`. A blank password keeps the current one, and the password is never shown. Progress for each stage stays on the screen, grouped by track, with Run all, Servers, Clients, Run next, Reset, and Quit underneath, then the live log. While a stage is running, the settings stay as they were when the stage started. The same lines are appended to `tmp/lab.log` under the work directory (default `/virtualmachines/tmp/lab.log`). That file stays when you quit and when you reset the lab. Interrupt a running stage and the menu comes back; the stage's marker is left unset, so the next run retries it.

Under the lab settings is the VM grid: servers on the left, clients on the right, each with its state and build date. A missing server is always built, so its box is ticked and locked. Tick an existing VM to delete it and build it again in the next run; that choice is not saved. The domain controller cannot be ticked once it exists. A client is built when its box is ticked while it is missing; that choice is saved as `LAB_CLIENTS`. Run all and Run next then rerun only the stages that the missing or ticked VMs need: a server reopens the server track from stage 3 (stage 2 too when its converted disk is gone), a client reopens the client track. Conversion skips disks that are already there and creation skips VMs that exist, so nothing else is touched. Before anything is deleted, the menu lists what will be rebuilt and asks. If the domain controller is missing while other lab VMs still exist, the menu offers **Rebuild all** (every lab VM is deleted and the whole lab is built again: a new domain) or **Cancel**.

The menu asks for sudo only when a stage mounts a guest disk here (VirtualBox stages 3, 4 and 7; Proxmox and libvirt stages 3 and 7). Stage 3 plants `scripts/guest/first-boot.ps1` plus the guest tools. On first logon that script sets CorpNet addresses, RRAS NAT on the gateway, and DHCP options on the DC (`config/guest-network.tsv`), then installs Guest Additions or qemu-ga.

From a shell without a terminal, `./scripts/lab.sh` prints the checklist and exits 0 only when every marker is present.

```bash
./scripts/lab.sh
./scripts/lab.sh --kit /virtualmachines/Kit/Original/Win11_25H2_Lab.zip --dest /virtualmachines
./scripts/lab.sh phase1 --no-prompt
./scripts/lab.sh servers --no-prompt
./scripts/lab.sh clients --no-prompt
./scripts/lab.sh all --no-prompt
./scripts/lab.sh status
```

`--rebuild HYD-CM1[,NAME]` deletes those VMs and builds them again; `--rebuild-all` rebuilds every lab VM. `all`, `servers`, `clients` and `phaseN` also build every missing server and every client in `LAB_CLIENTS`, and refuse to start when the domain controller is missing but other lab VMs exist, unless `--rebuild-all` is given. `./scripts/lab-vms.sh` prints the state of every lab VM.

`phaseN` uses the same dependency rules and exits 1 when the stage is blocked or the script fails. `all` walks stages 1–8, skips stages that already passed, and stops on the first failure; `servers` and `clients` do the same for one track. A run that starts the lab (stage 4 on) ends with `scripts/lab-finish.sh`, which applies `LAB_FINAL_STATE`: `on` (the default) leaves the lab running, `off` stops it. `--leave-off` or `--leave-running` overrides the setting for one run.

Finished steps record a timestamp under `TMP_DIR/.markers`. The next run skips a step while its marker exists, even if you removed the files by hand. `--force` ignores the markers and runs the step again.

## Before you start

1. Copy the example config and set the password. Leave the file uncommitted.

   ```bash
   cp config/lab.env.example config/lab.env
   ```

2. Put the lab ZIP somewhere with a lot of free space. The default path is `/virtualmachines/Kit/Original/Win11_25H2_Lab.zip`. Extraction and the flattened disks need substantially more than the 32 GB archive.
3. Install the host tools, then the menu's Python library. The scripts do not install packages for you. Backend tools are listed in the hypervisor guide.

   ```bash
   ./scripts/check-prereqs.sh
   python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
   ```

| Tool | Used for |
|------|----------|
| `unzip` | Open the lab ZIP |
| `7z` (or `7za`) | Unpack `setup.exe` resources. Do not run `setup.exe` under Wine |
| `zpaq`, or `wine` | Unpack the ZPAQ payload. Native `zpaq` is used when it is installed; otherwise Wine runs the `zpaq.exe` shipped inside the kit. Mono is not required |
| `qemu-img` | Convert VHDX to the hypervisor disk format |
| `dotnet` | Build `tools/VhdxFlatten` and `tools/HiveSet` |
| `python3`, Textual | The menu. Stage scripts stay Bash. Install Textual with the venv command above |

Large media stays under the work directory, default `/virtualmachines`. It does not go into this git repository and it does not need to go under your home directory.

| Path | Role |
|------|------|
| `/virtualmachines/Kit/Original/` | The ZIP you downloaded. The scripts never delete it |
| `/virtualmachines/source` | Immediate unzip of the ZIP |
| `/virtualmachines/tmp` | ZPAQ unpack, setup resources, inventory, converted disks, identity files, markers, `lab.log` |

`--kit` selects the ZIP. `--dest` sets both the work directory and the VM directory for that one command. The menu can save those two directories separately. Flags override `config/lab.env`. A phase script run on its own still asks for the paths; Enter accepts the default. `--no-prompt` or `LAB_NONINTERACTIVE=1` skips those prompts. Proxmox keeps the work directory local and creates the guests on the node. It does not use the VM directory for machine folders.

## Configuration

`config/lab.env.example` lists every setting. `config/lab.env` is the local copy. Hypervisor settings are on the [libvirt](docs/libvirt.md), [VirtualBox](docs/virtualbox.md), and [Proxmox](docs/proxmox.md) pages.

| Setting | Default | Meaning |
|---------|---------|---------|
| `LAB_WORK_DIR` | `/virtualmachines` | Unzip, converted disks, and the log. `source/` and `tmp/` are created under it |
| `SOURCE_DIR` | `/virtualmachines/source` | Immediate unzip |
| `TMP_DIR` | `/virtualmachines/tmp` | Converted disks, markers, and the log |
| `LAB_ZIP_PATH` | the Kit/Original ZIP | Archive for this run |
| `HYPERVISOR` | `virtualbox` | Backend directory name |
| `LAB_PREFIX` | `HYD` | VM name prefix and network prefix |
| `LAB_NETWORK_NAME` | `CorpNet` | Logical LAN name |
| `LAB_PARALLEL` | `1` | Convert independent disks together. `0` converts one at a time |

The lab account is `Corp\LabAdmin` with the password that comes with the kit. It is cached on every guest, so it is not a setting, and `lab.env` does not override it.

Shared lab shape is `config/topology.tsv`: name, role, memory, CPUs, disk, and NICs. Guest OS ids live under `config/hypervisors/<name>/`, so each backend can map the same three servers to its own types. Boot order and the pause after each start are `config/boot-order.tsv`: DC, then the gateway, then CM, with waits of 90, 30, and 60 seconds. CM is last because its first boot is the heaviest.

## Stages

The build runs in two tracks. The **server track** (stages 1–5) ends with every server built, checked and snapshotted: the servers are complete. The **client track** (stages 6–8) starts only then, and only touches clients. Clients come and go far more often than the lab, so the client track can run on its own as often as needed. Each stage checks its own result, and a track is complete only when all of its stages are.

| Track | Stage | Does |
|-------|-------|------|
| Servers | 1 Extract the kit | Unzip the kit and unpack the archive, without `WindowsParent` |
| | 2 Convert server disks | Flatten and convert the server disks only |
| | 3 Create servers | Create the server VMs and prepare their disks; write the operator notes |
| | 4 Start and check servers | Start the servers, check each one, record `VerifiedDate` |
| | 5 Snapshot servers | Take each server's `labkit-clean` snapshot: the servers are complete |
| Clients | 6 Client disk | Extract and convert `WindowsParent`, only when a client is to be built |
| | 7 Build clients | Check, then build, start and check each client; remove any that fail |
| | 8 Snapshot clients | Take each new client's `labkit-clean` snapshot |

### Stage 1 — Extract the kit

The ZIP is only an input. Stage 1 checks prerequisites, then:

1. Unzips the archive into `source/`.
2. Unpacks the ZPAQ payload into `tmp/`, without `WindowsParent.vhdx` (13.6 GB that only clients use; stage 6 extracts it when a client is wanted). This is the long step.
3. Unpacks `setup.exe` resources with `7z`.
4. Organizes disks, original VM trees, and tools into a known layout and writes an inventory.

`./scripts/verify-phase1.sh` checks that layout and writes the stage checkpoint. You can run one extract step with `./scripts/extract-lab.sh --step zip|zpaq|setup|organize`.

### Stage 2 — Convert server disks

The kit's disks are Hyper-V VHDX, and the server disks are differencing disks whose parent is `ServerParent.vhdx`. `qemu-img` cannot open those differencing files on Linux.

1. `scripts/inventory-disks.sh` records each disk and its parent.
2. `tools/VhdxFlatten` walks a differencing chain and writes a flat VHDX. A message that the first open could not find a parent is the tool switching to an explicit parent path. Small checkpoint AVHDX files are skipped on purpose.
3. `qemu-img` converts the flat image to the backend's disk format. VirtualBox uses VDI. libvirt and Proxmox use qcow2. `--format vdi|vmdk|qcow2` overrides that. Each disk logs its start and how many seconds it took. The disk is written as `NAME.qcow2.part` and renamed once complete, so an interrupted run never leaves a half-written disk. The flat intermediate is removed as soon as its conversion is written.
4. The backend checks that it can open the result.

Only the disks named after a server in `config/topology.tsv` are converted; `ServerParent` itself is only read while its children are flattened. `VhdxFlatten` is built only when its Release binary is missing or older than the tool's sources. Converted files land in `tmp/convert`. Parallel disks runs up to three conversions at once.

Once the stage passes, `scripts/tidy-work.sh` removes the extracted disks that are now converted (see [Tidying the work directory](#tidying-the-work-directory)). Keep the converted disks: rebuilds start from them. If stage 2 later has to convert a disk whose extracted copy is gone, it extracts the kit again first (from the kit ZIP if the archive is gone too).

### Stage 3 — Create servers

`scripts/create-lab-vms.sh` loads the backend and creates the servers listed in the topology, then `scripts/prepare-identity.sh` writes operator notes (`tmp/identity/credentials.md`, `first-boot-notes.md`, `summary.env`; no password). Run next boots the gateway briefly, then powers it off. Run all skips that boot. Disk placement, firmware, and what the smoke boot waits for are in the hypervisor guide. A stage 3 that finds a VM's disk but no VM keeps the disk (see the hypervisor guide); remove a leftover disk, or reset, before building that VM again.

**Hardware identity.** The first time a VM is built, its SMBIOS UUID and network adapter MACs are recorded in `config/lab-identity.tsv` (gitignored; a reset keeps it). Every rebuild of that VM reuses them on every backend, so Windows sees the same hardware and a DHCP reservation keeps matching. Delete a VM's row to give it new values on its next build.

**Build info.** Before a new VM's first boot, the kit writes into its disk:

- `HKLM\SOFTWARE\LabKit` (planted as `C:\Windows\Temp\lab-kit\build-info.txt` and written into the registry by the first-boot script, because the offline registry editor can only change keys Windows already has): `BuildDate`, `KitCommit`, `KitZip`, `Role`, `LabPrefix`, `VMName`, `Hypervisor`, `SmbiosUuid`, `Mac1`, `Mac2`, and `DomainGeneration` (new each time the domain controller is built; every other VM records the one it joined). Stage 4 or 7 adds `VerifiedDate`, and the snapshot stage `CleanSnapshot`
- Remote Desktop on, with the default Network Level Authentication. First boot also enables the Remote Desktop firewall rules
- on every VM except the domain controller, `Netlogon\Parameters\DisablePasswordChange=1`, so a member left off for weeks, or restored from a snapshot, still trusts the domain

The same build line (date, kit commit, UUID, MACs) is added to the VM's description on the hypervisor. `tmp/vm-builds.tsv` keeps each VM's build date, domain generation, check and snapshot for the kit itself. On VirtualBox these are planted on the VM's first start, when the Guest Additions are planted; on libvirt and Proxmox, during stage 3.

**Rebuilding.** A rebuilt VM is deleted with its own disk, then built again from the converted kit disk with the same UUID and MACs. A rebuilt server keeps its computer account in the domain. Its kit disk may carry an older machine password than the domain has, so stage 4 checks the domain trust of every running member server and repairs it with the lab account (`Test-ComputerSecureChannel -Repair`). On VirtualBox that check logs on as the lab account, so a server whose trust is already broken has to be repaired by hand. The domain controller is only rebuilt with the whole lab.

**DHCP reservations.** Every lab VM that takes its CorpNet address from DHCP (HYD-CM1 and the clients) gets a reservation on HYD-DC1 for its recorded MAC. The first time such a VM has a lease, `lab-ctl.sh start` (or `set-dns`) reserves that address and records it in the `ip` column of `config/lab-identity.tsv`. After that each start re-creates any reservation that is missing, so a rebuilt VM gets its old address back and a rebuilt domain controller gets every reservation back. Clear a VM's `ip` to let it take a new address.

**DHCP exclusion.** The domain controller's DHCP scope never hands out the addresses in `LAB_DHCP_EXCLUDE` (default `10.0.0.250`, the usual host address on CorpNet for SSH tunnels). First boot adds the exclusion, and `lab-ctl.sh start` and `set-dns` add it again if it is missing. The kit does not put that address on the host.

### Stage 4 — Start and check servers

`scripts/lab-ctl.sh` is the runtime control for the selected hypervisor.

```bash
./scripts/lab-ctl.sh start          # DC, then gateway, then CM, with the waits in boot-order.tsv
./scripts/lab-ctl.sh start --no-wait
./scripts/lab-ctl.sh start --servers   # or --clients: one track only
./scripts/lab-ctl.sh stop --vm HYD-CLIENT1,HYD-CLIENT2   # start, stop and status also take VMs by name
./scripts/lab-ctl.sh stop
./scripts/lab-ctl.sh status
./scripts/lab-ctl.sh health
./scripts/lab-ctl.sh set-dns        # push LAB_DNS_FORWARDERS and LAB_DHCP_EXCLUDE to the running DC
./scripts/lab-ctl.sh exec-ps --vm HYD-CM1 <script.ps1   # run PowerShell in a running guest, elevated
./scripts/lab-ctl.sh revert HYD-CM1           # back to its labkit-clean snapshot
./scripts/lab-ctl.sh snapshot HYD-CM1         # take labkit-clean now (when it has none)
```

`start` boots in the order in `boot-order.tsv` and waits for that backend's guest service. The settle time (90s for the domain controller, then 30s, then 60s) starts when that VM starts. `--no-wait` skips the settle time. It does not skip the guest-service wait, except for a VM that is already running and answering: its first-boot restart is behind it. Stop walks the boot order in reverse. `health` checks that each lab VM is registered, has its disk, and is on CorpNet.

DNS: the DC answers for the lab domain and forwards every other name to `LAB_DNS_FORWARDERS` (the **DNS forwarders** field in the menu). Blank means the DNS servers this machine uses (read from systemd-resolved, NetworkManager, or `resolv.conf`, without loopback, link-local, VPN, or CorpNet addresses), then `LAB_DNS_FALLBACK` (`1.1.1.1`). Guests reach them through the gateway's NAT. Stage 3 plants the list and the DC sets it on its first boot. `start` sets it again once every guest is up and clears the DC's cache, so names that failed while the gateway was still down resolve. `set-dns` does the same on demand after the setting changes.

Stage 4 runs health, then starts the servers (with `--no-wait` except on Proxmox), then checks that every server is running and that each member server still trusts the domain, and records `VerifiedDate` for each server built since its last check. It does not stop the lab.

### Stage 5 — Snapshot servers

Each server checked in stage 4 that has no `labkit-clean` snapshot yet gets one: the kit writes `CleanSnapshot` into the guest's `HKLM\SOFTWARE\LabKit`, shuts the servers down, snapshots them, and starts them again. A snapshot that fails fails the stage. The stage passes when every server is built, checked and snapshotted: the servers are complete. A server rebuilt later reopens stages 3–5, and the client track waits until they pass again. Set `LAB_SNAPSHOTS=off` to build without snapshots; the servers are then complete once checked.

`lab-ctl.sh revert NAME` shuts a VM down and puts it back to its snapshot, then starts it again if it was running. The domain controller is never reverted on its own, because computer accounts made after its snapshot (clients, rebuilt servers) would be lost; rebuild the whole lab instead. Reverting the servers means rebuilding the clients; reverting or rebuilding one client is always safe, and so is reverting one member server. On libvirt the snapshot is an external disk snapshot of the shut-off VM (a `NAME.labkit-clean.qcow2` overlay next to the disk); reverting one needs libvirt 9.9 or later, and the kit warns on an older one. On Proxmox the guest disks' storage has to support snapshots (LVM-thin, ZFS, Ceph, or qcow2).

### Stage 6 — Client disk

When a client is to be built, `scripts/client-disk.sh` extracts `WindowsParent.vhdx` from the kit archive (unzipping the archive again from the kit ZIP if it is gone), converts it, checks it, and removes the extracted VHDX. A converted `WindowsParent` that is already there is kept. With no client to build, nothing is extracted or converted. The stage ends with `tidy-work.sh`, which removes the kit archive once nothing is left to extract.

### Stage 7 — Build clients

Stage 7 builds the clients ticked in the VM grid (`LAB_CLIENTS`) that do not exist yet, plus any existing client ticked for a rebuild. With none to build it passes at once.

| VM | Grid label | Computer name | Kind |
|----|------------|---------------|------|
| HYD-CLIENT1 | Domain Client 1 | CLIENT1 | joined to the lab domain |
| HYD-CLIENT2 | Domain Client 2 | CLIENT2 | joined to the lab domain |
| HYD-CLIENT3 | Workgroup Client 1 | CLIENT3 | workgroup, time from HYD-DC1 |
| HYD-CLIENT4 | Workgroup Client 2 | CLIENT4 | workgroup, time from HYD-DC1 |

`scripts/build-clients.sh` does the work:

1. Checks, before anything is changed: the servers are complete; the servers are started and HYD-DC1 reports its directory, DNS and an active DHCP scope (the domain's DNS name is read from it; the gateway's NAT is checked too, as a warning); the hypervisor host has memory for the new clients (4 GB each, `config/clients.tsv`: it stops when they do not fit and warns when less than 4 GB or 10% of the host would be left); and the backend's client checks (libvirt: `swtpm`, and a throwaway definition that proves Secure Boot firmware is there; VirtualBox: version 7 or later). A failed check changes nothing.
2. Deletes the clients being rebuilt, then removes what any earlier client of the same name left behind: its computer account and DNS records on HYD-DC1, and its device record in Configuration Manager when HYD-CM1 is running (best effort).
3. Creates each client from the generalized `WindowsParent` disk. Only the client's own disk is written: a qcow2 child of one read-only parent copy on libvirt, a reflink copy on VirtualBox, and a child that is flattened and uploaded on Proxmox. The disk gets an answer file (`templates/unattend/client-oobe.xml.tmpl`: computer name, Sydney time zone, the lab password on the built-in Administrator, automatic logon, Remote Desktop on, BitLocker device encryption off), the first-boot script, the guest tools and the build info. Clients use UEFI with Secure Boot firmware and a TPM 2.0 (libvirt: no keys enrolled, which stock OVMF packages do not ship; VirtualBox and Proxmox: Microsoft keys); servers keep plain UEFI.
4. Starts the new clients. Windows setup runs from the answer file; on first logon `first-boot.ps1` joins a domain client to the domain (retrying while the network comes up) or points a workgroup client's clock at HYD-DC1, then installs the guest tools, which restarts the client. The stage then checks each client's name, domain or workgroup, and Remote Desktop, and writes `VerifiedDate`.

A client that is not checked by the end of the stage is removed again (VM, disk and pending build), so the next run builds it from scratch; its first-boot log is saved to `tmp/failed-clients/` first when the guest still answers.

### Stage 8 — Snapshot clients

Each client checked in stage 7 that has no `labkit-clean` snapshot yet gets one, shut down, and is started again if it was running. A snapshot that fails fails the stage.

### Tidying the work directory

`scripts/tidy-work.sh` removes work files that can be made again from the kit ZIP, once what was made from them is in place and opens. Stages 2 and 6 run it when they pass; run it by hand at any time, with `--dry-run` to list without removing.

| Removed | When |
|---------|------|
| `tmp/convert/*.flat.vhdx`, `tmp/convert/ServerParent.*` | always (leftovers; nothing boots from them) |
| `tmp/zpaq/<server>/` | that server's converted disk opens |
| `tmp/zpaq/ServerParent.vhdx` | every server's converted disk opens |
| `tmp/zpaq/WindowsParent.vhdx` | the converted `WindowsParent` opens |
| `source/extract/Microsoft365DeviceLabKit.zpaq` (about 32 GB) | all of the above are converted, and the kit ZIP is still at `LAB_ZIP_PATH` |
| links in `tmp/organized/` | they point at something removed |

The converted disks in `tmp/convert` are kept. VMs are built from them, and on btrfs or XFS the VM disks are block-sharing copies of them, so removing them would free little and make each rebuild convert again. The kit ZIP is never removed. Until a client is built the archive stays, because stage 6 extracts `WindowsParent` from it.

### Reset, and the cleanup safety check

Press `c` in the menu to reset the lab. The menu asks you to confirm, then deletes every lab VM (the servers in `config/topology.tsv` and the clients in `config/clients.tsv`) after powering it off, plus `source/`, and everything under `tmp/` except `lab.log`. The kit ZIP stays. A name is removed only when it is in one of those lists and starts with `LAB_PREFIX`. `config/lab-identity.tsv` is kept, so the next build reuses the same UUIDs and MACs. Folders, registered media, and remote disks follow the hypervisor guide.

```bash
./scripts/cleanup-lab.sh --reset --yes
```

On an interactive terminal that command also asks you to type `YES`. `a` does not run this. After a reset the markers are gone, so the next build starts at stage 1.

`--all-work` still means the VMs plus the scratch trees under `tmp/`, and it leaves `source/` in place. Other flags are `--vms`, `--tmp`, `--convert`, and `--identity`.

`./scripts/check-cleanup.sh` checks, without deleting anything, that `cleanup-lab.sh` refuses to run without `--yes`, refuses to run when nothing is selected, refuses `--reset` without `--yes`, and that the lab VMs are still present afterwards. Run it after changing `cleanup-lab.sh`.

## Repository layout

```text
config/lab.env.example          # copy to lab.env; lab.env is gitignored
config/lab-identity.tsv         # written by stage 3: each VM's UUID and MACs (gitignored)
config/clients.tsv              # client VMs: kind, grid label, memory, CPUs (built when LAB_CLIENTS names them)
config/topology.tsv             # shared VM shape
config/boot-order.tsv           # start order and pauses
config/guest-network.tsv        # CorpNet addresses / RRAS / DHCP for first-boot
config/hypervisors/<name>/      # per-backend guest ids
scripts/lab.sh                  # starts the Python menu
python/labkit/                  # Textual menu, settings, stage runner
scripts/phase1.sh … phase8.sh   # one Bash stage each: 1-5 servers, 6-8 clients
scripts/build-clients.sh        # stage 7 work: checks, build, first boot, check, remove failures
scripts/client-disk.sh          # stage 6 work: extract and convert WindowsParent
scripts/lab-snapshot.sh         # labkit-clean snapshots (stages 5 and 8), lab-ctl snapshot/revert
scripts/check-cleanup.sh        # non-destructive check of cleanup-lab.sh's safety gates
scripts/tidy-work.sh            # remove work files that can be made again (stages 2 and 6)
scripts/lib/                    # config, checklist, hypervisor loader, first-boot plant
scripts/hypervisors/<name>/     # create, control, guest tools plant
scripts/guest/first-boot.ps1    # planted RunOnce: LAN, RRAS, DHCP, then guest tools
scripts/plant-first-boot.sh     # remount disks and re-arm first-boot
templates/                      # identity notes and client unattend
tools/VhdxFlatten/              # differencing VHDX flattener
tools/HiveSet/                  # offline registry writer
third_party/nuget/              # DiscUtils and Registry packages, MIT
docs/SPEC.md                    # short spec
docs/libvirt.md docs/virtualbox.md docs/proxmox.md
```

`scripts/create-lab-vms.sh` and `scripts/lab-ctl.sh` stay the public commands. They load `scripts/hypervisors/$HYPERVISOR/load.sh` and run that backend's create and control scripts.

Build output under `tools/**/bin` and `tools/**/obj` is gitignored. So are `config/lab.env`, archives, and disk images.

## Included software

`third_party/nuget/` holds DiscUtils 0.16.13 (Kenneth Bell, Quamotion, LordMike, and other contributors) and `Microsoft.Win32.Registry` 5.0.0. Both are MIT licensed. The notice is `third_party/nuget/LICENSE.txt`. `nuget.config` resolves those packages from the repository and leaves nuget.org available for the .NET SDK's own targeting packs.

The menu uses [Textual](https://textual.textualize.io/), which is MIT licensed and installed from `requirements.txt`. It is not vendored. The stage scripts stay Bash. There is no Node dependency.

## What is not in git

Lab ZIPs, ZPAQ archives, VHDX and converted disks, `config/lab.env`, and tool build output. Commit those and you would be publishing Microsoft media or a password.
