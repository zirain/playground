#!/usr/bin/env bash
# Does Envoy reload file-referenced certs when the SDS Secret comes over ADS
# (vs. a PathConfigSource descriptor, as PR #10738 does)?
set -euo pipefail
T=$(cd "$(dirname "$0")" && pwd)
W=$T/work; rm -rf "$W"; mkdir -p "$W"
ADMIN=19901; ADS=18901

# ---- certs --------------------------------------------------------------
mkca() { # name serial
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" -set_serial "$2" \
    -keyout "$W/$1.key" -out "$W/$1.crt" 2>/dev/null; }
mkleaf() { # name serial ca
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout "$W/$1.key" -out "$W/$1.csr" 2>/dev/null
  openssl x509 -req -in "$W/$1.csr" -CA "$W/$3.crt" -CAkey "$W/$3.key" -set_serial "$2" -days 1 \
    -out "$W/$1.crt" 2>/dev/null; }
mkca ca1 0xca01; mkca ca2 0xca02
mkleaf ads-v1 0x1001 ca1;  mkleaf ads-v2 0x1002 ca2
mkleaf path-v1 0x2001 ca1; mkleaf path-v2 0x2002 ca2

# ---- k8s-style secret volume: <dir>/..<ts>/files, ..data -> ..<ts>, file -> ..data/file
populate() { # dir version leaf ca
  mkdir -p "$1/..$2"
  cp "$W/$3.crt" "$1/..$2/tls.crt"; cp "$W/$3.key" "$1/..$2/tls.key"; cp "$W/$4.crt" "$1/..$2/ca.crt"; }
mount_init() { # dir leaf ca
  mkdir -p "$1"; populate "$1" v1 "$2" "$3"
  ln -s ..v1 "$1/..data"
  for f in tls.crt tls.key ca.crt; do ln -s "..data/$f" "$1/$f"; done; }
rotate() { # dir leaf ca  -- atomic ..data swap via rename(2), as kubelet's AtomicWriter does
  populate "$1" v2 "$2" "$3"
  ln -s ..v2 "$1/..data_tmp"
  python3 -I -c 'import os,sys; os.rename(sys.argv[1]+"/..data_tmp", sys.argv[1]+"/..data")' "$1"; }
mount_init "$W/ads-certs"  ads-v1  ca1
mount_init "$W/path-certs" path-v1 ca1

# ---- PR-style descriptors (static, like the SDS ConfigMap) ---------------
mkdir -p "$W/sds"
cat > "$W/sds/path-cert.json" <<J
{"resources":[{"@type":"type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret","name":"path/cert","tls_certificate":{"certificate_chain":{"filename":"$W/path-certs/tls.crt"},"private_key":{"filename":"$W/path-certs/tls.key"}}}]}
J
cat > "$W/sds/path-ca.json" <<J
{"resources":[{"@type":"type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret","name":"path/ca","validation_context":{"trusted_ca":{"filename":"$W/path-certs/ca.crt"}}}]}
J

cat > "$W/bootstrap.yaml" <<Y
node:
  id: test
  cluster: test
admin:
  address:
    socket_address:
      address: 127.0.0.1
      port_value: $ADMIN
dynamic_resources:
  ads_config:
    api_type: GRPC
    transport_api_version: V3
    grpc_services:
    - envoy_grpc:
        cluster_name: xds
  cds_config:
    ads: {}
    resource_api_version: V3
static_resources:
  clusters:
  - name: xds
    type: STATIC
    connect_timeout: 1s
    typed_extension_protocol_options:
      envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
        "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
        explicit_http_config:
          http2_protocol_options: {}
    load_assignment:
      cluster_name: xds
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: 127.0.0.1
                port_value: $ADS
  - name: path
    type: STATIC
    connect_timeout: 1s
    load_assignment:
      cluster_name: path
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: 127.0.0.1
                port_value: 1
    transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
        sni: sds.example.com
        common_tls_context:
          tls_certificate_sds_secret_configs:
          - name: path/cert
            sds_config:
              resource_api_version: V3
              path_config_source:
                path: $W/sds/path-cert.json
          validation_context_sds_secret_config:
            name: path/ca
            sds_config:
              resource_api_version: V3
              path_config_source:
                path: $W/sds/path-ca.json
Y

# ---- run ------------------------------------------------------------------
cleanup() { pkill -P "${CP:-0}" 2>/dev/null || true; kill "${CP:-}" "${EV:-}" 2>/dev/null || true; wait 2>/dev/null || true; }
trap cleanup EXIT
(cd "$T/cp" && exec go run . -addr 127.0.0.1:$ADS -dir "$W/ads-certs") >"$W/cp.log" 2>&1 & CP=$!
for _ in $(seq 60); do grep -q listening "$W/cp.log" 2>/dev/null && break; sleep 0.5; done
envoy -c "$W/bootstrap.yaml" --log-level info --base-id 91 >"$W/envoy.log" 2>&1 & EV=$!
for _ in $(seq 60); do curl -sf localhost:$ADMIN/ready >/dev/null 2>&1 && break; sleep 0.5; done

# Print one line per TLS context: client cert serial + CA serial (hex, lowercased).
show() {
  curl -s localhost:$ADMIN/certs | python3 -I -c '
import json,sys
for c in json.load(sys.stdin).get("certificates",[]):
    leaf=[x["serial_number"] for x in c.get("cert_chain",[])]
    ca=[x["serial_number"] for x in c.get("ca_cert",[])]
    print("  client=%s ca=%s" % (",".join(leaf) or "-", ",".join(ca) or "-"))' | sort; }
clusters() { curl -s "localhost:$ADMIN/clusters?format=json" | python3 -I -c '
import json,sys; print("  clusters:", sorted(c["name"] for c in json.load(sys.stdin)["cluster_statuses"]))'; }

echo "== before rotation (expect client 1001/2001, ca ca01)"; clusters; show
rotate "$W/ads-certs"  ads-v2  ca2
rotate "$W/path-certs" path-v2 ca2
sleep 3
echo "== after ..data swap (expect client 1002/2002, ca ca02)"; show
curl -s "localhost:$ADMIN/config_dump" >"$W/config_dump.json"
echo "== config dump saved to $W/config_dump.json"
echo "== ADS snapshot version never changed; xDS pushes seen by envoy:"
curl -s localhost:$ADMIN/stats | grep -E '^cluster_manager\.cds\.update_success|^sds\.(ads|path)/(cert|ca)\.(update_success|key_rotation_failed)' || true
