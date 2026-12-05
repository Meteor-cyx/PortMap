# PortMap

一个轻量原生 macOS 菜单栏工具（Swift + SwiftUI + IOKit，零第三方依赖），按 **MacBook 机身真实物理空间方向** 实时展示每个 MagSafe / USB-C 端口当前接入的供电、视频通道、拓展坞与 USB 外设树。

## 核心特性

- **真实空间拓扑**：右侧对齐机身物理端口（支持一键翻转 USB-C 上下实体顺序），外设与拓展坞通过平滑三次贝塞尔曲线**向左延伸**，所见即所得。
- **零配置硬件自动识别拓展坞**：直接读取 IOKit `IOPort` / `IOUSB` 平面中的 **USB Billboard（`bDeviceClass == 17`）** 与父 Hub 端口的 **`usb-port-type`（不可拆硬件位）**——自动折叠拓展坞内部级联 Hub、区分拓展坞自带网卡/接口与用户外插设备，也支持手动自定义名称与颜色并持久化到 `~/Library/Application Support/PortMap/docks.json`。
- **完整端口状态一目了然**：
  - 物理口编号、连接状态与 Type-C 正反插方向（A面 / B面）；
  - USB-PD 协商功率与电压电流（如 `30W · 20V · 1.50A`）；
  - DisplayPort Alt Mode（仅在真实接通外接显示器时显示）与 Thunderbolt / USB4 隧道；
  - USB 协商速率（`12M` / `480M` / `5G` / `10G`）、关联的 BSD 网络接口（如 `en5` / `en6`）与挂载卷一键安全弹出。
- **事件驱动、免 root 权限**：通过 `IONotificationPort` 监听内核热插拔通知自动刷新，不轮询、不需要辅助功能或管理员权限。

## 系统要求

- macOS 14.0+（已在 Apple Silicon MacBook 上实机验证）
- Xcode Command Line Tools（Swift 6.0+）

## 编译与安装

```bash
git clone https://github.com/Meteor-cyx/PortMap.git
cd PortMap
./scripts/build-app.sh
cp -R build/PortMap.app /Applications/PortMap.app
open /Applications/PortMap.app
```

也可以直接运行内置诊断命令在终端输出当前实机 IOKit 拓扑：

```bash
/Applications/PortMap.app/Contents/MacOS/PortMap --dump
```

## 目录结构

```text
PortMap/
├── Package.swift
├── scripts/
│   └── build-app.sh          # 编译 release 并打包为 build/PortMap.app
└── Sources/PortMap/
    ├── PortMapApp.swift      # NSStatusBar + NSPopover 入口与 --dump CLI
    ├── Models.swift          # 物理端口、USB 树与拓展坞模型
    ├── IOKitScanner.swift    # IOKit IOPort/IOUSB 采集、热插拔监听与安全弹出
    ├── DockStore.swift       # 硬件自动识别、拓展坞配置持久化
    └── PortMapView.swift     # SwiftUI 空间向左贝塞尔树视图
```

## License

[MIT](LICENSE)
