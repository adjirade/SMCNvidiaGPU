# nvidia-smi (macOS / NVK edition)

macOS has no official NVIDIA driver and no Linux `nvidia-smi` binary. This tool reads the live data of
the local NVK stack through IOKit and the SMCNvidiaGPU kext sysctls, and prints tables, `-q` sections,
query interfaces and `dmon`/`pmon` sampling views that stay as close to Linux `nvidia-smi` as possible.

It is part of this repository (MIT, the same licence as the kext and menu bar app). It is a **native C
implementation** that links only system frameworks, and needs no Python or third-party runtime.

Tested device: MSI Katana 15 B13VFK (MS-1585) — Intel Core i7-13620H, 16 GB RAM, NVIDIA GeForce RTX
4060 Laptop GPU 8 GB, macOS 26.7.3 (25G342), NVK driver 3.4.

## Two ways to use it

1. With the menu bar app installed, the command is already inside the app bundle. Right-click menu →
   "Install nvidia-smi command", or run:

   ```sh
   /Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus --install-nvidia-smi
   ```

   You can also run it without installing:

   ```sh
   /Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus --nvidia-smi -q
   ```

2. Command only, without the app: run `sudo ./install.sh` in this directory. It compiles the tool and
   installs it to `/usr/local/bin/nvidia-smi`.

## Data sources

- GPU identity: IOKit `IOPCIDevice` (name, `pcidebug` bus number, `VRAM,totalsize`);
- Live data: the kext's `kern.nvg*` sysctls (temperature, power, fans, utilisation, VRAM, clocks,
  P-state, PCIe, ECC, throttle reasons, per-process utilisation);
- If the kext is not loaded, it falls back to NVAccel's `IOAccelerator/PerformanceStatistics`;
- Driver version: `/Library/NullMoth/driver-version`;
- CUDA version: `dlopen` `libcuda.dylib` and `cuDriverGetVersion`; when CUDA is not installed this
  field is `N/A` and the other fields still work.

## Usage

```sh
nvidia-smi                                    # table + processes
nvidia-smi -L                                 # GPU list
nvidia-smi -q                                 # detailed sections
nvidia-smi --query-gpu=name,temperature.gpu,power.draw,utilization.gpu --format=csv,noheader
nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader
nvidia-smi dmon -d 2 -c 10                    # sampling
nvidia-smi pmon -d 2                          # per-process sampling
nvidia-smi -V                                 # version
```

`--query-gpu` supports: `name`, `driver_version`, `cuda_version`, `vbios_version`,
`memory.total/used/free`, `utilization.gpu/memory/encoder/decoder/jpeg/ofa`,
`temperature.gpu/memory`, `fan.speed`, `fan.speed.rpm`, `power.draw`, `power.draw.instant`,
`power.draw.module`, `power.limit`, `tgp`, `clocks.current.graphics/memory/sm`, `pstate`,
`pci.bus_id`, `pcie.link.gen.current`, `pcie.link.width.current/max`,
`ecc.errors.corrected/uncorrected`, `throttle.reasons`, `compute_mode`, `index`.

## Differences from Linux

- **No per-process VRAM**: NVK RUSD samples carry only PID and utilisation, so the GPU Memory column
  in process rows is always `N/A`.
- **UUID / serial / MIG / Persistence Mode / Compute Mode** have no equivalent in NVK and are shown as
  `N/A`, never invented.
- `GR%` is the peak of the last five RUSD `procUtil` samples (the kext polls every 500 ms), not an
  instant value.
- Total VRAM comes from `VRAM,totalsize`; the kext's `nvgvramtotal` is the part NVK can use, and the
  difference is driver reservation.

## Example

```
Sun Dec  6 03:04:00 2026
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 1.2 (NVK)               Driver Version: 3.2           CUDA Version: 12.9     |
|-----------------------------------------+------------------------+----------------------|
| GPU  Name                 Persistence-M | Bus-Id          Disp.A | Volatile Uncorr. ECC |
| Fan  Temp   Perf          Pwr:Usage/Cap |           Memory-Usage | GPU-Util  Compute M. |
|=========================================+========================+======================|
|   0  NVIDIA GeForce RTX 4060 Laptop GPU   Off | 00000000:01:00.0  On | N/A               |
| 31%   48C   P1     66W / 115W           |   3535MiB /  8188MiB  |   91%      Default   |
+-----------------------------------------+------------------------+----------------------+
```
