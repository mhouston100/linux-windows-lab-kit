# libvirt

Local QEMU/KVM backend. Same menu and six stages as VirtualBox and Proxmox.

`HYPERVISOR=libvirt` selects `scripts/hypervisors/libvirt/` and `config/hypervisors/libvirt/`.

Use **qemu:///system** (Virt-Manager’s system URI). It can create isolated CorpNet and the `default` NAT network. `qemu:///session` cannot.

A live run on this host created, started, and stopped HYD-DC1, HYD-GW1, and HYD-CM1. First-boot set CorpNet addresses and RRAS; DC1 reached the Internet through the gateway with no hand edits.

## Settings

| Setting | Meaning |
|---------|---------|
| `LIBVIRT_URI` | Connection. Default `qemu:///system` |
| `LIBVIRT_VIRTIO_ISO` | virtio-win ISO for the qemu-ga plant. Blank also accepts `PVE_VIRTIO_ISO` |
| `LIBVIRT_RESTORE_WAIT` | Seconds `lab-ctl.sh restore-services` waits for the restore script in each guest. Blank uses `PVE_RESTORE_WAIT`, then 1800 |
| `VM_ROOT` | Per-guest qcow2 folder. Create/start set `711` on the folder and `644` on the disks so `libvirt-qemu` can open them |

Disk: qcow2, OVMF, SATA boot, e1000 NICs, virtio-serial channel `org.qemu.guest_agent.0`. CorpNet is `LAB_PREFIX-LAB_NETWORK_NAME` (default `HYD-CorpNet`). The gateway’s second NIC uses libvirt `default` NAT.

## First boot

Stage 3 mounts each converted qcow2 and plants the same offline payload as Proxmox: qemu-ga files, `C:\Windows\Temp\lab-kit\first-boot.ps1`, and RunOnce plus one-shot autologon. First-boot reads `config/guest-network.tsv`, matches kit hostnames (`DC1` / `GW1`) to topology names (`HYD-DC1` / `HYD-GW1`), sets addresses, finishes DHCP on the DC, and configures RRAS NAT. On the gateway, **full** NAT is the Up NIC with DHCP outside `10.0.0.0/24`; **private** is the other Up NIC. Then it runs the qemu-ga installer.

Time: each guest's hardware clock runs in `LAB_TIMEZONE` (default `Australia/Sydney`, libvirt `<clock offset='timezone'>`), and the plant sets the Windows zone to `LAB_WINDOWS_TIMEZONE` (default `AUS Eastern Standard Time`) in the SYSTEM hive, so Windows reads the clock correctly from the first boot. `LAB_TIME_SOURCE` (default `HYD-DC1`) keeps the hardware clock and announces itself as a reliable time source (W32Time `NoSync`, `AnnounceFlags 5`). Every other guest syncs from the domain (`NT5DS`). A guest whose clock disagrees with the DC cannot complete the planted domain autologon, so first-boot never runs.

Re-arm after a disk has already booted (guests must be off):

```bash
HYPERVISOR=libvirt ./scripts/plant-first-boot.sh
# or replace live disks from the never-booted convert copies:
HYPERVISOR=libvirt ./scripts/plant-first-boot.sh --from-convert
```

Day-to-day control: `HYPERVISOR=libvirt ./scripts/lab-ctl.sh start|stop|status|health`.

HYD-CM1 boots with SQL Server, Configuration Manager and WSUS held (disabled on the disk by stage 3, see `config/hypervisors/proxmox/hold-services.tsv`). `HYPERVISOR=libvirt ./scripts/lab-ctl.sh restore-services` runs `C:\Windows\Temp\pve-ga\restore-held-services.ps1` in every running guest through the guest agent (`guest-exec`, polled with `guest-exec-status`). It puts back the saved start types and starts the services, database first. Guests with nothing held report "Nothing to restore." It is safe to run again when a service did not start the first time.

`lab-ctl.sh set-dns` sets the DC's DNS forwarders from `LAB_DNS_FORWARDERS` through the guest agent and clears its cache. `start` runs it after the last guest is up. See the stage 4 notes in the README.

## Host

Packages: `libvirt`, `qemu-desktop`, `virt-install`, `edk2-ovmf`, `dnsmasq`, and `swtpm` for the clients' TPM 2.0. This account in group `libvirt`. Nested VT-x should be `Y` if you later run Proxmox as a KVM guest (`/sys/module/kvm_intel/parameters/nested`).

```bash
sudo systemctl enable --now virtqemud.socket virtnetworkd.socket virtnodedevd.socket virtstoraged.socket virtlogd.socket virtlockd.socket
```

Clients (stage 7) are qcow2 children of one read-only copy of `WindowsParent` at `VM_ROOT/HYD-WindowsParent/WindowsParent.qcow2`. Each client is `q35` with the Secure Boot build of OVMF (libvirt picks it, and turns SMM on; no keys are enrolled, because stock packages such as Arch's `edk2-ovmf` ship no enrolled variables file, and Windows boots without them) and an emulated TPM 2.0 (`tpm-crb`, swtpm). Before stage 7 changes anything it checks for `swtpm` and defines a throwaway domain (`HYD-labkit-probe`, no disk, never started) to prove that firmware is there, then removes it. Deleting a client also drops its TPM state (`virsh undefine --nvram --tpm`). Host memory is read from `/proc/meminfo` for a local URI and `virsh nodememstats` for another.

**Test connection** opens the URI, checks `/dev/kvm`, and looks for the `default` network. It does not create a guest.

Remote `qemu+ssh://` is not implemented yet (board LV-02).
