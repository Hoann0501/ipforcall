# IPForCall — Hệ thống Video Call HD tối ưu cho iPhone Jailbreak & Web

Hệ thống truyền video camera trước sắc nét kết hợp đàm thoại 2 chiều toàn phần (full-duplex audio) dành riêng cho 1 máy iPhone đã Jailbreak (Dopamine + TrollStore) kết nối tới trình duyệt Web, tối ưu chế độ **Ngủ đông (Standby)** tiết kiệm pin tối đa và điều khiển bật/tắt từ xa Camera, Micro, Loa iPhone ngay cả khi khóa màn hình hoặc chuyển sang ứng dụng khác.

---

## 1. Kiến trúc tổng thể

- **Backend, Web Viewer & Web Admin (`server/`):** Node.js thuần (**0 dependency ngoài**), chạy độc lập qua PM2 (`ipforcall`), gồm:
  - **Web Viewer (`/`):** Giao diện tối giản chia 2 khu vực rõ ràng (`Điều khiển từ xa iPhone` và `Điều chỉnh trên Web này`), hỗ trợ PC và trình duyệt điện thoại, đăng nhập bằng **Tên phòng + Mật khẩu phòng**.
  - **Web Admin (`/admin`):** Quản trị riêng tư giúp thay đổi cặp **Tên phòng + Mật khẩu phòng**, đổi mật khẩu Admin, xem trạng thái Ngủ đông/Pin/Nhiệt độ iPhone và ngắt kết nối trình duyệt cũ nếu cần.
  - **WebSocket Signaling (`/ws/call`) & ICE TURN (`/api/ice-config`, `/api/host-ice-config`):** Duy trì kết nối Ngủ đông siêu nhẹ, đồng bộ trạng thái 2 chiều và cấp credential `coturn` động bằng HMAC-SHA1.
- **App iOS (`ios-app/`):** Swift 5 + UIKit (iOS 15+ `arm64`), giao diện điều khiển 1 màn hình tối giản:
  - Khi **Tắt dịch vụ**: đóng hoàn toàn WebSocket, camera, micro và WebRTC.
  - Khi **Bật dịch vụ** (3 công tắc Camera / Micro / Truyền âm thanh đều tắt): chỉ giữ kết nối chờ lệnh ở trạng thái **Ngủ đông**, không bật phần cứng camera/audio.
  - Hỗ trợ tắt đèn nền phần cứng IPS LCD trực tiếp với 5 lớp failsafe mở lại màn hình.
- **Rootless Tweak (`ios-tweak/`):** `com.ipforcall.backlight` (Dopamine + ElleKit):
  - Hook `mediaserverd`, `SpringBoard` và tiến trình app để giữ kết nối Ngủ đông, cho phép khởi động/tắt Camera, Micro, Loa từ xa ngay cả khi iPhone khóa màn hình hoặc thoát ra app khác, đồng thời điều khiển đèn nền an toàn.

---

## 2. Cơ chế mở lại màn hình an toàn (5 lớp Failsafe)

1. **Nhấn nút Tăng âm lượng 3 lần liên tiếp** (trong 1.5 giây) -> khôi phục đèn nền tức thì.
2. **Nhấn giữ góc dưới bên phải màn hình trong 3 giây** -> rung phản hồi và mở lại màn hình.
3. **Bấm nút Nguồn (Power) hoặc nút Home vật lý** -> `SpringBoard` tự động khôi phục độ sáng `100%`.
4. **Watchdog 25 giây & Hook thoát App** -> tự khôi phục đèn nền nếu app đóng hoặc ngừng phản hồi.
5. **Nút Bật/Tắt đèn nền** ngay trong màn hình chính của app.

---

## 3. Cấu hình & Triển khai (Ẩn toàn bộ IP/Domain khỏi Git)

> **Lưu ý bảo mật:** Không đưa IP VPS, tên miền thật hoặc khóa thiết bị vào các file theo dõi trên Git. Toàn bộ thông số thật được lưu cục bộ trong file `.deploy.env` (đã đưa vào `.gitignore`) và GitHub Actions Secrets.

### Bước 1: Tạo DNS trên Cloudflare (hoặc nhà cung cấp DNS)
Thêm 2 bản ghi **A Record** trỏ về `<YOUR_VPS_IP>` trên domain `example.com`:
- `call.example.com` -> `<YOUR_VPS_IP>` (Proxied hoặc DNS-only).
- `turn.example.com` -> `<YOUR_VPS_IP>` (**Bắt buộc chọn DNS-only**, vì proxy HTTP không chuyển tiếp UDP cho TURN).

### Bước 2: Tạo file cấu hình deploy cục bộ & Deploy lên VPS
Tại `<project-dir>`, sao chép `server/deploy/.deploy.env.example` thành `server/deploy/.deploy.env` và điền thông số thật:
```env
IPFORCALL_VPS_HOST=<YOUR_VPS_IP>
IPFORCALL_VPS_USER=root
IPFORCALL_DOMAIN=call.example.com
IPFORCALL_TURN_DOMAIN=turn.example.com
IPFORCALL_HOST_DEVICE_KEY=<YOUR_DEVICE_KEY>
```
Sau đó chạy script deploy trong PowerShell:
```powershell
.\server\deploy\deploy_vps.ps1
```
Script sẽ tự upload `server/`, cài `coturn` + Caddy block cho domain cấu hình (có `caddy validate` trước khi reload) và khởi chạy PM2 `ipforcall`.

### Bước 3: Cấu hình GitHub Actions Secrets để build `.ipa` & `.deb`
Trong GitHub Repository -> **Settings -> Secrets and variables -> Actions**, thêm 2 Repository Secrets:
- `IPFORCALL_SERVER_URL`: `https://call.example.com`
- `IPFORCALL_DEVICE_KEY`: `<YOUR_DEVICE_KEY>` (khớp với `HOST_DEVICE_KEY` trong `/var/www/ipforcall/.env` trên VPS)

Sau khi push code trong `ios-app/` hoặc `ios-tweak/` (hoặc chạy tay `workflow_dispatch`), GitHub Actions sẽ nhúng Secret lúc build để xuất bản `IPForCall.ipa` và `IPForCallBacklight.deb`.

### Bước 4: Cài đặt lên iPhone Jailbreak
1. **Qua dây USB (OpenSSH + TrollStoreHelper):**
   ```powershell
   .\scripts\install_usb.ps1
   ```
2. **Hoặc cài thủ công:** cài `IPForCall.ipa` bằng **TrollStore**, và cài `IPForCallBacklight.deb` bằng **Sileo** rồi Respring.
