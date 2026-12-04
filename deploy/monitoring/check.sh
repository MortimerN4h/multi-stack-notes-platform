#!/usr/bin/env bash
# Check every monitoring config with the tool of the program that reads it (no server needed, only Docker).
# Run before pushing:   bash deploy/monitoring/check.sh
set -euo pipefail
cd "$(dirname "$0")"
MON=$PWD
# Every docker run below checks the file exists first: mounting a missing path makes Docker create it as root.
FAIL=0
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; FAIL=1; }

# 1) The whole production stack (apps + monitoring through include:) is valid compose.
#    Fake values: compose refuses to start without them (the real ones live only in the server .env).
ENVF=$(mktemp); trap 'rm -f "$ENVF"' EXIT
cat > "$ENVF" <<'EOF'
REGISTRY=example.dkr.ecr.us-east-1.amazonaws.com
DOMAIN=example.com
PYTHON_DB_PASSWORD=x
GO_DB_PASSWORD=x
JAVA_DB_PASSWORD=x
JAVA_DB_ROOT_PASSWORD=x
GRAFANA_ADMIN_PASSWORD=x
EOF
if (cd .. && docker compose --env-file "$ENVF" config -q); then ok "docker compose config"; else bad "docker compose config"; fi

# 2) Prometheus: promtool reads the template (__DOMAIN__ is a valid host name, so it checks as is).
if [ -f prometheus/prometheus.yml.tpl ] && docker run --rm -v "$MON/prometheus:/p:ro" --entrypoint promtool prom/prometheus:v3.16.0 \
     check config /p/prometheus.yml.tpl >/dev/null; then ok "prometheus config"; else bad "prometheus config"; fi

# 3) Blackbox exporter modules.
if [ -f blackbox/blackbox.yml ] && docker run --rm -v "$MON/blackbox:/b:ro" prom/blackbox-exporter:v0.29.1 \
     --config.file=/b/blackbox.yml --config.check >/dev/null 2>&1; then ok "blackbox config"; else bad "blackbox config"; fi

# 4) Loki: -verify-config parses the file and exits without starting.
if [ -f loki/loki.yml ] && docker run --rm -v "$MON/loki:/l:ro" grafana/loki:3.6.23 \
     -config.file=/l/loki.yml -verify-config >/dev/null 2>&1; then ok "loki config"; else bad "loki config"; fi

# 5) Alloy: validate checks syntax AND that components/arguments exist.
if [ -f alloy/config.alloy ] && docker run --rm -v "$MON/alloy:/a:ro" grafana/alloy:v1.22.0 \
     validate /a/config.alloy >/dev/null 2>&1; then ok "alloy config"; else bad "alloy config"; fi

# 6) Grafana: dashboards are valid JSON, uid = file name, and every panel uses a provisioned datasource uid.
if python3 - grafana/provisioning/datasources/datasources.yml grafana/dashboards/{server,apps,logs}.json <<'PY'
import json, re, sys
ds_file, *dashboards = sys.argv[1:]
uids = set(re.findall(r"^\s*uid:\s*(\S+)", open(ds_file).read(), re.M))
assert uids == {"prometheus", "loki"}, f"datasource uids: {uids}"
for path in dashboards:
    d = json.load(open(path))
    name = path.rsplit("/", 1)[1][:-5]
    assert d["uid"] == name, f"{path}: uid {d['uid']} != {name}"
    assert d["panels"], f"{path}: no panels"
    for p in d["panels"]:
        used = {t.get("datasource", p.get("datasource", {})).get("uid") for t in p.get("targets", [])}
        assert used and used <= uids, f"{path}: panel '{p['title']}' uses {used}"
PY
then ok "grafana dashboards"; else bad "grafana dashboards"; fi

exit $FAIL
