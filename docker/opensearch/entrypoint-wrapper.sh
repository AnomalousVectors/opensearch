#!/bin/bash
set -e
CONF_SRC="${OPENSEARCH_PATH_CONF:-/usr/share/opensearch/config}"
CERT_DIR="$CONF_SRC/certs"

# The upstream entrypoint reads security files from the image config directory.
SECURITY_CONFIG=/usr/share/opensearch/config/opensearch-security
enable_client_certificate_auth() {
  local config="$SECURITY_CONFIG/config.yml"
  local roles="$SECURITY_CONFIG/roles_mapping.yml"
  local tmp
  tmp="$(mktemp)"
  if ! awk '
    /^      clientcert_auth_domain:/ { in_client = 1 }
    in_client && /^      [a-z]/ && !/^      clientcert_auth_domain:/ { in_client = 0 }
    in_client && /^        http_enabled:/ { $0 = "        http_enabled: true"; http_enabled = 1 }
    in_client && /^        transport_enabled:/ { $0 = "        transport_enabled: true"; transport_enabled = 1 }
    { print }
    END { if (!http_enabled || !transport_enabled) exit 1 }
  ' "$config" > "$tmp"; then
    rm -f "$tmp"
    echo "Could not enable client certificate authentication." >&2
    exit 1
  fi
  mv "$tmp" "$config"
  tmp="$(mktemp)"
  if ! awk '
    /^all_access:/ { in_access = 1 }
    in_access && /^[^[:space:]]/ && !/^all_access:/ { in_access = 0 }
    in_access && $0 == "  - \"client\"" { mapped = 1 }
    in_access && !mapped && /^  description:/ {
      print "  users:"
      print "  - \"client\""
      mapped = 1
    }
    { print }
    END { if (!mapped) exit 1 }
  ' "$roles" > "$tmp"; then
    rm -f "$tmp"
    echo "Could not map the client certificate to all_access." >&2
    exit 1
  fi
  mv "$tmp" "$roles"
}

issue_securityadmin_cert() {
  local dir=/tmp/securityadmin-cert
  mkdir -p "$dir"
  openssl genrsa -out "$dir/key.pem" 2048
  openssl req -new -key "$dir/key.pem" -out "$dir/req.csr" \
    -subj "/C=US/ST=State/L=City/O=AnomalousVectors/OU=Dev/CN=securityadmin"
  cat > "$dir/ext" << EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature
extendedKeyUsage=clientAuth
EOF
  openssl x509 -req -in "$dir/req.csr" -CA "$CERT_DIR/root-ca.pem" -CAkey "$CERT_DIR/root-ca-key.pem" \
    -CAcreateserial -out "$dir/cert.pem" -days 1 -sha256 -extfile "$dir/ext"
  rm -f "$dir/req.csr" "$dir/ext"
}

apply_saved_client_auth() {
  local port="${OPENSEARCH_PORT:-9200}"
  local attempt code
  local admin=(
    /usr/share/opensearch/plugins/opensearch-security/tools/securityadmin.sh
    -cacert "$CERT_DIR/root-ca.pem"
    -cert /tmp/securityadmin-cert/cert.pem
    -key /tmp/securityadmin-cert/key.pem
    -icl -nhnv -h 127.0.0.1 -p "$port"
  )
  if ! issue_securityadmin_cert; then
    rm -rf /tmp/securityadmin-cert
    echo "Could not issue the temporary security administration certificate." >&2
    return
  fi
  for attempt in $(seq 1 30); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:${port}/_cluster/health" || true)"
    if [[ "$code" == 200 || "$code" == 401 ]]; then
      if "${admin[@]}" -f "$SECURITY_CONFIG/config.yml" -t config \
        && "${admin[@]}" -f "$SECURITY_CONFIG/roles_mapping.yml" -t rolesmapping; then
        rm -rf /tmp/securityadmin-cert
        echo "Applied client certificate authentication to the saved security configuration."
        return
      fi
    fi
    sleep 2
  done
  rm -rf /tmp/securityadmin-cert
  echo "Could not apply client certificate authentication to the saved security configuration." >&2
}

# Only a fresh node needs the initial users file. Restarts use the persisted security index.
if [[ "${1:-opensearch}" == opensearch || "$1" == -* ]]; then
  enable_client_certificate_auth
  if [ ! -d /usr/share/opensearch/data/nodes ]; then
    : "${OPENSEARCH_INITIAL_ADMIN_PASSWORD:?An initial admin password is required for first start}"
    admin_hash="$(/usr/share/opensearch/plugins/opensearch-security/tools/hash.sh -env OPENSEARCH_INITIAL_ADMIN_PASSWORD)"
    unset OPENSEARCH_INITIAL_ADMIN_PASSWORD
    ADMIN_HASH="${admin_hash:?Could not hash the initial admin password}" envsubst \
      < /templates/internal_users.yml > "$SECURITY_CONFIG/internal_users.yml"
  else
    apply_saved_client_auth &
  fi
fi

# Generate certs if any required certificate is missing.
if [ ! -f "$CERT_DIR/opensearch.pem" ] || [ ! -f "$CERT_DIR/opensearch-key.pem" ] || \
   [ ! -f "$CERT_DIR/dashboards.pem" ] || [ ! -f "$CERT_DIR/dashboards-key.pem" ] || \
   [ ! -f "$CERT_DIR/client.pem" ] || [ ! -f "$CERT_DIR/client-key.pem" ]; then
  echo "Certs missing in $CERT_DIR; generating..."
  /usr/share/opensearch/scripts/generate-certs.sh "$CERT_DIR"
fi

# Tighten private-key modes on every start (Linux bind mounts; no-op if FS ignores mode bits)
if [ -d "$CERT_DIR" ]; then
  chmod 700 "$CERT_DIR" 2>/dev/null || true
  for key in "$CERT_DIR"/*-key.pem; do
    if [ -f "$key" ]; then
      chmod 600 "$key" 2>/dev/null || true
    fi
  done
fi

# Substitute env vars in opensearch.yml (OPENSEARCH_BIND_ADDRESS, OPENSEARCH_PORT, etc.) so .env is single source of truth
RESOLVED_CONF="/tmp/opensearch-config"
mkdir -p "$RESOLVED_CONF"

# Keep the full config tree so security bootstrap files are available
cp -a "$CONF_SRC/." "$RESOLVED_CONF/"

# Render opensearch.yml from env vars into the resolved config
envsubst < "$CONF_SRC/opensearch.yml" > "$RESOLVED_CONF/opensearch.yml"

# Ensure mounted certs are used from source config path
[ -d "$CONF_SRC/certs" ] && ln -sfn "$CONF_SRC/certs" "$RESOLVED_CONF/certs"
export OPENSEARCH_PATH_CONF="$RESOLVED_CONF"

cd /usr/share/opensearch
exec ./opensearch-docker-entrypoint.sh "$@"
