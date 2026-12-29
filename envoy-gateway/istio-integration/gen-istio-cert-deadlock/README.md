# gen-istio-cert first-deploy deadlock

`gen-istio-cert` runs in the Gateway's own Envoy pod and writes the Secret used by the Gateway's
only listener, so on a fresh deploy:

1. The HTTPS listener is invalid until the `istio-certs` Secret exists.
2. Envoy Gateway doesn't create the Envoy Deployment until a listener is valid.
3. The Secret isn't created until the Envoy pod runs `gen-istio-cert`.

Tested with Envoy Gateway v1.10.1, Istio 1.32.0 and gen-istio-cert v0.7.0.

## Setup

```shell
kind create cluster --name gen-istio-cert-deadlock
istioctl install -y --set profile=minimal
helm upgrade -i eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.1 \
  -n envoy-gateway-system --create-namespace --wait
```

## Reproduce

```shell
kubectl apply -f https-only.yaml
```

Neither the Deployment nor the Secret ever appears:

```shell
kubectl get deploy -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=eg-istio
kubectl get secret istio-certs -n ingress
kubectl get gateway eg-istio -n ingress \
  -o jsonpath='{range .status.listeners[0].conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
kubectl logs -n envoy-gateway-system deploy/envoy-gateway | grep "Skipping infra creation"
```

```text
No resources found in envoy-gateway-system namespace.
Error from server (NotFound): secrets "istio-certs" not found
ResolvedRefs=False InvalidCertificateRef: No valid secrets exist: certificate refs 0: Secret ingress/istio-certs does not exist.
Accepted=True Accepted: Listener has been successfully translated
Programmed=False Invalid: Listener is invalid, see other Conditions for details.
... Infra IR was updated, but no listeners were found. Skipping infra creation.
```

## Workaround A: a listener that doesn't need the Secret

```shell
kubectl patch gateway eg-istio -n ingress --type json \
  -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"bootstrap","protocol":"HTTP","port":80}}]'
```

The pod starts, the Secret is created and the `https` listener becomes `Programmed=True`. The
extra listener can then be removed, but a fresh deploy will need it again:

```shell
kubectl patch gateway eg-istio -n ingress --type json -p '[{"op":"remove","path":"/spec/listeners/1"}]'
```

## Workaround B: a placeholder Secret

Start again from the deadlock:

```shell
kubectl delete -f https-only.yaml
kubectl apply -f https-only.yaml
```

```shell
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=placeholder \
  -keyout /tmp/placeholder.key -out /tmp/placeholder.crt
kubectl create secret tls istio-certs -n ingress \
  --cert=/tmp/placeholder.crt --key=/tmp/placeholder.key
```

Once the pod is running, `gen-istio-cert` replaces the placeholder. The issuer changes from
`CN=placeholder` to `O=cluster.local`:

```shell
kubectl get secret istio-certs -n ingress -o jsonpath='{.data.tls\.crt}' | base64 -d \
  | openssl x509 -noout -issuer
```

Create the placeholder only once. If it's managed with `kubectl apply` or GitOps, applying it again
restores the placeholder cert but keeps the `tetrate.io/lastUpdateAt` annotation. `gen-istio-cert`
then logs "skipping update", and Envoy serves the placeholder until the annotation is an hour old.

## Cleanup

```shell
kind delete cluster --name gen-istio-cert-deadlock
```
