# SMCNvidiaGPU

<p align="center">
  <img src="assets/smcnvidia-icon-256.png?v=1" width="128" alt="SMCNvidiaGPU logo">
</p>

A VirtualSMC sensor plugin for NVIDIA GPUs on a Hackintosh. It exposes GPU temperature, power draw, per-fan RPM, clocks, VRAM and the PCIe link to iStat Menus and other monitoring tools.

It is injected by OpenCore (`EFI/OC/Kexts/SMCNvidiaGPU.kext`). It does not patch the NVIDIA driver. It needs no background process. All collection happens inside the kext, on the kernel side.

Chinese version: [README.md](README.md)

## What it provides

- GPU core and VRAM temperature
- Average and instant power, TGP, power limit
- Per-fan RPM and limits
- Core, memory and NVD clocks
- GPU and engine utilization
- P-state
- VRAM used and total
- Throttle reasons, ECC, BAR1 (when firmware provides them)
- PCIe generation and width

## Data sources

| Data | Source |
|---|---|
| Temperature | RM thermal query |
| VRAM temperature | RUSD shared memory |
| Clocks | RM clock domains |
| Utilization | RM utilization query |
| P-state | RM perf query |
| VRAM used / total | RUSD |
| Power | RUSD |
| Fan RPM | RUSD fan status |
| PCIe generation | RUSD |
| PCIe width | IOPCIExpressLinkStatus |

Two values are not available: voltage and VBIOS version.

## Menu bar app

The menu bar app shows temperature, utilization and VRAM on one line, and clocks and power on the other. Left click shows readings, including the busiest GPU processes. Right click opens copy, refresh, start at login, menu bar contents and language.

## Tested hardware

- RTX 5080 (GB203), macOS 26.7.1, NullMoth driver 3.0 and GeekAudio 2.8.1 rc3
- MSI Katana 15 B13VFK (RTX 4060 Laptop GPU), macOS 26.7.3

## Compatibility

Verified on macOS 15 and 26. macOS 27 is not supported yet.

## Install

1. Copy `SMCNvidiaGPU.kext` into `EFI/OC/Kexts/`.
2. Add it to `Kernel > Add` in `config.plist`.
3. Reboot.

From the repository:

```bash
# install kext (as root)
./install.sh
# install menu bar app
./app/install.sh
```

Uninstall with `./install.sh --uninstall`. If the machine does not boot, add `nvsensoff=1` to boot-args.

## Build

```bash
VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh
```

## Boot arguments

- `nvsmcforce=1`: force bind when no signature matches (last resort).
- `nvsensoff=1`: load but do not touch the driver.

## Verify

```bash
sysctl kern.nvgpustate kern.nvgputemp kern.nvgpupower kern.nvgpufan
./build/nvstat all
```

## License

MIT. See [LICENSE](LICENSE).
"""
instructions">
Rewrite SMCNvidiaGPU English README without copying from upstream.