# Thiết kế: Monitoring + Logging (Prometheus, Grafana, Loki)

Ngày: 2026-12-04 · Trạng thái: chờ duyệt

## Mục đích

Học cơ bản cách giám sát một hệ thống chạy thật (số liệu + log + dashboard) và có thêm một mục trên CV:
"Prometheus + Grafana dashboards, centralized logs with Loki". Chỉ chủ repo xem Grafana.

## Mục tiêu

- Thấy được sức khoẻ **máy** (CPU, RAM, đĩa, mạng) và **từng container** (CPU, RAM, restart).
- Biết **5 app có đang sống không** từ góc nhìn người dùng (gọi `https://<app>.<domain>/api/health`), thời gian phản hồi, ngày hết hạn cert.
- **Log tập trung**: log mọi container tìm được trong Grafana, lọc theo app / container / chữ.
- **Số request theo app và status** (2xx/4xx/5xx), thời gian phản hồi: lấy từ access log của edge (thay `logs.sh` bằng biểu đồ).
- Mọi thứ là **code trong repo**: cấu hình, datasource, dashboard. Deploy bằng pipeline có sẵn (push → `deploy-config`).

## Không làm (lần này)

- Cảnh báo (Alertmanager / gửi email, Telegram): để giai đoạn 2 khi bộ cơ bản đã chạy.
- Số liệu bên trong code app (`/metrics` cho 5 backend): phải sửa code 5 ngôn ngữ.
- Mở Grafana ra Internet, subdomain, đăng nhập cho người khác.
- Giám sát cluster RKE2 (repo khác).

## Không được xảy ra (dù "chạy được")

- Mở thêm cổng ra Internet, hoặc Grafana nghe trên IP public.
- Đầy đĩa server (20 GB, còn ~8.8 GB) làm sập các app.
- Ăn RAM làm app bị thiếu bộ nhớ (giới hạn tổng ~1 GB cho bộ monitoring).
- Mật khẩu nằm trong git.

## Ràng buộc

- Server: m7i-flex.large (2 vCPU, 8 GB, dùng ~1.8 GB), đĩa 20 GB. Docker 29, Compose v5 (có `include:`).
- Edge nginx ghi access log ra stdout (`docker logs edge`), định dạng `edge` = combined + `host=$host rt=$request_time`.
- Project compose tên `devops-lab`; deploy = `deploy.sh` (`up -d --remove-orphans`).

## Các cách đã cân nhắc

1. **Chạy chung server app bằng docker compose** — chọn. Không tốn máy, dùng lại pipeline, dashboard là code.
   Hạn chế: server chết thì monitoring chết theo (không tự báo được sự cố đó).
2. EC2 riêng cho monitoring: thực tế hơn, nhưng thêm tiền + gấp đôi công việc. Nâng lên sau được (cấu hình gần như giữ nguyên).
3. Grafana Cloud / CloudWatch: ít việc nhưng ít học được về tự vận hành.

## Thiết kế

```
server app
  node-exporter  (máy: /proc, /sys, /)            ┐
  cAdvisor       (container: docker socket, ro)     ├─► Prometheus  (giữ 15 ngày, tối đa 2 GB)  ┐
  blackbox       (gọi 5 URL HTTPS từ bên ngoài vào) ┘                                         ├─► Grafana  127.0.0.1:3000
  Alloy ──(docker socket, ro: log mọi container, tách field từ log edge)──► Loki (giữ 7 ngày) ┘        ▲
                                                                                                       │
                                       bastion: ssh -L 3000:localhost:3000 → VS Code forward port 3000 ┘
```

- **Thư mục** `deploy/monitoring/`: `compose.yml` (6 service) + cấu hình từng phần. `deploy/docker-compose.yml` thêm
  `include: [monitoring/compose.yml]` → cùng project, cùng lệnh deploy.
- **Mạng**: network riêng `monitoring`; không service nào `ports:` ra ngoài, trừ Grafana `127.0.0.1:3000:3000`.
- **Image ghim phiên bản** (bản stable mới nhất lúc làm), không dùng `latest`.
- **Giới hạn**: `mem_limit` cho từng service (tổng ~1 GB). Prometheus `--storage.tsdb.retention.time=15d`,
  `--storage.tsdb.retention.size=2GB`; Loki `retention_period: 168h`. Dữ liệu ở named volume.
- **Prometheus** scrape mỗi 15 s: node-exporter, cAdvisor, chính nó; blackbox probe `https://{node,python,go,java,dotnet}.${DOMAIN}/api/health`.
- **Alloy** đọc log mọi container qua docker socket, gắn nhãn `container`, `app` (node/python/...); với log của `edge`,
  tách `host`, `status`, `rt` để Grafana vẽ request/status/thời gian phản hồi theo app (LogQL).
- **Grafana**: datasource Prometheus + Loki và dashboard **provision từ file** (`grafana/provisioning/`), không tạo tay.
  Mật khẩu admin `GRAFANA_ADMIN_PASSWORD` trong `.env` server. Tắt đăng ký, tắt ẩn danh.
- **Dashboard tự viết** (JSON trong repo, gọn để hiểu từng panel):
  1. *Server*: CPU, RAM, đĩa, mạng của máy; top container theo CPU/RAM.
  2. *Apps*: up/down + thời gian phản hồi 5 URL, ngày cert hết hạn; request/giây theo app, tỉ lệ 4xx/5xx, p95 `rt` (từ Loki).
  3. *Logs*: ô chọn app/container + ô tìm chữ → log thô.
- **Deploy**: `deploy.sh` mở rộng bước kiểm tra hash (đang làm cho nginx) sang `monitoring/`: file cấu hình đổi → restart
  service monitoring tương ứng (compose không tự thấy file mount đổi). `deploy.yml` đã chạy khi `deploy/**` đổi.
- **Docs**: `deploy/monitoring/README.md` (tiếng Việt: thành phần, cách mở Grafana, truy vấn mẫu PromQL/LogQL), cập nhật
  `deploy/README.md` và README gốc (mục Highlights) + ảnh chụp dashboard cho CV.

## Để người làm tự quyết

- Phiên bản cụ thể từng image; tên metric/label chi tiết; bố cục panel; giá trị `mem_limit` từng service.
- Có cần bật xoay vòng log của Docker (`json-file` max-size) cho mọi container để đĩa không đầy hay không — kiểm tra
  dung lượng log hiện tại rồi quyết.
