#!/usr/bin/env bash
# Seal the Echo dashboard's initial secrets into helm/echo-dashboard/templates/. Nothing is typed or
# printed: generated values exist only inside this process, the seals, and a private copy of the
# client credentials in ~/.config/echo-dashboard/prod.env (0600) for the phone, MCP and login.
#   - echo-dashboard-postgres: POSTGRES_PASSWORD (random)
#   - echo-dashboard:          DATABASE_URL, PHONE_TOKEN, MCP_TOKEN, ADMIN_PASSWORD, SESSION_SECRET (random)
#   - ghcr-pull:               from the gh CLI token (read:packages)
# Initial creation only: Postgres learns its password once. Re-run with FORCE=1 only before the
# first deploy; rotate by hand afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG="${HOMELAB_KUBECONFIG:-$HOME/.kube/homelab-config}"
echo "Sealing for cluster: $(kubectl config current-context) ($KUBECONFIG)"
ns=echo-dashboard
out=helm/echo-dashboard/templates
creds_dir="$HOME/.config/echo-dashboard"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
seal() { kubeseal --format yaml --controller-namespace kube-system --controller-name sealed-secrets-controller; }
# Sync wave -1: secrets exist before the database and the dashboard start.
wave() { awk '{print} !done && $0 == "  namespace: '"$ns"'" {print "  annotations:"; print "    argocd.argoproj.io/sync-wave: \"-1\""; done=1}'; }

if kubectl -n "$ns" get secret echo-dashboard-postgres >/dev/null 2>&1; then
  echo "echo-dashboard-postgres already exists; this script only creates the initial secrets." >&2
  exit 1
fi
if [[ -f $creds_dir/prod.env && -z ${FORCE:-} ]]; then
  echo "$creds_dir/prod.env exists; set FORCE=1 to generate new credentials." >&2
  exit 1
fi

pass=$(openssl rand -hex 24)   # hex: safe in a URL without escaping
printf '%s' "$pass" \
  | kubectl create secret generic echo-dashboard-postgres -n "$ns" --from-file=POSTGRES_PASSWORD=/dev/stdin \
      --dry-run=client -o yaml | seal | wave > "$tmp/postgres-sealed.yaml"

(
  umask 077
  mkdir -p "$creds_dir"
  phone=$(openssl rand -hex 32); mcp=$(openssl rand -hex 32); admin=$(openssl rand -base64 18 | tr -d '/+=')
  {
    printf 'DATABASE_URL=postgresql://echo:%s@echo-dashboard-postgres:5432/echo\n' "$pass"
    printf 'PHONE_TOKEN=%s\n' "$phone"
    printf 'MCP_TOKEN=%s\n' "$mcp"
    printf 'ADMIN_PASSWORD=%s\n' "$admin"
    printf 'SESSION_SECRET=%s\n' "$(openssl rand -hex 32)"
  } > "$tmp/app.env"
  {
    printf '# Echo dashboard production credentials (written by scripts/seal-echo-dashboard.sh).\n'
    printf 'URL=https://calls.voltafinancials.com\n'
    printf 'PHONE_TOKEN=%s\nMCP_TOKEN=%s\nADMIN_PASSWORD=%s\n' "$phone" "$mcp" "$admin"
  } > "$creds_dir/prod.env"
  chmod 600 "$creds_dir/prod.env"
)
unset pass
kubectl create secret generic echo-dashboard -n "$ns" --from-env-file="$tmp/app.env" --dry-run=client -o yaml \
  | seal | wave > "$tmp/app-sealed.yaml"
rm -f "$tmp/app.env"

# Pull secret from the gh CLI token (needs read:packages: gh auth refresh -s read:packages).
# The ibg-studio pull secret cannot read this package (403). Nothing printed.
( umask 077; gh auth token > "$tmp/gh-token" )
kubectl create secret docker-registry ghcr-pull -n "$ns" --docker-server=ghcr.io \
    --docker-username="$(gh api user --jq .login)" --docker-password="$(< "$tmp/gh-token")" --dry-run=client -o yaml \
  | seal | wave > "$tmp/ghcr-pull-sealed.yaml"
rm -f "$tmp/gh-token"

mv "$tmp/postgres-sealed.yaml" "$tmp/app-sealed.yaml" "$tmp/ghcr-pull-sealed.yaml" "$out/"
echo "Wrote $out/{postgres,app,ghcr-pull}-sealed.yaml (encrypted; safe to commit)."
echo "Client credentials: $creds_dir/prod.env (0600)."
