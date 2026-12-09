# SMCNvidiaGPU

<p align="center">
  <img src="assets/smcnvidia-icon-256.png?v=1" width="128" alt="SMCNvidiaGPU logo">
</p>

黑苹果上的 NVIDIA 显卡 VirtualSMC 传感器插件。把 GPU 温度、功耗、风扇转速、频率、显存和 PCIe 链路提供给 iStat Menus 等监控工具。

通过 OpenCore 注入，不修改 NVIDIA 驱动，也不需要后台进程。

英文版：[README.en.md](README.en.md)

## 提供的数据

- GPU 核心与显存温度
- 平均功耗、瞬时功耗、TGP、功率上限
- 每个风扇的转速与上下限
- 核心、显存、NVD 频率
- GPU 与引擎占用率
- P-State
- 显存已用与总量
- 降频原因、ECC、BAR1（固件提供时）
- PCIe 代数与宽度

## 数据来源

| 数据 | 来源 |
|---|---|
| 温度 | RM 热查询 |
| 显存温度 | RUSD 共享内存 |
| 频率 | RM 时钟域 |
| 占用率 | RM 占用查询 |
| P-State | RM 性能查询 |
| 显存 | RUSD |
| 功耗 | RUSD |
| 风扇 | RUSD 风扇状态 |
| PCIe 代数 | RUSD |
| PCIe 宽度 | IOPCIExpressLinkStatus |

电压与 VBIOS 版本无法读取。

## 菜单栏程序

菜单栏显示温度、占用率、显存与频率、功耗。左键查看读数与占用最高的进程，右键可复制、刷新、开机自启、切换显示内容与语言。

## 测试硬件

- RTX 5080 (GB203)，macOS 26.7.1，NullMoth 驱动 3.0 与 GeekAudio 2.8.1 rc3
- MSI Katana 15 B13VFK (RTX 4060 Laptop GPU)，macOS 26.7.3

## 兼容性

在 macOS 15 与 26 上验证。macOS 27 暂不支持。

## 安装

1. 把 `SMCNvidiaGPU.kext` 拷进 `EFI/OC/Kexts/`。
2. 在 `config.plist` 的 `Kernel > Add` 里添加。
3. 重启。

使用仓库脚本：

```bash
# 安装 kext（需要 root）
./install.sh
# 安装菜单栏程序
./app/install.sh
```

卸载：`./install.sh --uninstall`。无法开机时在 boot-args 加 `nvsensoff=1`。

## 编译

```bash
VSMCDIR=/path/to/VirtualSMC LILUDIR=/path/to/Lilu/Lilu kext/build.sh
```

## 启动参数

- `nvsmcforce=1`：无匹配签名时强制绑定（最后手段）。
- `nvsensoff=1`：加载但不触碰驱动。

## 验证

```bash
sysctl kern.nvgpustate kern.nvgputemp kern.nvgpupower kern.nvgpufan
./build/nvstat all
```

## 许可

MIT，见 [LICENSE](LICENSE)。
"""
instructions">
Rewrite SMCNvidiaGPU Chinese README without copying from upstream.