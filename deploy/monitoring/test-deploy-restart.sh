#!/usr/bin/env bash
# Test: deploy.sh restarts the monitoring services ONLY when a file under monitoring/ changed.
# Uses a fake "docker" that records its arguments, on a copy of deploy/ (nothing real runs).
#   bash deploy/monitoring/test-deploy-restart.sh
set -euo pipefail
SRC=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cp -r "$SRC" "$TMP/deploy"
echo "REGISTRY=x" > "$TMP/deploy/.env"
mkdir "$TMP/bin"
cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
[ "$*" = "compose config --services" ] && printf 'edge\ngo-frontend\ngo-backend\nprometheus\n'
exit 0
EOF
chmod +x "$TMP/bin/docker"
export CALLS="$TMP/calls"

deploy() { : > "$CALLS"; PATH="$TMP/bin:$PATH" bash "$TMP/deploy/deploy.sh" >/dev/null; }
restarted() { grep -qx "compose restart prometheus loki alloy grafana blackbox" "$CALLS"; }
FAIL=0
check() { if [ "$2" = "$3" ]; then echo "  ok    $1"; else echo "  FAIL  $1 (expected $2, got $3)"; FAIL=1; fi; }

deploy; restarted && r=yes || r=no; check "first deploy restarts monitoring" yes "$r"
deploy; restarted && r=yes || r=no; check "second deploy, nothing changed: no restart" no "$r"
echo "# changed" >> "$TMP/deploy/monitoring/loki/loki.yml"
deploy; restarted && r=yes || r=no; check "config changed: restart" yes "$r"
echo "more docs" >> "$TMP/deploy/monitoring/README.md"
deploy; restarted && r=yes || r=no; check "only README changed: no restart" no "$r"
exit $FAIL
