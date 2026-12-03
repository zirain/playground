# Does SDS over ADS reload file-based certs?

Context: [envoyproxy/gateway#10738 (review thread)](https://github.com/envoyproxy/gateway/pull/10738#discussion_r4782889228).
The PR has Envoy Gateway write SDS descriptor JSON files into the proxy ConfigMap and load
them with `path_config_source`, so that the external SDS cluster's client cert and CA reload
when they rotate. The question: would a `Secret` sent over ADS that holds only filenames
also reload?

## Conclusion

**Yes.** When Envoy gets a `Secret` over ADS that only holds filenames, it watches those files
and reloads them on rotation, just as it does with the PR's `path_config_source` descriptors.
Generating descriptor files into the ConfigMap is **not** needed for auto-reload.

So Envoy Gateway can send `<cluster>/cert` and `<cluster>/ca` as `Secret` resources (with
filenames only) in the same xDS snapshot as the SDS cluster. That drops the
`proxy_sds.go` descriptor helpers, `ExternalSDSDescriptors` in the infra IR, and the
ConfigMap and volume changes. Users still mount the cert files themselves through EnvoyProxy.

The PR's argument against ADS (not making the SDS connection depend on the Envoy Gateway
control plane) doesn't hold, because the SDS cluster itself already comes from Envoy Gateway
over CDS. Only bootstrap-level config, like the xDS client cert, needs `path_config_source`.

## Results

Envoy 1.39.1 with one ADS server built on go-control-plane:

| | client cert serial (ads / path) | CA serial |
|---|---|---|
| before rotation | `1001` / `2001` | `ca01` |
| after the `..data` swap | `1002` / `2002` | `ca02` |

- The ADS snapshot was set once and never updated. `sds.ads/cert.update_success` and
  `sds.ads/ca.update_success` both stayed at `1`, so the reload came from Envoy watching the
  files, not from a new xDS push.
- `key_rotation_failed` was `0` for every secret.

## Setup

```mermaid
flowchart LR
  CP["cp/main.go<br/>ADS server"] -- "CDS: cluster ads<br/>SDS: Secret ads/cert, ads/ca<br/>(filenames only)" --> E[Envoy]
  B["bootstrap.yaml<br/>cluster path"] -- "path_config_source<br/>path-cert.json, path-ca.json" --> E
  E -. watches .-> F1["work/ads-certs/<br/>tls.crt, tls.key, ca.crt"]
  E -. watches .-> F2["work/path-certs/<br/>tls.crt, tls.key, ca.crt"]
```

- **`ads` cluster:** the alternative being tested. The cluster and its secrets come over ADS.
- **`path` cluster:** the PR's approach, used as a control.
- **Cert directories:** both are laid out like a mounted Kubernetes Secret
  (`file -> ..data/file`, `..data -> ..<version>`). Rotation writes a new version directory
  and swaps `..data` atomically with `rename(2)`, as kubelet does.
- **How it's checked:** the script reads the serials of the loaded certs from Envoy's
  `/certs` admin endpoint.

## Run

```sh
./run.sh
```

Requires `envoy`, `go`, `openssl` and `python3` on `PATH`. The script uses ports 19901 (admin)
and 18901 (ADS), writes generated files to `work/` (including Envoy's `config_dump.json` after
the rotation), and stops both processes on exit.

## Not covered

- Certs are checked through `/certs`, not in a real TLS handshake to an upstream.
- Only tested on Envoy 1.39.1.
- Only the default watch (the parent directory of each file). `watched_directory` wasn't set.
