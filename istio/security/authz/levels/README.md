# AuthorizationPolicy at different levels

How Istio combines `AuthorizationPolicy` resources from the mesh, root namespace, namespace and workload levels.

A lower level does **not** override a higher one. All policies that apply to a workload are combined:

1. Any DENY policy matches: denied.
2. No ALLOW policy applies to the workload: allowed.
3. Any ALLOW policy matches: allowed.
4. Otherwise: denied.

## Policies

"Mesh" and "root" policies both live in the root namespace (`istio-system`). The difference is the selector.

| Level     | Namespace      | Selector       | Policy                        | Effect                                             |
| --------- | -------------- | -------------- | ----------------------------- | -------------------------------------------------- |
| Mesh      | `istio-system` | none           | `mesh-allow-nothing`          | Default deny for every workload in the mesh        |
| Root      | `istio-system` | `app: httpbin` | `root-httpbin-deny-status`    | DENY `/status/*` on httpbin in all namespaces      |
| Namespace | `sidecar`      | none           | `namespace-allow-get`         | ALLOW `GET` from workloads in `sidecar`            |
| Workload  | `sidecar`      | `app: httpbin` | `workload-httpbin-allow-post` | ALLOW `POST /post` from the `curl` service account |

## Run

> **Warning:** `mesh-allow-nothing` also blocks the ingress gateway and every other workload in the mesh. Use a test cluster.

```shell
cd istio/security/authz/levels

kubectl apply -f levels-app.yaml
./levels-verify.sh baseline   # no policies, everything is allowed

kubectl apply -f levels.yaml
./levels-verify.sh            # policies enforced
```

## Result

Verified with Istio 1.32.0 in sidecar mode.

| From            | Request                                     | Without policies | With policies | Decided by                                             |
| --------------- | ------------------------------------------- | ---------------- | ------------- | ------------------------------------------------------ |
| `sidecar`       | `GET httpbin.sidecar/get`                   | 200              | 200           | Namespace ALLOW                                        |
| `sidecar`       | `POST httpbin.sidecar/post`                 | 200              | 200           | Workload ALLOW                                         |
| `sidecar`       | `POST httpbin.sidecar/anything`             | 200              | 403           | No ALLOW matches                                       |
| `sidecar`       | `GET httpbin.sidecar/status/200`            | 200              | 403           | Root DENY wins over namespace ALLOW                    |
| `sidecar-other` | `GET httpbin.sidecar/get`                   | 200              | 403           | No ALLOW matches                                       |
| `sidecar-other` | `GET httpbin.sidecar-other/get`             | 200              | 403           | Mesh default deny, no ALLOW in that namespace          |
| `sidecar-other` | `GET istio-ingressgateway.istio-system/get` | 200              | 403           | Mesh default deny (checked by hand, not in the script) |

## Notes

- Policy changes are not instant: right after applying, some requests still returned 200 for a few seconds. `levels-verify.sh` retries for up to 30 seconds (`WAIT=<seconds>` to change it).
- `istioctl validate` warns about `root-httpbin-deny-status`: a DENY rule with only HTTP attributes denies all traffic on TCP ports. This is fine here because httpbin only serves HTTP; otherwise set `ports` in the rule.
- `namespaces` and `principals` match the peer identity, so they require mTLS.

## Clean up

```shell
kubectl delete -f levels.yaml
kubectl delete -f levels-app.yaml
```
