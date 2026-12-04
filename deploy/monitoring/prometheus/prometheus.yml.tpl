# Prometheus config TEMPLATE: __DOMAIN__ is replaced by $DOMAIN when the container starts (see ../compose.yml).
global:
  scrape_interval: 15s # how often every target is read
  evaluation_interval: 15s

scrape_configs:
  - job_name: prometheus # Prometheus' own health
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: node # the server (node-exporter)
    static_configs:
      - targets: ["node-exporter:9100"]

  - job_name: cadvisor # every container
    static_configs:
      - targets: ["cadvisor:8080"]

  # Blackbox pattern: Prometheus asks the exporter "probe this URL" (blackbox:9115/probe?target=<url>)
  # and stores the answer under the URL, with an extra label app=<subdomain>.
  - job_name: blackbox-https
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets:
          - https://node.__DOMAIN__/api/health
          - https://python.__DOMAIN__/api/health
          - https://go.__DOMAIN__/api/health
          - https://java.__DOMAIN__/api/health
          - https://dotnet.__DOMAIN__/api/health
    relabel_configs:
      - source_labels: [__address__] # the URL above...
        target_label: __param_target #   ...becomes ?target=<url>
      - source_labels: [__param_target]
        target_label: instance # show the URL, not the exporter address
      - source_labels: [__param_target]
        regex: https://([^.]+)\..*
        target_label: app # https://go.example.com/... -> app="go"
      - target_label: __address__
        replacement: blackbox:9115 # who actually gets scraped: the exporter
