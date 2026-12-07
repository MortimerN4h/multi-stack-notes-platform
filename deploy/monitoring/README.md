# Monitoring + Logging: Prometheus, Loki, Grafana

Giám sát server app và 5 app ngay trên chính server đó, bằng docker compose. Ba câu hỏi được trả lời:

| Câu hỏi | Ai trả lời |
|---|---|
| Máy và từng container có khoẻ không (CPU, RAM, đĩa, mạng)? | node-exporter, cAdvisor → **Prometheus** |
| 5 app có đang sống với người dùng không, phản hồi nhanh không, cert còn bao lâu? | blackbox exporter → **Prometheus** |
| Container nào in ra lỗi gì; mỗi app nhận bao nhiêu request, bao nhiêu % lỗi 5xx? | Alloy → **Loki** |

**Grafana** vẽ tất cả thành dashboard. Grafana **không mở ra Internet**: chỉ nghe ở `127.0.0.1:3000` của server,
xem qua đường hầm SSH (mục 4).

```mermaid
flowchart LR
    subgraph server["EC2 app server (docker compose, project devops-lab)"]
        direction LR
        host[("Máy: /proc, /sys, /")]
        docker[("Docker: container + log")]
        apps["16 container app + edge"]

        ne["node-exporter"] -->|đọc| host
        cad["cAdvisor"] -->|đọc| docker
        alloy["Alloy"] -->|đọc log| docker
        bb["blackbox"] -->|"gọi https://&lt;app&gt;.&lt;domain&gt;/api/health"| apps

        prom[("Prometheus<br/>15 ngày, ≤ 2 GB")] -->|scrape 15 s| ne & cad & bb
        alloy -->|push| loki[("Loki<br/>7 ngày")]
        graf["Grafana<br/>127.0.0.1:3000"] --> prom & loki
    end
    you["Bạn"] -->|"ssh -L 3000 (qua bastion)"| graf
```

Hai kiểu lấy dữ liệu khác nhau, nên nhớ:
- **Prometheus kéo (pull)**: cứ 15 giây Prometheus tự gọi `http://<exporter>/metrics` để lấy số liệu (*scrape*).
- **Loki được đẩy (push)**: Alloy đọc log rồi gửi tới Loki.

## 1. Thành phần

| Service | Image | Làm gì | RAM tối đa | Cổng |
|---|---|---|---|---|
| `prometheus` | prom/prometheus:v3.16.0 | CSDL số liệu theo thời gian; scrape mọi exporter | 300 MB | chỉ trong mạng `monitoring` |
| `node-exporter` | prom/node-exporter:v1.13.1 | Số liệu **máy**: CPU, RAM, đĩa, mạng | 50 MB | – |
| `cadvisor` | ghcr.io/google/cadvisor:v0.61.1 | Số liệu **từng container**: CPU, RAM, mạng | 150 MB | – |
| `blackbox` | prom/blackbox-exporter:v0.29.1 | Gọi thử 5 URL HTTPS như người dùng: sống/chết, thời gian, ngày hết hạn cert | 64 MB | – |
| `loki` | grafana/loki:3.6.23 | CSDL log (giữ 7 ngày) | 256 MB | – |
| `alloy` | grafana/alloy:v1.22.0 | Đọc log mọi container qua Docker socket, gắn nhãn, gửi tới Loki | 150 MB | – |
| `grafana` | grafana/grafana:13.3.2 | Dashboard, tra log | 512 MB | `127.0.0.1:3000` |

- Image **ghim phiên bản** (không dùng `latest`): server không tự đổi phiên bản khi bạn không biết.
- `mem_limit`: Docker giết container vượt mức → monitoring không bao giờ làm app thiếu RAM.
  Thực tế trên server (07/12): cả bộ ~650 MB, trong đó Grafana ~380 MB.
- Mạng `monitoring` riêng: monitoring **không** vào mạng của các app; app vẫn không nhìn thấy nhau.

## 2. Từng file

```
deploy/
├── docker-compose.yml          ← thêm "include: monitoring/compose.yml" + biến GRAFANA_ADMIN_PASSWORD
├── deploy.sh                   ← thêm bước 3b: file monitoring đổi → restart monitoring
└── monitoring/
    ├── compose.yml             ← 7 service ở trên
    ├── prometheus/prometheus.yml.tpl
    ├── blackbox/blackbox.yml
    ├── loki/loki.yml
    ├── alloy/config.alloy
    ├── grafana/provisioning/datasources/datasources.yml
    ├── grafana/provisioning/dashboards/dashboards.yml
    ├── grafana/dashboards/{server,apps,logs}.json
    ├── check.sh                ← kiểm tra mọi cấu hình trước khi push
    └── test-deploy-restart.sh  ← kiểm tra bước 3b của deploy.sh
```

### `../docker-compose.yml`: `include:`

```yaml
include:
  - monitoring/compose.yml
```
`include` = "gộp file kia vào đây". 7 service monitoring thành một phần của **cùng project `devops-lab`**:
`docker compose up -d` / `deploy.sh` / `docker compose ps` thấy luôn chúng, không cần lệnh riêng.
Đường dẫn tương đối trong `monitoring/compose.yml` (vd `./loki/loki.yml`) tính từ thư mục `monitoring/`.

### `compose.yml`: 7 service

Các điểm đáng chú ý:
- **prometheus**: Prometheus **không** đọc biến môi trường trong file cấu hình, mà URL cần probe lại chứa tên miền.
  Nên file cấu hình là *template* có chữ `__DOMAIN__`; lệnh khởi động thay chữ đó rồi mới chạy:
  ```sh
  sed "s/__DOMAIN__/$$DOMAIN/g" /etc/prometheus/prometheus.yml.tpl > /tmp/prometheus.yml &&
  exec /bin/prometheus --config.file=/tmp/prometheus.yml --storage.tsdb.path=/prometheus \
       --storage.tsdb.retention.time=15d --storage.tsdb.retention.size=2GB
  ```
  `$$` = một dấu `$` thật (compose tự thay `$DOMAIN` nếu chỉ có một `$`). `exec` = Prometheus thay chỗ shell
  (nhận tín hiệu dừng đúng cách). `retention`: xoá dữ liệu cũ hơn 15 ngày **hoặc** khi vượt 2 GB, cái nào tới trước.
- **node-exporter**: `pid: host` + mount `/:/host:ro,rslave` + `--path.rootfs=/host` = đọc CPU/RAM/đĩa của **máy thật**,
  không phải của container. `ro` = chỉ đọc.
- **cadvisor**: mount `/var/lib/docker`, `/sys`, `/var/run` chỉ đọc để thấy mọi container. `--docker_only` và
  `--disable_metrics=...` tắt các số liệu ít dùng để Prometheus đỡ tốn RAM. `/dev/kmsg` để thấy container bị giết vì hết RAM.
- **alloy**: mount `/var/run/docker.sock:ro` để liệt kê container và đọc log của chúng. Docker socket rất mạnh (ai có
  quyền ghi là điều khiển được Docker), nên chỉ cho đọc và Alloy không mở cổng nào ra ngoài. Volume `alloy-data` nhớ
  đã đọc log tới đâu → khởi động lại không gửi trùng.
- **grafana**: `ports: "127.0.0.1:3000:3000"` = chỉ lắng nghe trên localhost của server. Mật khẩu admin lấy từ `.env`:
  `${GRAFANA_ADMIN_PASSWORD:?add GRAFANA_ADMIN_PASSWORD to .env}` – thiếu biến thì compose **dừng và báo lỗi**
  (không bao giờ chạy với mật khẩu mặc định `admin/admin`). `GF_USERS_ALLOW_SIGN_UP=false`, `GF_AUTH_ANONYMOUS_ENABLED=false`:
  không ai tự đăng ký hay xem ẩn danh được.
- **volumes** `prometheus-data`, `loki-data`, `grafana-data`, `alloy-data`: dữ liệu nằm ngoài container, còn nguyên
  khi container bị tạo lại.

### `prometheus/prometheus.yml.tpl`: Prometheus lấy số liệu từ đâu

| Job | Target | Ý nghĩa |
|---|---|---|
| `prometheus` | `localhost:9090` | Prometheus tự theo dõi chính nó |
| `node` | `node-exporter:9100` | Máy |
| `cadvisor` | `cadvisor:8080` | Container |
| `blackbox-https` | 5 URL `https://<app>.__DOMAIN__/api/health` | Probe từ bên ngoài |

Job `blackbox-https` dùng mẫu "nhờ người khác đo": Prometheus không gọi thẳng URL app mà gọi
`blackbox:9115/probe?target=<URL>`; blackbox đi gọi URL rồi trả kết quả. Các dòng `relabel_configs` làm việc đó:
URL → tham số `target`; nhãn `instance` = URL; nhãn `app` = phần đầu tên miền (`go`, `node`...); địa chỉ thật được
scrape = `blackbox:9115`.

### `blackbox/blackbox.yml`: probe thế nào

Module `http_2xx`: `GET`, chờ tối đa 5 giây, mã 2xx = sống, `fail_if_not_ssl: true` (rơi về http thường = coi là chết),
chỉ dùng IPv4 (server không có IPv6).

### `loki/loki.yml`: Loki lưu log ra sao

- Chế độ **single binary**: một tiến trình, lưu trên đĩa local (`/loki` = volume `loki-data`). Hợp với một server.
- `schema v13` + `tsdb`: định dạng index hiện tại của Loki.
- `retention_period: 168h` + `compactor.retention_enabled: true`: xoá log cũ hơn 7 ngày. **Thiếu dòng `retention_enabled`
  thì Loki bỏ qua retention và đĩa đầy dần.**
- `auth_enabled: false`: một "tenant" duy nhất; Loki chỉ nằm trong mạng `monitoring` nên không ai ngoài vào được.

### `alloy/config.alloy`: đường đi của log

```
discovery.docker  →  discovery.relabel  →  loki.source.docker  →  loki.write
 (container nào?)     (gắn nhãn ngắn)       (đọc log stdout)       (gửi tới loki:3100)
```
Nhãn được gắn từ tên container Docker:

| Tên Docker | `container` | `app` |
|---|---|---|
| `/devops-lab-go-backend-1` | `go-backend` | `go` |
| `/edge` | `edge` | `edge` |
| `/devops-lab-node-exporter-1` | `node-exporter` | `monitoring` (không phải `node`) |

**Chỉ 2 nhãn** (`container`, `app`). Trong log của edge có `host`, `status`, `rt` nhưng **không** biến thành nhãn: bot
gửi tên host ngẫu nhiên, mỗi giá trị nhãn mới = một "stream" mới → Loki phình to. Các trường này được tách **lúc truy vấn**
bằng `| regexp` (mục 5).

### `grafana/provisioning/...`: Grafana tự cấu hình khi khởi động

- `datasources.yml`: tạo 2 datasource **Prometheus** (`uid: prometheus`) và **Loki** (`uid: loki`). `uid` cố định để
  file dashboard tham chiếu được. `editable: false`: file trong git là chuẩn.
- `dashboards.yml`: nạp mọi file `*.json` trong `/etc/grafana/dashboards` vào thư mục **Notes Platform**.
  `allowUiUpdates: false`: sửa dashboard trong giao diện sẽ không lưu được → muốn đổi thì sửa JSON trong git.

### `grafana/dashboards/*.json`: 3 dashboard

| Dashboard | Panel | Truy vấn chính |
|---|---|---|
| **Server** | CPU, RAM, đĩa `/`, uptime; CPU/RAM theo thời gian; mạng vào/ra; top 10 container theo CPU và RAM | node-exporter, cAdvisor |
| **Apps** | UP/DOWN 5 app; số ngày cert còn lại; thời gian phản hồi health check; request/giây theo app; theo status code; tỉ lệ 5xx; p95 thời gian phản hồi | blackbox (Prometheus) + log edge (Loki) |
| **Logs** | Log thô, chọn `App`, `Container`, gõ chữ vào `Search` | Loki |

### `check.sh` và `test-deploy-restart.sh`: kiểm tra trước khi push

```bash
bash deploy/monitoring/check.sh                # chạy trên bastion (cần Docker), mất ~10 giây
```
Kiểm tra từng file bằng **chính công cụ của phần mềm đọc nó**:

| Dòng | Lệnh bên trong | Kiểm tra gì |
|---|---|---|
| docker compose config | `docker compose --env-file <giá trị giả> config -q` | Toàn bộ stack (app + monitoring) là compose hợp lệ |
| prometheus config | `promtool check config` | Cú pháp + job + relabel |
| blackbox config | `blackbox_exporter --config.check` | Module probe |
| loki config | `loki -verify-config` | Cấu hình Loki đọc được |
| alloy config | `alloy validate` | Cú pháp + tên component/tham số có thật |
| grafana dashboards | Python | JSON hợp lệ, `uid` = tên file, mọi panel dùng datasource `prometheus`/`loki` |

```bash
bash deploy/monitoring/test-deploy-restart.sh  # chạy deploy.sh với "docker" giả, không đụng gì thật
```
Kiểm tra 4 tình huống của bước 3b trong `deploy.sh`: lần đầu → restart; chạy lại không đổi gì → không restart;
sửa file cấu hình → restart; chỉ sửa README → không restart.

### `../deploy.sh`: bước 3b

Compose chỉ so **dòng trong compose.yml**, không biết nội dung file được mount (`loki.yml`, dashboard...) đã đổi.
Nên `deploy.sh` tính mã băm của mọi file trong `monitoring/` (trừ `*.md`), so với lần trước (`.monitoring-hash`):
khác → `docker compose restart prometheus loki alloy grafana blackbox`. Cách làm giống hệt bước 3 cho nginx.

## 3. Cài lên server lần đầu

**Bước 1 – Mật khẩu Grafana vào `.env` TRƯỚC khi push.** Không có biến này, mọi lệnh `docker compose` trên server dừng
với lỗi `add GRAFANA_ADMIN_PASSWORD to .env` – kể cả deploy app.
```bash
cd ~/multi-stack-notes-platform/terraform/app && $(terraform output -raw ssh_command)   # vào server từ bastion
# --- trên server ---
cd /opt/multi-stack-notes-platform/deploy
echo "GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16)" | sudo tee -a .env >/dev/null
#    openssl rand -hex 16 = 32 ký tự ngẫu nhiên; tee -a = ghi NỐI vào cuối .env (sudo vì .env của root)
sudo grep GRAFANA .env                       # xem mật khẩu (dùng để đăng nhập Grafana) – đừng dán vào đâu khác
df -h / ; sudo du -sh /var/lib/docker/containers   # ghi lại: đĩa trống và dung lượng log Docker trước khi cài
```

**Bước 2 – Push.** Trên bastion, gộp nhánh `monitoring` vào `main` rồi push → workflow `deploy-config` chạy
(`git pull` + `deploy.sh` trên server qua SSM). Lần đầu server tải 7 image (~1 GB), mất 1–2 phút.
```bash
cd ~/multi-stack-notes-platform
bash deploy/monitoring/check.sh && bash deploy/monitoring/test-deploy-restart.sh   # tất cả "ok"
git switch main && git merge --ff-only monitoring && git push
gh run watch $(gh run list --workflow deploy.yml --limit 1 --json databaseId -q '.[0].databaseId')
```

**Bước 3 – Kiểm tra trên server.**
```bash
cd /opt/multi-stack-notes-platform/deploy
sudo docker compose ps prometheus node-exporter cadvisor blackbox loki alloy grafana
#   cả 7 "Up" (grafana có thể "starting" vài giây). Cột STATUS không được có "Restarting"
sudo ss -ltn | grep 3000                     # chỉ thấy 127.0.0.1:3000 – KHÔNG có 0.0.0.0:3000
```

## 4. Mở Grafana (đường hầm SSH)

```
laptop/VS Code ──► bastion :3000 ──(SSH)──► server 127.0.0.1:3000 (Grafana)
```
Chạy trên **bastion**, để terminal đó mở:
```bash
cd ~/multi-stack-notes-platform/terraform/app
ssh -i ~/.ssh/devops-app -N -L 3000:localhost:3000 ubuntu@$(terraform output -raw ssh_command | awk -F@ '{print $2}')
```
- `-L 3000:localhost:3000`: cổng 3000 của **bastion** → qua SSH → `localhost:3000` **của server** (= Grafana).
- `-N`: không mở shell, chỉ giữ đường hầm. Dừng bằng `Ctrl+C`.
- IP lấy từ output `ssh_command` (IP private của server, không đổi khi stop/start).

Rồi trong VS Code: tab **Ports** → **Forward a Port** → `3000` → mở `http://localhost:3000`.
Đăng nhập `admin` + mật khẩu ở bước 1. Vào **Dashboards → Notes Platform**.

Kiểm tra nhanh sau khi vào:
- **Apps**: 5 ô xanh **UP**, cert còn > 30 ngày. Mở vài trang app trên trình duyệt → panel request/giây có đường.
- **Server**: CPU, RAM, đĩa có số; top container có tên container.
- **Logs**: chọn `App = go` → thấy log của `go-backend`, `go-postgres`...
- **Explore** (la bàn bên trái) → Prometheus → gõ `up` → mọi dòng giá trị `1`.

Ảnh 3 dashboard:

| Apps | Server | Logs |
|---|---|---|
| ![Apps](../../docs/images/apps.png) | ![Server](../../docs/images/server.png) | ![Logs](../../docs/images/logs.png) |

## 5. Truy vấn mẫu (dán vào Explore)

**PromQL** (datasource Prometheus):

| Truy vấn | Ý nghĩa |
|---|---|
| `up` | Mỗi target: 1 = scrape được, 0 = không |
| `100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)` | % RAM máy đang dùng |
| `topk(5, container_memory_working_set_bytes{name!=""})` | 5 container tốn RAM nhất |
| `sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[5m]))` | CPU mỗi container (1 = một nhân) |
| `probe_success{app="go"}` | App go có sống không |
| `(probe_ssl_earliest_cert_expiry - time()) / 86400` | Số ngày cert còn lại |

`rate(x[5m])` = tốc độ tăng trung bình mỗi giây trong 5 phút (dùng cho bộ đếm chỉ tăng như CPU-giây, byte).

**LogQL** (datasource Loki):

| Truy vấn | Ý nghĩa |
|---|---|
| `{app="go"}` | Mọi log của app go |
| `{container="java-backend"} \|= "ERROR"` | Log của java-backend có chữ ERROR |
| `{app="edge"} \| regexp "\" (?P<status>\\d{3}) " \| status=~"5.."` | Request trả 5xx |
| `sum by (status) (count_over_time({app="edge"} \| regexp "\" (?P<status>\\d{3}) " [1h]))` | Số request theo status trong 1 giờ |

`{...}` chọn stream theo nhãn; `|=` lọc chữ; `| regexp` tách trường từ nội dung dòng log; `count_over_time` đếm số dòng.

## 6. Sửa cấu hình, thêm dashboard

1. Sửa file trong `deploy/monitoring/` trên bastion.
2. `bash deploy/monitoring/check.sh` → tất cả `ok`.
3. Commit + push → `deploy-config` → `deploy.sh` thấy mã băm đổi → restart monitoring.

Thêm dashboard: tạo/sửa trong Grafana (bản nháp, không lưu được vì `allowUiUpdates: false`) → **Export → Export as JSON**
→ lưu vào `grafana/dashboards/<tên>.json`, đặt `"uid": "<tên>"` → bước 2–3.

Đổi mật khẩu admin (biến trong `.env` chỉ dùng **lần đầu** Grafana tạo CSDL):
```bash
sudo docker compose exec grafana grafana cli admin reset-admin-password '<mật khẩu mới>'
```
rồi sửa `GRAFANA_ADMIN_PASSWORD` trong `.env` cho khớp (để dựng lại server vẫn đúng).

## 7. Giới hạn và lỗi thường gặp

- Monitoring chạy **trên chính server nó giám sát**: server chết thì Grafana cũng chết, không tự báo được sự cố đó.
  Production đặt monitoring ở máy riêng (bước nâng cấp sau: các file cấu hình gần như giữ nguyên).
- Đĩa: cài monitoring làm đĩa từ 53% lên 75% (7 image + dữ liệu), còn ~4.8 GB. Prometheus tối đa 2 GB, Loki 7 ngày.
  Log Docker (`/var/lib/docker/containers`) chỉ 28 MB nên **chưa cần** bật xoay vòng log; xem lại nếu vượt ~1 GB.
- Chưa có cảnh báo (email/Telegram) và chưa có số liệu bên trong code app (`/metrics`): giai đoạn 2.
- Ô **DOWN** ngay sau khi stop/start server: IP mới, DNS chưa cập nhật → chạy `terraform apply` (deploy/README mục 9).
- `docker compose` báo `add GRAFANA_ADMIN_PASSWORD to .env` → làm bước 1 mục 3.
- Container monitoring `Restarting`: xem `sudo docker compose logs --tail 50 <service>`; nếu do hết RAM
  (`docker inspect <container> --format '{{.State.OOMKilled}}'` = `true`) → tăng `mem_limit` trong `compose.yml`.
