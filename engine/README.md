# VPS Backup / Restore Engine

Mục tiêu: nếu nhà cung cấp A xóa VPS 1, bạn vẫn dựng lại được toàn bộ hệ thống trên VPS 2 (nhà cung cấp B)
chỉ với repo URL + khóa + mật khẩu. Backup chạy **mỗi 6 giờ**, lưu **ngoài A**, mã hóa, và A không xóa được.

```
VPS 1 (A) --restic, mỗi 6h--> bucket S3 (nhà cung cấp C, Object Lock) <--đọc-- VPS 2 (B) restore.sh
                                   ^
                          máy admin: prune.sh / check.sh / deadman.sh (khóa admin)
```

## 1. Chuẩn bị nơi lưu (Backblaze B2 hoặc S3 tương thích)

1. Tạo bucket ở nhà cung cấp **C** (không phải A, không phải B), bật **Object Lock** (chế độ Governance/Compliance,
   retention mặc định ngắn hơn chính sách giữ bản, ví dụ 7 ngày).
2. Tạo 2 application key:
   - **Khóa append-only cho VPS 1:** chỉ `listFiles`, `readFiles`, `writeFiles`, **không có `deleteFiles`**.
   - **Khóa admin:** đầy đủ quyền, chỉ để trên máy admin (một VPS nhỏ ở B hoặc máy của bạn), **không bao giờ để trên VPS 1**.
3. Tạo **restic password** dài ngẫu nhiên. **Lưu bản sao ngoài VPS 1** (password manager + bản in). Mất mật khẩu = mất toàn bộ backup.
4. Thử trước bằng bucket tạm: khóa không có `deleteFiles` có thể để lại file lock cũ; `prune.sh` tự chạy `restic unlock` để dọn.

## 2. Cài trên VPS 1

```bash
sudo install -d -m 700 /etc/vps-backup
sudo cp engine/backup.conf.example /etc/vps-backup/backup.env && sudo chmod 600 /etc/vps-backup/backup.env   # điền giá trị
echo '<restic password>' | sudo tee /etc/vps-backup/restic.pass >/dev/null && sudo chmod 600 /etc/vps-backup/restic.pass
sudo ./install.sh --dry-run    # xem kế hoạch
sudo ./install.sh              # cài, khởi tạo repo, chạy backup đầu tiên, bật timer 6h
```

Xem trạng thái: `systemctl list-timers vps-backup.timer`, `journalctl -u vps-backup -n 100`.
Mã thoát của `backup.sh`: `0` ổn, `1` một phần (đã có snapshot nhưng có dump lỗi / có dữ liệu chưa được phủ / file không đọc được), `2` lỗi (không có snapshot).
Mỗi snapshot chứa `coverage.txt`: dòng `UNCOVERED` là dữ liệu có trạng thái mà chưa được backup. Cần xử lý.

Engine **tự dò** container, volume, bind mount, database (Postgres, MySQL/MariaDB, Mongo, Redis, SQLite), service systemd, package, cổng đang mở.
Dịch vụ mới cài thêm (trong Docker hay trực tiếp trên máy) được backup tự động; nếu engine không biết cách xử lý, nó cảnh báo `UNCOVERED`.
Plugin riêng cho ứng dụng đặc thù nằm ở `plugins.d/` (có sẵn: GitLab, Infisical/awa-identity, Portainer, cloudflared).

## 2b. Cài nhanh bằng curl/wget (từ git.awatrust.vn)

Trên VPS 1, **luôn chạy `--dry-run` trước**:

```bash
curl -fsSL https://git.awatrust.vn/awa/os-replica/-/raw/main/engine/bootstrap.sh | sudo bash -s -- --dry-run
curl -fsSL https://git.awatrust.vn/awa/os-replica/-/raw/main/engine/bootstrap.sh | sudo bash          # cài thật
```

Cách an toàn hơn cho production (tải về, đọc, ghim phiên bản và kiểm checksum rồi mới chạy):

```bash
curl -fsSLo bootstrap.sh https://git.awatrust.vn/awa/os-replica/-/raw/<TAG>/engine/bootstrap.sh && less bootstrap.sh
sudo REF=<TAG> EXPECTED_SHA256=<sha256 của tarball> bash bootstrap.sh --dry-run
```

- Repo private: đặt `GIT_TOKEN=<token chỉ đọc>` (được gửi qua stdin của curl, không nằm trên dòng lệnh).
- Nếu chưa có `/etc/vps-backup/backup.env`, script hỏi trên terminal: repo, khóa B2, mật khẩu restic (không echo, không vào history).
- `wget` dùng được khi không cần token. Không bao giờ truyền khóa hoặc mật khẩu qua biến môi trường trên dòng lệnh.
- `pipe vào bash` tin hoàn toàn vào server git: hãy ghim `REF` về tag/commit đã review.

## 2c. Xem nhanh tình trạng: `vpsbk`

Sau khi cài, trên VPS 1 gõ (cần sudo vì đọc cấu hình):

```
sudo vpsbk                 # = vpsbk status: HEALTHY / WARN / FAIL + số liệu chính
sudo vpsbk status --json   # cho script/monitoring (mã thoát 0 = HEALTHY, 1 = WARN, 2 = FAIL)
sudo vpsbk snapshots 5     # 5 snapshot gần nhất
sudo vpsbk coverage        # dữ liệu nào CHƯA được backup
sudo vpsbk log 50          # log của dịch vụ backup
sudo vpsbk run             # backup ngay bây giờ
sudo vpsbk update          # cập nhật engine mới nhất (xem --dry-run trước)
```

FAIL khi: không đọc được kho, chưa có snapshot, hoặc snapshot mới nhất cũ hơn 7 giờ. WARN khi: có dump FAILED, có dữ liệu UNCOVERED,
timer chưa bật, hoặc chưa đặt `ALERT_WEBHOOK`.

## 2d. Cập nhật engine trên VPS

```bash
sudo vpsbk update --dry-run    # xem sẽ tải gì
sudo vpsbk update              # tải bản main mới nhất, cài lại, chạy thêm một backup
sudo vpsbk update --ref v1.2.0 # hoặc ghim tag
```

Không cập nhật khi một backup đang chạy (`pgrep -af backup.sh`). Cấu hình `/etc/vps-backup/` và dữ liệu backup không bị đụng tới.

## 3. Máy admin (retention, kiểm tra, dead-man)

Chạy trên máy **khác** VPS 1, với `VPS_BACKUP_CONF` trỏ tới file env có khóa admin và `BACKUP_SOURCE_HOST=<hostname VPS 1>`:

```cron
17 3 * * 0  BACKUP_SOURCE_HOST=vps1 /opt/vps-backup/admin/prune.sh    # giữ 28 bản theo giờ, 7 ngày, 4 tuần, 12 tháng
47 3 * * 3  /opt/vps-backup/admin/check.sh                           # đọc lại 5% dữ liệu để kiểm tra toàn vẹn
*/30 * * * * /opt/vps-backup/admin/deadman.sh                         # cảnh báo nếu quá 7 giờ không có backup mới
```

`prune.sh` từ chối chạy trên VPS nguồn. `deadman.sh` bắt được tình huống VPS 1 bị xóa nên không tự báo lỗi được nữa.

## 4. Khôi phục trên VPS 2 (Ubuntu mới)

```bash
# trên VPS 2, quyền root; chỉ cần repo URL, khóa đọc, mật khẩu
sudo ./restore.sh --repo s3:https://s3.xxx.backblazeb2.com/BUCKET --password-file /root/restic.pass --dry-run   # xem kế hoạch
sudo ./restore.sh --repo s3:https://s3.xxx.backblazeb2.com/BUCKET --password-file /root/restic.pass
```

(đặt `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` của khóa đọc trong môi trường). Restore chạy lại nhiều lần được (idempotent):
cài package theo manifest (đúng phiên bản, nếu không còn thì cài bản mới nhất và cảnh báo), chép lại file, dựng lại network/volume/container từ
`docker inspect`, nạp database từ dump vào container mới, bật service, rồi chạy `verify.sh`. Mã thoát `3` = đã khôi phục nhưng có lệch so với snapshot.

**Không bao giờ được khôi phục:** IP, netplan, hostname, fstab, machine-id, khóa SSH host (trừ khi dùng `--keep-ssh-host-keys`).
Chỉ một danh sách `/etc` an toàn được áp dụng; bản đầy đủ `/etc` của VPS 1 nằm ở `/root/vps1-etc-backup` để bạn tự lấy.
`authorized_keys` được **gộp** (thêm dòng còn thiếu), không ghi đè, để không bị khóa khỏi VPS 2.

## 5. Kiểm tra hai VPS không lệch: `verify.sh`

`verify.sh` so manifest của snapshot với máy hiện tại và in `MATCH`, `DIFF`, `MISSING` hoặc `EXPECTED-DIFF` cho từng mục
(package, container + digest image, số dòng từng bảng database, service, cổng, cron, thư mục). `EXPECTED-DIFF` là khác biệt chủ ý
(IP, kernel, địa chỉ bind, dữ liệu đang ghi liên tục). Thoát 1 nếu có `DIFF`/`MISSING`.

## 6. Diễn tập hàng tuần: `drill.sh`

Khôi phục snapshot mới nhất lên một VPS **dùng một lần** rồi verify và báo PASS/FAIL. Vì nó ghi đè máy nó chạy, nó từ chối chạy
nếu không có `DRILL_CONFIRM_THROWAWAY=yes` (đặt trong `/etc/vps-backup/drill.env` chỉ trên VPS dùng một lần). Timer: `systemd/vps-drill.timer`.
**Hãy chạy diễn tập ít nhất một lần thật trước khi tin vào GitLab/cloudflared restore** (xem phần giới hạn).

## 7. Chuyển VPS có kế hoạch, không mất dữ liệu: `cutover.sh`

```bash
./cutover.sh --source root@VPS1 --target root@VPS2 --conf read.env --password-file restic.pass           # chỉ in kế hoạch
./cutover.sh --source root@VPS1 --target root@VPS2 --conf read.env --password-file restic.pass --yes     # thực hiện
```

Dừng container trên VPS 1 (trừ `CUTOVER_KEEP_RUNNING`), backup lần cuối, restore + verify trên VPS 2.
Nếu có bất kỳ bước nào lỗi, container trên VPS 1 được bật lại (NO-GO). Nếu ổn (GO), VPS 1 giữ nguyên trạng thái dừng; bạn đổi origin của
Cloudflare tunnel/DNS sang VPS 2.

## 8. Việc cần làm ngay trên VPS 1 hiện tại (phát hiện khi kiểm tra)

- Cổng **5432 (Postgres)** và **6379 (Redis)** đang mở ra internet và `ufw` đang tắt. Hãy bind về `127.0.0.1` (`-p 127.0.0.1:5432:5432`) hoặc bật ufw.
- Mật khẩu root từng nằm trong file `.env` dạng chữ thường: hãy **đổi mật khẩu root** và dùng SSH key.
- Infisical/awa-identity: `ENCRYPTION_KEY` được backup cùng dump, nhưng nếu mất khóa đó thì dữ liệu mã hóa không đọc lại được.

## 9. Giới hạn đã biết (nói thẳng)

- Kiểm thử tự động (`engine/tests/run.sh`) chạy trên Docker với Postgres, MariaDB, Redis thật và restore end-to-end. **Phần khôi phục GitLab, Mongo,
  Portainer, cloudflared chỉ được thử bằng stub**; phải diễn tập thật một lần. Khôi phục GitLab yêu cầu cùng phiên bản GitLab.
- Đường truyền S3/B2 thật chưa được test (test dùng repo restic cục bộ). `cutover.sh`/`drill.sh` được test bằng ssh giả.
- Dữ liệu sinh ra giữa hai lần backup (tối đa 6 giờ) sẽ mất nếu VPS 1 bị xóa đột ngột; dùng `cutover.sh` cho việc chuyển có kế hoạch.
- Image dùng tag `latest` được ghim theo digest lúc backup; nếu registry xóa digest cũ, restore sẽ cảnh báo và kéo bản mới nhất.
- Kernel, bootloader, cấu hình mạng của nhà cung cấp không được khôi phục.
