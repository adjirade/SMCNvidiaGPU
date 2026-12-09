# SMCNvidiaGPU

<p align="center">
  <img src="assets/smcnvidia-icon-256.png?v=1" width="128" alt="SMCNvidiaGPU logo">
</p>

A VirtualSMC sensor plugin for NVIDIA GPUs on a Hackintosh. It exposes GPU temperature, power draw, per-fan RPM, clocks, VRAM and the PCIe link to iStat Menus and other monitoring tools.

It is injected by OpenCore (`EFI/OC/Kexts/SMCNvidiaGPU.kext`). It does not patch the NVIDIA driver. It needs no background process. All collection happens inside the kext, on the kernel side.


## Table of contents

- [What it provides](#what-it-provides)
- [Data sources](#data-sources)
- [Menu bar app](#menu-bar-app)
- [Tested hardware](#tested-hardware)
- [Compatibility](#compatibility)
- [Install](#install)
- [Build](#build)
- [Boot arguments](#boot-arguments)
- [Verify](#verify)
- [What is exposed](#what-is-exposed)
- [License](#license)
- [Acknowledgements](#acknowledgements)

## What it provides

- GPU core temperature and VRAM temperature
- Average power, instant power, TGP, power limit
- Per-fan RPM and RPM limits
- Core clock, memory clock, NVD clock
- GPU and engine utilization
- P-state
- VRAM used and total
- Throttle reasons, ECC, BAR1 (when firmware provides them)
- PCIe generation and width

## Data sources

| Data | Source |
|---|---|
| Temperature | RM thermal query |
| VRAM temperature | RUSD shared memory (GDDR7 on GB203, 15-20 C above core) |
| Core / memory / NVD clocks | RM clock domains |
| Utilization and engine load | RM utilization query |
| P-state | RM perf query |
| VRAM used / total | RUSD |
| Average power, instant power, TGP, power limit | RUSD |
| Per-fan RPM | RUSD fan status |
| Throttle reasons, ECC, BAR1 | RUSD (when firmware fills them) |
| PCIe generation | RUSD |
| PCIe width | IOPCIExpressLinkStatus |

RUSD is shared memory maintained by GSP firmware. Only the driver can create it. The kext creates and reads it through the driver's own kernel entry points. RM control commands are issued by the kext through the driver's internal client.

Two values are not available: voltage (`osGetGpuRailVoltage` and siblings return `0x56`) and VBIOS version (card ROM is not decoded).

## Menu bar app

The menu bar shows temperature, utilization and VRAM on one line, and clocks and power on the other. Left click shows readings, including the busiest GPU processes. Right click holds copy, refresh, start at login, menu bar contents and language.

- Power and temperature carries core and VRAM temperature side by side, both colour-coded as they heat up (core 60/75 C, VRAM 80/92 C). The VRAM row hides itself when the card reports none.
- Fan rotors are drawn per controller at real speed and are off by default (right-click -> Menu bar -> Fans).
- Fans wired in parallel share one reading. A stopped controller keeps its row, marked "stopped".
- Laptops whose card reports no fan fall back to system SMC fans. Desktop cards never do.
- A separate Metal support row under the header shows the Metal device version.
- Temperatures follow the system setting (System Settings -> General -> Language and Region -> Temperature).
- The Engines row carries all five engines (FB / enc / dec / JPG / OFA). When the driver clamps the power limit the row reads "effective <- requested". On laptops with the driver's power budget (`nvrmtgp=1`) a Power budget row says whether it follows mains or battery.

## App features

The menu bar app is more than a sensor display. It also includes:

- CPU status readout (temperature, P/E MHz, package limits, AC state) via IntelHybridCores sysctls.
- System stats: CPU load, memory, disk, network, battery.
- Cleaner: scans junk files, startup items, login items.
- NTFS read-write switch: mount NTFS volumes read-write on demand using a helper.
- Desktop widget: small floating panel with GPU/CPU stats.
- Dashboard: full window with tabs for GPU, CPU, NTFS, cleaner, etc.
- MysticLight: control MSI Mystic Light RGB.
- SMC fans: read system SMC fans on laptops without GPU fan report.
- Panel controller and tool window for advanced controls.

## Tested hardware

- RTX 5080 (GB203), macOS 26.7.1, NullMoth driver 3.0 (NVIDIA 620.70.06) and GeekAudio 2.8.1 rc3 (with #479 telemetry)
- MSI Katana 15 B13VFK
  - GPU: NVIDIA GeForce RTX 4060 Laptop GPU, 8 GB VRAM, PCIe x8, Metal 4
  - CPU: 13th Gen Intel Core i7-13620H (10 cores, 16 threads)
  - RAM: 16 GB
  - Display: 1920x1080 @ 144 Hz
  - macOS: 26.7.3 (25G342)
  - Disk write: ~314 MB/s, read: ~3062 MB/s (dd, 256 MB)
  - CPU bench (openssl speed -multi 16 sha256): 2365138.37k

## Compatibility

Verified on macOS 15 and 26. macOS 27 is not supported yet.

Driver builds tested on RTX 5080 (GB203) with the NullMoth driver:

| Driver | Status | Binding table |
|---|---|---|
| 2.5.4 | tested | - |
| 2.6.2 | tested | 2.6.2 |
| 2.6.3 | tested | 2.6.3 |
| 2.6.4 | tested | 2.6.4 |
| 2.6.6 | tested | 2.6.6 |
| 2.7.1 | tested | 2.7.1 |
| 2.7.2 | tested | 2.7.2 |
| 2.8 / 2.8.1 (upstream) | tested | 2.8 |
| 2.8.1 (GeekAudio rc3) | tested | 2.8.1 |
| 2.9 | tested | 2.9 |
| 3.0 | tested | 3.0 |

Untested builds are skipped while upgrading.

Driver 2.7.2 and later no longer publish the kernel address as a phys-for-va property. From kext 1.8 on the address comes from the `nvDisplayPointers` platform function the driver offers to kernel clients, with two fallbacks. Kext 1.7 and older cannot locate the driver on 2.7.2, so every sensor stays empty (no crash, no wrong calls).

## Install

1. Copy `SMCNvidiaGPU.kext` into `EFI/OC/Kexts/`.
2. Add it to `Kernel > Add` in `config.plist` (OCAT or ProperTree will do).
3. Reboot.

From the repository, the script can do it for you (it mounts the ESP, edits `config.plist` and cleans up old files):

```bash
# as root
./install.sh
# menu bar app into ~/Applications, no root needed
./app/install.sh
# reboot
```

Uninstall with `./install.sh --uninstall`. If the machine no longer boots, add `nvsensoff=1` to boot-args.

Driver updates change the kernel offsets, so the binding table has to be regenerated from the installed NVRM and the kext reinstalled. The kext ships binding tables for several driver builds, so an older driver keeps working. When a build has no table yet, the `nvsmcforce=1` boot argument binds anyway, skipping the signature check (wrong addresses can panic the kernel, so it is a last resort). Building needs the VirtualSMC and Lilu sources:

```bash
VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh              # release
MODE=debug VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh  # debug
```

## Boot arguments

Add these to OpenCore's `boot-args`:

- `nvsmcforce=1`: bind even when no signature matches after a driver update. The entry checks are skipped and the closest table is picked by its anchor. Wrong addresses can panic the kernel, so it is a last resort.
- `nvsensoff=1`: the kext loads but never touches the driver.

## Verify

```bash
sysctl kern.nvgpustate kern.nvgputemp kern.nvgpupower kern.nvgpufan
sysctl kern.nvgpupciegen kern.nvgpupciewidth
./build/nvstat all
```

- `waiting for the NVRM service` in `kern.nvgpustate`: the driver is not up.
- `does not match`: the driver version and the binding table disagree, so rebuild the kext.
- `kern.nvgpurusddump` dumps the whole RUSD block in hex, which is how undecoded fields are found.

## What is exposed

SMC keys:

| Key | Content |
|---|---|
| `TG0D` `TG0P` `TG0d` `TG0p` | GPU temperature (sp78) |
| `F2Ac` `F3Ac` | GPU fan 1/2 RPM (fpe2) |
| `F2Mn` `F2Mx` `F3Mn` `F3Mx` | RPM limits |
| `F2ID` `F3ID` | Fan names (ch8*) |

The GPU accelerator node's `PerformanceStatistics` also carries `Core Clock(MHz)`, `Memory Clock(MHz)`, `Device Utilization %`, `Fan Speed(RPM)`, `Fan Speed(%)`, `Total Power(W)`, `vramUsedBytes` and other keys iStat Menus reads.

Scripts or other tools can read the sysctls directly (none of this goes into SMC, so iStat cannot show it):

| Key | Content |
|---|---|
| `kern.nvgputemp` `nvgpupower` `nvgpufan` `nvgutil` | temperature, average power, fan RPM, utilisation |
| `kern.nvgvramused` `nvgvramtotal` | VRAM used / total (MB) |
| `kern.nvggpcclk` `nvgdramclk` `nvgpstate` | core clock, memory clock, p-state |
| `kern.nvgutilfb` `nvgutilenc` `nvgutildec` | memory-bandwidth / encoder / decoder utilisation |
| `kern.nvgpuprocpid0..4` `nvgpuprocutil0..4` `nvgpuprocraw0..4` | busiest GPU processes (pid, integer %, raw x100) |
| `kern.nvgpuvramtemp` | VRAM temperature in C (0 when the card reports none) |
| `kern.nvgputhermstat` `nvgputhermcount` `nvgputhermraw` | driver-side thermal sensor probe |
| `kern.nvgpudiscover` | how the driver was located |

`nvgputhermstat` is 1 when the driver accepted the thermal query and `nvgputhermcount` is the sensor count (1 on this GB203: the GPU sensor only).

## Relationship to the NVIDIA driver

An open pull request adds power, clock and fan sampling to NVRM itself. Its sensor selection and monitoring key names follow this project (MIT, credited in that repository's NOTICE and licenses).

The two do not conflict and do different jobs: the driver-side path mainly writes IORegistry `PerformanceStatistics`; temperature and per-fan RPM still reach iStat Menus through this kext's SMC keys, and the menu bar app reads the `kern.nvgpu*` sysctls this kext publishes.

Driver builds carrying the telemetry publish their own GPU fan SMC keys, appended after the existing inventory. When that property is present this kext reports 0 on the slots it adopted, so fan lists do not show the GPU twice.

## Experimental options and the readings

Three of driver 2.9's experimental features change what this tool shows, and that is expected:

- `nvrmaspm=1` (idle link power saving) and `nvrtd3=1` (GPU deep sleep) drop the PCIe link to Gen1 and the power draw to single digits while idle. The menu shows the current link and the current draw, and both return as soon as there is work.
- `nvrmtgp=1` (laptop power budget) adjusts the power limit with the power source: the limit row then reads `effective <- requested` and a Power budget row says whether it follows the mains or the battery.
- On AMD desktops the SMC plugin for motherboard fans owns those fans. The GPU fans stay on this kext's keys, and when the driver publishes its own fan keys this kext steps aside, so nothing is listed twice.

## Release assets

- `SMCNvidiaGPU.kext.zip`: pre-built kext for OpenCore.
- `SMCNvidiaGPUStatus.app.zip`: menu bar app.
- `install.sh`: installs kext to ESP and edits config.plist.
- `app-install.sh`: installs menu bar app to ~/Applications.
- `build.sh`: build script (needs VirtualSMC and Lilu sources).

## Screenshots

![Menu bar](assets/screenshots/menubar.png)

![Status bar](assets/screenshots/bar.png)

![Desktop widget](assets/screenshots/widget.png)

![Tools window](assets/screenshots/tools.png)

![Dashboard](assets/screenshots/dashboard.png)

## License

MIT, see [LICENSE](LICENSE). RUSD structures and the PCIe bit fields come from NVIDIA open-gpu-kernel-modules (MIT).

## Acknowledgements

This project builds on other people's work:

- VirtualSMC and Lilu for the plugin SDK and the kext infrastructure.
- OpenCore, which lets a third-party kext load before NVRM.
- NVIDIA open-gpu-kernel-modules for the RUSD shared memory layout and the PCIe bit fields.
- nullmoth/nvidia-macos-driver, the NVRM build used here and the source of every offset and machine-code signature in the binding table.
- iStat Menus, whose keys and display rules defined what this plugin had to publish.

Special thanks to Cheng-02, who contributed the driver 2.8 binding table (PR #1); it was verified byte for byte here and merged into the fallback tables.

And everyone who has wrestled with graphics and sensors on a Hackintosh.
"""
instructions">
Expand SMCNvidiaGPU English README with full detail, no copy from upstream.