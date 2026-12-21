#!/usr/bin/env bash
# Startar ett kind-kluster, installerar diagrammet och testar tjänsten på riktigt:
# anrop, data som överlever omstart av podden och nätverkspolicyn.
set -euo pipefail

CLUSTER="${CLUSTER:-driftlabb}"
IMAGE="driftlabb:0.1.0"
NS="driftlabb"

cleanup() { [[ "${KEEP:-0}" == 1 ]] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; }
trap cleanup EXIT

grep -qx "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)" || kind create cluster --name "$CLUSTER" --wait 120s
docker build -q -t "$IMAGE" .
kind load docker-image "$IMAGE" --name "$CLUSTER"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
# Namnrymden kräver Pod Security-nivån "restricted": diagrammet måste klara den strängaste nivån.
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted --overwrite
helm upgrade --install dl helm/driftlabb -n "$NS" --wait --timeout 180s

curlpod() { # $1 = namn, $2 = etikett eller tom, resten = curl-argument
  # Även testpoddarna måste klara nivån "restricted", annars stoppas de av namnrymden.
  local name="$1" label="$2" ov; shift 2
  ov=$(python3 - "$name" "$@" <<'PY'
import json, sys
name, args = sys.argv[1], sys.argv[2:]
print(json.dumps({"spec": {
    "securityContext": {"runAsNonRoot": True, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
    "containers": [{"name": name, "image": "curlimages/curl:8.10.1",
                    "args": ["curl", "-sS", "--max-time", "5", *args],
                    "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}))
PY
)
  kubectl -n "$NS" run "$name" --rm -i --restart=Never --quiet \
    ${label:+--labels="$label"} --image=curlimages/curl:8.10.1 --overrides="$ov"
}

echo "== skriv och läs"
curlpod c1 access=driftlabb -XPUT -d '{"text":"e2e"}' http://dl/api/notes/e2e
out=$(curlpod c2 access=driftlabb http://dl/api/notes/e2e)
grep -q '"text": "e2e"' <<<"$out" || { echo "FEL: läsning gav $out"; exit 1; }

echo "== data överlever att podden tas bort"
kubectl -n "$NS" delete pod -l app.kubernetes.io/instance=dl --wait
kubectl -n "$NS" rollout status deploy/dl --timeout 120s
out=$(curlpod c3 access=driftlabb http://dl/api/notes/e2e)
grep -q '"text": "e2e"' <<<"$out" || { echo "FEL: data försvann: $out"; exit 1; }

echo "== podd utan etikett blockeras av nätverkspolicyn"
if curlpod c4 "" http://dl/healthz; then
  echo "FEL: anropet släpptes igenom"; exit 1
fi

echo "== säkerhetsinställningar i den körande podden"
pod=$(kubectl -n "$NS" get pod -l app.kubernetes.io/instance=dl -o jsonpath='{.items[0].metadata.name}')
uid=$(kubectl -n "$NS" exec "$pod" -- id -u)
[[ "$uid" == 10001 ]] || { echo "FEL: kör som uid $uid"; exit 1; }
if kubectl -n "$NS" exec "$pod" -- sh -c 'touch /app/x' 2>/dev/null; then
  echo "FEL: rotfilsystemet går att skriva"; exit 1
fi
echo "OK: alla e2e-test gick igenom"
