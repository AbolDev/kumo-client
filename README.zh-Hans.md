<div align="center">

[English](README.md) | [فارسی](README.fa.md) | [العربية](README.ar.md) | [Русский](README.ru.md) | [Tiếng Việt](README.vi.md) | **简体中文** | [繁體中文](README.zh-Hant.md)

<img src="docs/images/banner.png" alt="Kumo VPN 应用在 Windows 和 Android 上已连接，显示公共服务器列表和一个订阅" width="100%">

# Kumo：免费、开源的 VPN 客户端，支持 Android、Windows、macOS 和 Linux

网站: [kumo-client.ir](https://kumo-client.ir/zh/) · [Telegram](https://t.me/Kumo_Client)

[![release](https://img.shields.io/github/v/release/AbolDev/kumo-client?label=release)](https://github.com/AbolDev/kumo-client/releases/latest) [![downloads](https://img.shields.io/github/downloads/AbolDev/kumo-client/total?label=downloads)](https://github.com/AbolDev/kumo-client/releases) [![stars](https://img.shields.io/github/stars/AbolDev/kumo-client?style=flat)](https://github.com/AbolDev/kumo-client/stargazers) [![license](https://img.shields.io/github/license/AbolDev/kumo-client)](LICENSE) [![Telegram](https://img.shields.io/badge/Telegram-Kumo__Client-26A5E4?logo=telegram&logoColor=white)](https://t.me/Kumo_Client)

</div>

## Kumo 是什么？

Kumo 是一款免费、开源的 VPN 客户端，支持 Android、Windows、macOS 和 Linux，无需注册账号。它会找到在你的网络上可用的公共服务器，一键连接到最快的那一个。它也能打开你自己的 V2Ray、Xray 和 sing-box 配置与订阅（VLESS、VMess、Trojan、Shadowsocks、Hysteria2、WireGuard、AmneziaWG、OpenVPN 等），与其他 V2Ray 和 sing-box 客户端使用相同的链接。Kumo 基于 [sing-box](https://github.com/SagerNet/sing-box) 和 [Xray](https://github.com/XTLS/Xray-core)。

## 下载

<table>
  <tr><th>系统</th><th>下载</th></tr>
  <tr><td>Android</td><td>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-android-universal.apk"><img src="https://img.shields.io/badge/APK-Universal-2e7d32?style=flat&logo=android&logoColor=white&labelColor=555555" alt="APK Universal"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-android-arm64-v8a.apk"><img src="https://img.shields.io/badge/APK-ARM64%20(most%20phones)-388e3c?style=flat&logo=android&logoColor=white&labelColor=555555" alt="APK ARM64 (most phones)"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-android-armeabi-v7a.apk"><img src="https://img.shields.io/badge/APK-ARMv7-43a047?style=flat&logo=android&logoColor=white&labelColor=555555" alt="APK ARMv7"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-android-x86_64.apk"><img src="https://img.shields.io/badge/APK-x64-66bb6a?style=flat&logo=android&logoColor=white&labelColor=555555" alt="APK x64"></a>
  </td></tr>
  <tr><td>Windows</td><td>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-windows-x64-setup.exe"><img src="https://img.shields.io/badge/Setup-x64-1565c0?style=flat&logo=windows11&logoColor=white&labelColor=555555" alt="Setup x64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-windows-x64-portable.zip"><img src="https://img.shields.io/badge/Portable-x64-1976d2?style=flat&logo=windows11&logoColor=white&labelColor=555555" alt="Portable x64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-windows-arm64-setup.exe"><img src="https://img.shields.io/badge/Setup-ARM64-2f80d6?style=flat&logo=windows11&logoColor=white&labelColor=555555" alt="Setup ARM64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-windows-arm64-portable.zip"><img src="https://img.shields.io/badge/Portable-ARM64-4d94dd?style=flat&logo=windows11&logoColor=white&labelColor=555555" alt="Portable ARM64"></a>
  </td></tr>
  <tr><td>macOS</td><td>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-universal.dmg"><img src="https://img.shields.io/badge/DMG-Universal-424242?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="DMG Universal"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-arm64.dmg"><img src="https://img.shields.io/badge/DMG-Apple%20silicon-505050?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="DMG Apple silicon"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-x64.dmg"><img src="https://img.shields.io/badge/DMG-Intel-616161?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="DMG Intel"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-universal-portable.zip"><img src="https://img.shields.io/badge/Portable-Universal-757575?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="Portable Universal"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-arm64-portable.zip"><img src="https://img.shields.io/badge/Portable-Apple%20silicon-808080?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="Portable Apple silicon"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-macos-x64-portable.zip"><img src="https://img.shields.io/badge/Portable-Intel-8a8a8a?style=flat&logo=apple&logoColor=white&labelColor=555555" alt="Portable Intel"></a>
  </td></tr>
  <tr><td>Linux</td><td>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-x64.AppImage"><img src="https://img.shields.io/badge/AppImage-amd64-e65100?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="AppImage amd64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-x64.deb"><img src="https://img.shields.io/badge/DEB-amd64-ea5a00?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="DEB amd64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-x64.rpm"><img src="https://img.shields.io/badge/RPM-amd64-ef6c00?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="RPM amd64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-x64-portable.tar.gz"><img src="https://img.shields.io/badge/Portable-amd64-f57c00?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="Portable amd64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-arm64.AppImage"><img src="https://img.shields.io/badge/AppImage-ARM64-f68a1f?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="AppImage ARM64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-arm64.deb"><img src="https://img.shields.io/badge/DEB-ARM64-f89a3a?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="DEB ARM64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-arm64.rpm"><img src="https://img.shields.io/badge/RPM-ARM64-fa9f48?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="RPM ARM64"></a><br>
      <a href="https://github.com/AbolDev/kumo-client/releases/latest/download/kumo-linux-arm64-portable.tar.gz"><img src="https://img.shields.io/badge/Portable-ARM64-fba85a?style=flat&logo=linux&logoColor=white&labelColor=555555" alt="Portable ARM64"></a>
  </td></tr>
</table>

不确定选哪个 Android 文件？选 **ARM64**，或者在所有设备上都能用的 **Universal**。便携版会把数据保存在自身旁边。

这些应用没有代码签名，也不在 Google Play 上，因此 Play Protect、SmartScreen 或 Gatekeeper 可能会发出警告：点击 *More details → Install anyway*（Android）、*More info → Run anyway*（Windows），或右键 → *Open*（macOS）。可以将文件的 SHA-256 与 GitHub 在发布页中显示的值进行比对。

## 功能

- 一键连接，自动选择最快的服务器，服务器无响应时自动切换。
- 整台设备（Android）或本地代理；按应用分流、直连国家、自定义路由规则。
- 免费公共服务器，你自己的配置和订阅（链接、二维码、文件；Clash、sing-box、Xray 和 Surge 格式）。
- 多种协议：VLESS、VMess、Trojan、Shadowsocks、Hysteria 1 和 2、TUIC、AnyTLS、WireGuard、AmneziaWG、OpenVPN、SOCKS、SSH、DNS 隧道（DNSTT、VayDNS、NoizDNS、Slipstream、Soar）等。内置 Cloudflare WARP（WireGuard 与 MASQUE）。
- 隐私：kill switch、严格 DNS、阻止 WebRTC 泄露、拦截广告和跟踪器、IP 和 DNS 泄露测试。
- 测速、实时速度和流量、小组件、托盘图标、Android TV、七种语言。

## 使用方法

1. 打开 Kumo，等待服务器列表加载。
2. 点击连接按钮（*自动* 会选择最快的服务器）。
3. 在 Android 上，首次使用时允许 VPN 权限。

## 须知

- 公共服务器由不明身份的人运营。**不要用它们进行网上银行或任何敏感操作。**
- Kumo 没有账号，也看不到你的任何服务器、链接或流量。它每天发送一次匿名使用统计：一个由设备 ID 生成、看起来随机的代码，以及系统和应用版本、应用语言、设备的语言和国家设置、时区、处理器、设备厂商和型号（如 *Dell XPS 15*）、你安装的文件名（如 `kumo-android-universal.apk`），在 Android 上还有手机的系统界面，在 Linux 上还有桌面环境（不保存 IP 地址、序列号或计算机名）。如果出现故障，Kumo 也可以通过同一个开关发送崩溃报告：错误及其在代码中的位置、Kumo 和系统版本、设备厂商和型号、你所在的页面、VPN 状态以及应用自身日志的最后几行，其中的链接、地址、密码和用户名都会被移除。两者都可以在 *设置 → 应用设置* 中关闭。参见[隐私政策](PRIVACY.md)。

## 从源码构建

Flutter 3.27（Dart 3.6）：`flutter pub get`、`flutter test`。sing-box 和 Xray 内核不在仓库中：`tools/fetch_unix_core.sh`（Linux、macOS）、`tools/fetch_windows_core.ps1`（Windows）、`tools/build_libbox.ps1` 和 `tools/build_xray.ps1`（Android）。完整的构建过程见 `.github/workflows/build.yml`。

## 反馈

发现 bug 或有想法？请提交 [issue](../../issues)。

## 支持 Kumo

Kumo 免费、无广告、无需账号。如果你想支持它，可以向下面的钱包捐赠。请只发送这里写明的币种，并走这里写明的网络：一个网络的地址收不到另一个网络的转账，发错的资产会丢失。同样的列表也在应用中（*设置 → 关于 → 支持 Kumo*）和 [`docs/donate/wallets.json`](docs/donate/wallets.json) 里；转账前请核对。

- **TON**（TON 网络）：`UQApm3onic1pHi7PkvnUx-L_y9vycVJQUHrSXY4T8ksAzGwj`
- **TRX**（TRON 网络）：`TN3od12nkirPW6iN2y2RtrD6ERXb1Sws8S`
- **USDT**（BNB Smart Chain 网络，BEP-20）：`0x89af99EfAA7D4385aA087705606CDEfb9f532639`
- **BTC**（Bitcoin 网络）：`bc1qxgrf78l7t8j9e9lhtm444wyjmeu3d56kp6fdky`
- **LTC**（Litecoin 网络）：`ltc1q55y0m367a4av678878l6dzzhf32kpu8vtvyr82`

## 免责声明与许可证

Kumo 不提供服务器，也不控制它列出的公共服务器。你需要自行遵守所在地的法律。本软件按原样提供。Kumo 是基于 **GNU GPL v3.0** 的自由软件，包含 [sing-box](https://github.com/SagerNet/sing-box) 和 [sing-box-for-android](https://github.com/SagerNet/sing-box-for-android) 的部分代码。广告拦截使用 [HaGeZi](https://github.com/hagezi/dns-blocklists)（GPL-3.0；内置一份 *Pro mini*）、[OISD](https://oisd.nl)、[AdGuard DNS filter](https://github.com/AdguardTeam/AdGuardSDNSFilter)、[PersianBlocker](https://github.com/MasterKia/PersianBlocker) 和 [sing-geosite](https://github.com/SagerNet/sing-geosite) 的拦截列表；随附的国家列表来自 [sing-geoip](https://github.com/SagerNet/sing-geoip)（基于 MaxMind 的 GeoLite2 数据，CC BY-SA 4.0）、sing-geosite 和 [Iran-sing-box-rules](https://github.com/Chocolate4U/Iran-sing-box-rules)。
