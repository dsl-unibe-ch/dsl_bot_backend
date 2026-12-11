#!/usr/bin/env bash
# Create or update the Kubernetes Secret `langfuse-secrets` and ConfigMap `langfuse-azure` (DSLBOT-62).
# Called by `make langfuse-secrets-prod`; safe to re-run.
#
# - Generated values (salt, encryption key, NextAuth secret, ClickHouse password) are created once
#   and then kept. Changing salt or encryption key would break existing API keys and encrypted data.
# - Postgres and storage values come from Terraform outputs (passed in by make).
# - The Entra ID client secret comes from LANGFUSE_AZURE_AD_CLIENT_SECRET; if unset, the existing value is kept.
# Values are passed to kubectl through a temporary env file (mode 600), not on the command line.
# Key Vault migration: DSLBOT-22.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${NAMESPACE:?}" "${POSTGRES_HOST:?}" "${POSTGRES_USER:?}" "${POSTGRES_DATABASE:?}" "${POSTGRES_PASSWORD:?}"
: "${STORAGE_ACCOUNT_NAME:?}" "${STORAGE_ACCOUNT_KEY:?}" "${BACKUP_CONTAINER:?}"

existing() {
  kubectl get secret langfuse-secrets -n "$NAMESPACE" -o "jsonpath={.data.$1}" 2>/dev/null | base64 -d 2>/dev/null || true
}

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

SALT=$(existing salt);                         [ -n "$SALT" ] || SALT=$(openssl rand -base64 32)
ENCRYPTION_KEY=$(existing encryption-key);     [ -n "$ENCRYPTION_KEY" ] || ENCRYPTION_KEY=$(openssl rand -hex 32)
NEXTAUTH_SECRET=$(existing nextauth-secret);   [ -n "$NEXTAUTH_SECRET" ] || NEXTAUTH_SECRET=$(openssl rand -base64 32)
CLICKHOUSE_PASSWORD=$(existing clickhouse-password); [ -n "$CLICKHOUSE_PASSWORD" ] || CLICKHOUSE_PASSWORD=$(openssl rand -hex 24)

AZURE_AD_CLIENT_SECRET="${LANGFUSE_AZURE_AD_CLIENT_SECRET:-$(existing azure-ad-client-secret)}"
if [ -z "$AZURE_AD_CLIENT_SECRET" ]; then
  echo "ERROR: set LANGFUSE_AZURE_AD_CLIENT_SECRET (the Entra ID app's client secret *value*) for the first run." >&2
  exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
chmod 700 "$TMP"
umask 077
cat > "$TMP/secrets.env" <<EOF
salt=$SALT
encryption-key=$ENCRYPTION_KEY
nextauth-secret=$NEXTAUTH_SECRET
clickhouse-password=$CLICKHOUSE_PASSWORD
postgres-password=$POSTGRES_PASSWORD
storage-account-key=$STORAGE_ACCOUNT_KEY
azure-ad-client-secret=$AZURE_AD_CLIENT_SECRET
EOF

kubectl create secret generic langfuse-secrets -n "$NAMESPACE" \
  --from-env-file="$TMP/secrets.env" --dry-run=client -o yaml | kubectl apply -f -

kubectl create configmap langfuse-azure -n "$NAMESPACE" \
  --from-literal=postgres-host="$POSTGRES_HOST" \
  --from-literal=postgres-user="$POSTGRES_USER" \
  --from-literal=postgres-database="$POSTGRES_DATABASE" \
  --from-literal=storage-account-name="$STORAGE_ACCOUNT_NAME" \
  --from-literal=backup-container="$BACKUP_CONTAINER" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "langfuse-secrets and langfuse-azure are up to date in namespace $NAMESPACE."
