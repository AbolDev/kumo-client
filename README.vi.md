<div align="center">

[English](README.md) | [فارسی](README.fa.md) | [العربية](README.ar.md) | [Русский](README.ru.md) | **Tiếng Việt** | [简体中文](README.zh-Hans.md) | [繁體中文](README.zh-Hant.md)

<img src="docs/images/banner.png" alt="Ứng dụng VPN Kumo trên Windows và Android, đã kết nối, với danh sách máy chủ công cộng và một gói đăng ký" width="100%">

# Kumo: ứng dụng VPN miễn phí, mã nguồn mở cho Android, Windows, macOS và Linux

Trang web: [kumo-client.ir](https://kumo-client.ir/vi/) · [Telegram](https://t.me/Kumo_Client)

[![release](https://img.shields.io/github/v/release/AbolDev/kumo-client?label=release)](https://github.com/AbolDev/kumo-client/releases/latest) [![downloads](https://img.shields.io/github/downloads/AbolDev/kumo-client/total?label=downloads)](https://github.com/AbolDev/kumo-client/releases) [![stars](https://img.shields.io/github/stars/AbolDev/kumo-client?style=flat)](https://github.com/AbolDev/kumo-client/stargazers) [![license](https://img.shields.io/github/license/AbolDev/kumo-client)](LICENSE) [![Telegram](https://img.shields.io/badge/Telegram-Kumo__Client-26A5E4?logo=telegram&logoColor=white)](https://t.me/Kumo_Client)

</div>

## Kumo là gì?

Kumo là ứng dụng VPN miễn phí, mã nguồn mở cho Android, Windows, macOS và Linux, không cần tạo tài khoản. Ứng dụng tìm các máy chủ công cộng hoạt động được trên mạng của bạn và kết nối với máy chủ nhanh nhất chỉ bằng một chạm. Kumo cũng mở cấu hình và gói đăng ký V2Ray, Xray và sing-box của riêng bạn (VLESS, VMess, Trojan, Shadowsocks, Hysteria2, WireGuard, AmneziaWG, OpenVPN và hơn nữa), cùng loại liên kết mà các ứng dụng V2Ray và sing-box khác dùng. Kumo chạy trên [sing-box](https://github.com/SagerNet/sing-box) và [Xray](https://github.com/XTLS/Xray-core).

## Tải về

<table>
  <tr><th>Hệ thống</th><th>Tải về</th></tr>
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

Không biết chọn tệp Android nào? Dùng **ARM64**, hoặc **Universal** chạy được ở mọi nơi. Bản portable giữ dữ liệu ngay bên cạnh nó.

Ứng dụng không được ký số và không có trên Google Play, nên Play Protect, SmartScreen hoặc Gatekeeper có thể cảnh báo: chạm *More details → Install anyway* (Android), *More info → Run anyway* (Windows), hoặc nhấp chuột phải → *Open* (macOS). Hãy so sánh SHA-256 của tệp với giá trị GitHub hiển thị bên cạnh trong bản phát hành.

## Tính năng

- Kết nối một chạm, tự động chọn máy chủ nhanh nhất, tự động chuyển khi máy chủ ngừng phản hồi.
- Toàn bộ thiết bị (Android) hoặc proxy cục bộ; định tuyến theo ứng dụng, các quốc gia kết nối trực tiếp, quy tắc định tuyến của riêng bạn.
- Máy chủ công cộng miễn phí, cấu hình và gói đăng ký của riêng bạn (liên kết, mã QR, tệp; định dạng Clash, sing-box, Xray và Surge).
- Nhiều giao thức: VLESS, VMess, Trojan, Shadowsocks, Hysteria 1 và 2, TUIC, AnyTLS, WireGuard, AmneziaWG, OpenVPN, SOCKS, SSH, đường hầm DNS (DNSTT, VayDNS, NoizDNS, Slipstream, Soar) và hơn nữa. Cloudflare WARP (qua WireGuard và MASQUE) có sẵn trong ứng dụng.
- Quyền riêng tư: kill switch, DNS nghiêm ngặt, chặn rò rỉ WebRTC, chặn quảng cáo và trình theo dõi, kiểm tra rò rỉ IP và DNS.
- Kiểm tra tốc độ, tốc độ và dung lượng trực tiếp, widget, biểu tượng khay hệ thống, Android TV, bảy ngôn ngữ.

## Cách dùng

1. Mở Kumo và chờ danh sách máy chủ tải xong.
2. Chạm nút kết nối (*Tự động* chọn máy chủ nhanh nhất).
3. Trên Android, cho phép quyền VPN ở lần đầu.

## Nên biết

- Máy chủ công cộng do những người không rõ danh tính vận hành. **Đừng dùng chúng cho ngân hàng hay bất cứ việc gì nhạy cảm.**
- Kumo không có tài khoản và không thấy máy chủ, liên kết hay lưu lượng nào của bạn. Mỗi ngày một lần, ứng dụng gửi một lượt đếm sử dụng ẩn danh: một mã trông như ngẫu nhiên tạo từ mã định danh thiết bị, cùng phiên bản hệ thống và ứng dụng, ngôn ngữ của ứng dụng, ngôn ngữ và cài đặt quốc gia của thiết bị, múi giờ, bộ xử lý, hãng và mẫu thiết bị (như *Dell XPS 15*), tên tệp bạn đã cài (như `kumo-android-universal.apk`), và trên Android là giao diện của điện thoại, trên Linux là môi trường desktop (không lưu địa chỉ IP, số sê-ri hay tên máy tính). Nếu có lỗi, Kumo cũng có thể gửi báo cáo sự cố với cùng công tắc đó: lỗi và vị trí trong mã, phiên bản Kumo và hệ thống, hãng và mẫu thiết bị, trang bạn đang mở, trạng thái VPN và vài dòng cuối của nhật ký riêng của ứng dụng, đã xóa liên kết, địa chỉ, mật khẩu và tên người dùng. Bạn có thể tắt cả hai trong *Cài đặt → Cài đặt ứng dụng*. Xem [chính sách quyền riêng tư](PRIVACY.md).

## Biên dịch từ mã nguồn

Flutter 3.27 (Dart 3.6): `flutter pub get`, `flutter test`. Lõi sing-box và Xray không có trong kho mã: `tools/fetch_unix_core.sh` (Linux, macOS), `tools/fetch_windows_core.ps1` (Windows), `tools/build_libbox.ps1` và `tools/build_xray.ps1` (Android). Quy trình trong `.github/workflows/build.yml` cho thấy toàn bộ quá trình biên dịch.

## Góp ý

Tìm thấy lỗi hoặc có ý tưởng? Hãy mở một [issue](../../issues).

## Ủng hộ Kumo

Kumo miễn phí, không quảng cáo và không cần tài khoản. Nếu muốn ủng hộ, bạn có thể gửi tiền đến một trong các ví này. Chỉ gửi đúng loại tiền ghi ở đây, qua đúng mạng ghi ở đây: địa chỉ của mạng này không nhận từ mạng khác, và tiền gửi sai mạng sẽ mất. Danh sách này cũng có trong ứng dụng (*Cài đặt → Giới thiệu → Ủng hộ Kumo*) và trong [`docs/donate/wallets.json`](docs/donate/wallets.json); hãy đối chiếu trước khi gửi.

- **TON** (mạng TON): `UQApm3onic1pHi7PkvnUx-L_y9vycVJQUHrSXY4T8ksAzGwj`
- **TRX** (mạng TRON): `TN3od12nkirPW6iN2y2RtrD6ERXb1Sws8S`
- **USDT** (mạng BNB Smart Chain, BEP-20): `0x89af99EfAA7D4385aA087705606CDEfb9f532639`
- **BTC** (mạng Bitcoin): `bc1qxgrf78l7t8j9e9lhtm444wyjmeu3d56kp6fdky`
- **LTC** (mạng Litecoin): `ltc1q55y0m367a4av678878l6dzzhf32kpu8vtvyr82`

## Miễn trừ trách nhiệm và giấy phép

Kumo không cung cấp máy chủ và không kiểm soát các máy chủ công cộng mà nó liệt kê. Bạn chịu trách nhiệm tuân thủ pháp luật nơi bạn sống. Phần mềm được cung cấp nguyên trạng. Kumo là phần mềm tự do theo giấy phép **GNU GPL v3.0** và bao gồm một phần của [sing-box](https://github.com/SagerNet/sing-box) và [sing-box-for-android](https://github.com/SagerNet/sing-box-for-android). Trình chặn quảng cáo dùng danh sách chặn của [HaGeZi](https://github.com/hagezi/dns-blocklists) (GPL-3.0; có sẵn một bản *Pro mini*), [OISD](https://oisd.nl), [AdGuard DNS filter](https://github.com/AdguardTeam/AdGuardSDNSFilter), [PersianBlocker](https://github.com/MasterKia/PersianBlocker) và [sing-geosite](https://github.com/SagerNet/sing-geosite); các danh sách quốc gia đi kèm lấy từ [sing-geoip](https://github.com/SagerNet/sing-geoip) (dựa trên dữ liệu GeoLite2 của MaxMind, CC BY-SA 4.0), sing-geosite và [Iran-sing-box-rules](https://github.com/Chocolate4U/Iran-sing-box-rules).
