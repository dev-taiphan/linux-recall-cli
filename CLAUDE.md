# CLAUDE.md — VPS backup/restore engine

## Mục đích
Engine backup/restore bằng bash + restic để **chuyển VPS 1 (Contabo, Ubuntu 24.04, toàn Docker) sang VPS 2 (nhà cung cấp khác)** và chống kịch bản nhà cung cấp A xóa VPS.
Backup **mỗi 6 giờ**, mã hóa, đẩy lên bucket B2 `saoluu-vps` (EU Central, Object Lock) ở nhà cung cấp thứ ba. VPS 1 chạy: GitLab CE + runner, Postgres, Redis Stack,
pgAdmin, RedisInsight, Infisical (image `awa-identity`), Zoraxy, Portainer; `cloudflared` chạy trực tiếp trên host. Sẽ còn thêm dịch vụ (Docker lẫn không Docker) nên **không hardcode danh sách**: engine tự dò.

Thiết kế: `docs/superpowers/specs/2026-11-25-vps-backup-restore-engine-design.md` · Kế hoạch: `docs/superpowers/plans/2026-11-25-vps-backup-restore-engine.md` · Hướng dẫn vận hành (tiếng Việt): `engine/README.md`.

## Cấu trúc `engine/`
- `backup.sh` (timer 6h) → `lib/discover_*.sh` → `plugins.d/*.sh` (dump nhất quán) → `lib/manifest.sh` + `lib/coverage.sh` → `restic backup`.
- `restore.sh` (+ `lib/recreate.sh`, `lib/restore_packages.sh`), `verify.sh` (+ `lib/compare.sh`), `drill.sh`, `cutover.sh`, `admin/{prune,check,deadman}.sh`.
- `vpsbk` = CLI xem nhanh (`status|snapshots|coverage|log|run|update`); `install.sh`, `bootstrap.sh` (cài qua curl), `systemd/`.
- Plugin contract: `plugin_matches <entry_json>`, `plugin_dump <entry> <dir>` (ghi `meta.json` qua `write_meta`), tùy chọn `plugin_restore_pre|plugin_restore|plugin_restore_host`. Entry có `.scope = docker|host|sqlite`.

## Lệnh
- **Test (cần Docker):** `engine/tests/run.sh` (toàn bộ, ~172 test, chạy lâu: dùng nền) hoặc `engine/tests/run.sh restore recreate` (theo tên file `.bats`). Test chạy trong container Ubuntu có bats và dùng `docker.sock` của máy.
- Cú pháp nhanh: `bash -n engine/*.sh engine/lib/*.sh`.
- Trên VPS: `sudo vpsbk`, `sudo vpsbk update --dry-run`, `sudo restore.sh --snapshot ID --isolated --dry-run`.

## Quy ước bắt buộc
- **TDD:** viết test trước, chạy thấy RED đúng lý do rồi mới viết code. Mỗi lỗi sửa phải có test tái hiện. Không dùng `[ a ] && [ b ]` làm assertion trong bats (điều kiện đầu sai không làm test fail): tách thành từng dòng.
- **Bash:** `set -uo pipefail` (không `-e` ở script phải tự xử lý mã thoát). Mã thoát là hợp đồng: backup `0 ok|1 một phần|2 lỗi`, restore `0|1|2|3(lệch)`, verify `0|1|2`, vpsbk status `0 HEALTHY|1 WARN|2 FAIL`.
- **Kết thúc dòng LF.** `.gitattributes` ép LF. Khi sửa file bằng Python phải mở với `newline=''` (mặc định trên Windows ghi CRLF và làm script bash hỏng).
- **Bí mật:** không bao giờ in ra log/alert/manifest, không đưa lên argv (dùng env trong container, `curl --config -`, `MYSQL_PWD`, `REDISCLI_AUTH`). `_redact` trong `lib/common.sh` che giá trị của biến tên `*PASSWORD*|*KEY*|*TOKEN*|*SECRET*`.
- **Màu:** chỉ khi là terminal; `NO_COLOR` tắt, `FORCE_COLOR=1` ép bật. Log systemd luôn là chữ thường.
- **Hook env cho test** (đừng dùng trong sản xuất): `SKIP_DOCKER`, `BACKUP_PATHS`, `PLUGINS_DIR`, `DOCKER_NAME_FILTER`, `STATE_DIR`, `WORK_BASE`, `LOCK_DIR`, `MIN_FREE_MB`, `PLUGIN_TIMEOUT`, `SYSTEMD_DIR`, `BIN_DIR`, `CONF_DIR`, `INSTALL_DIR`.
- Container thử đặt tiền tố `vpsbk-test-` / `vpsbk-e2e-`; không đụng container thật của máy phát triển.

## An toàn với hệ thống thật (đọc kỹ)
- **VPS 1 (`217.216.37.246`): chỉ đọc, trừ khi người dùng xác nhận rõ.** Không chạy `install.sh`, `restore.sh`, `cutover.sh`, `docker stop/rm`, `systemctl` thay đổi trên VPS 1 nếu chưa hỏi. Mật khẩu root nằm **dạng chữ thường** trong `.env`: nhắc người dùng đổi, và không đưa nó vào git, log hay request ra ngoài.
- `restore.sh` và `drill.sh` ghi đè máy nó chạy: chỉ dùng trên VPS/VM dùng một lần. `drill.sh` từ chối chạy nếu không có `DRILL_CONFIRM_THROWAWAY=yes`. Luôn `--dry-run` trước và dùng `--isolated` (không bật tunnel Cloudflare, runner).
- `cutover.sh` không có `--yes` thì chỉ in kế hoạch. `restore.sh` không chọn snapshot ngầm: phải `--snapshot ID` hoặc `--accept-latest`.
- **File bí mật đã được gitignore: `.env`, `b2.env`, `vps2.env`, `restic.pass`, `*.pass`.** Không commit; trước khi `git add` kiểm tra `git check-ignore`.
- Khóa B2 hiện tại là **Read and Write tạm** (UI B2 không tạo được khóa chỉ ghi thêm). Cần thay bằng `b2 key create --bucket saoluu-vps vps1-append-only listBuckets,listFiles,readFiles,writeFiles` rồi xóa khóa tạm. Chưa xác nhận retention mặc định của Object Lock.
- Không push/commit/đổi remote nếu người dùng chưa yêu cầu (repo gốc là `git.awatrust.vn/awa/os-replica`). Lệnh mất dữ liệu (xóa bucket, `wsl --unregister`, `docker volume prune`) phải hỏi trước.
- Máy phát triển Windows: Docker Desktop dùng chung WSL; **không bao giờ để một VM/distro thử nhìn thấy `docker.exe` của Windows** (tắt `appendWindowsPath` và interop), kẻo restore dựng container lên Docker Desktop thật.

## Quyết định thiết kế cần nhớ
- Work dir cố định `/var/backups/vps-backup-work` (trong snapshot) để restore/verify biết chỗ tìm; dọn khi backup xong.
- Backup **không bao giờ** `forget/prune` (VPS 1 không được xóa); retention chạy ở máy admin (`admin/prune.sh`, cần `BACKUP_SOURCE_HOST`).
- Dump DB nhất quán (không copy file đang ghi). Restore: container DB có dump `OK` được tạo với **dữ liệu mới** (bỏ thư mục data khỏi rsync), khởi động DB trước, **nhập dump trước khi bất kỳ app nào khởi động**, rồi mới start các container còn lại.
- `/etc` chỉ khôi phục theo allowlist (không sshd, ufw, netplan, fstab, hostname, apt mirror của máy mới); bản đầy đủ nằm ở `/root/vps1-etc-backup`. `authorized_keys` được **gộp**, không ghi đè.
- Image Docker không backup, chỉ ghi digest và pull lại. Container tạo lại từ `docker inspect` đã lưu (`docker-inspect.json`).
- `verify` coi `/etc`, `/root`, `/srv`, `/var/lib` và thư mục data DB là dữ liệu sống (EXPECTED-DIFF); chỉ so số dòng bảng cho DB; version package khác là EXPECTED-DIFF; cổng ≥32768 bị bỏ qua.
- `install.sh` luôn bật timer, kể cả khi backup đầu tiên trả mã 1/2.

## Rủi ro/giới hạn đã biết (chưa sửa)
GitLab nhúng Postgres copy sống; DB cài trực tiếp trên host chỉ dump chưa restore; thư mục dữ liệu mới của dịch vụ tự dò chỉ cảnh báo `UNCOVERED` chứ chưa tự thêm vào backup; coverage hơi dễ dãi; chưa ước lượng đĩa động khi backup; chạy lại restore trên máy đã restore dở có thể đè dữ liệu; image build cục bộ (không có digest) không kéo lại được; `verify` dump lại DB chỉ để đếm dòng.
**Restore GitLab, Mongo, Portainer, cloudflared mới chỉ test bằng stub; đường truyền B2 thật đã thử (backup + restore + check OK) nhưng chưa từng restore thật toàn hệ thống lên VPS/VM.** Việc cần làm tiếp: diễn tập restore trên VM 8 CPU / 16–24 GB / 100 GB, rồi thay khóa B2, đặt `ALERT_WEBHOOK`, chạy `deadman.sh` ở máy admin.

## Mẹo môi trường (Windows + Git Bash)
- Heredoc nhiều dấu `'` trong Bash tool có thể lỗi parse: ghi script ra file bằng Write rồi chạy, hoặc sửa bằng Edit.
- `docker.exe` cần đường dẫn Windows: dùng `pwd -W` và `MSYS_NO_PATHCONV=1` (xem `engine/tests/run.sh`).
- bats treo nếu tiến trình nền giữ fd 3: chạy nền với `3>&-`. Đặt tên hàm helper trong test khác tên lệnh hệ thống (ví dụ đừng đặt `cut`).