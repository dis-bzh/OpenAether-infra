#!/usr/bin/env bash
# Named-identity drill on a LIVE cluster (apps #87): issue, use, renew without the shared credential, cut, expire.
#
# It issues two throwaway people with kubeconfig-new.sh (a reader and an admin, 10 minutes), reads what each may and may not
# do from the API server itself, renews the admin from its OWN kubeconfig, and with --wait-expiry waits until the certificate
# is refused. It writes to the cluster: CertificateSigningRequests, deleted at once, and with --cut it deletes the
# oa-readers binding and puts it back (Flux restores it too); no other holder of the group can read meanwhile.
# Needs the apps platform-rbac brick. Everything it issues lives in a temporary directory and expires in 10 minutes.
#
# Usage: KUBECONFIG=<admin kubeconfig> identity-drill.sh [--cut] [--wait-expiry]   (--wait-expiry: about 10 minutes)
set -uo pipefail
CUT=0; EXPIRY=0
for a in "$@"; do
  case "$a" in
    --cut) CUT=1 ;; --wait-expiry) EXPIRY=1 ;;
    *) echo "usage: identity-drill.sh [--cut] [--wait-expiry]" >&2; exit 2 ;;
  esac
done
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="$(mktemp -d)"; PASS=0; FAIL=0
BINDING=""
restore() { [ -z "$BINDING" ] || { kubectl create -f "$BINDING" >/dev/null 2>&1 || kubectl get clusterrolebinding oa-readers >/dev/null 2>&1 || echo "✗ oa-readers was NOT restored: re-apply the apps platform-rbac brick" >&2; BINDING=""; }; }
trap 'restore; rm -rf "$W"' EXIT
ok()  { printf '  ✓ %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$*"; FAIL=$((FAIL + 1)); }
as() { local k="$1"; shift; kubectl --kubeconfig "$W/$k" "$@" 2>&1; }
# may WHO yes|no LABEL VERB RESOURCE [ARGS]: the API server's own answer, not a guess from the role
may() {
  local who="$1" want="$2" label="$3" got; shift 3
  got="$(kubectl --kubeconfig "$W/$who" auth can-i "$@" 2>/dev/null)"
  [ "$got" = "$want" ] && ok "$label: $got" || bad "$label: '${got:-no answer}', expected $want"
}
issue() { "$HERE/kubeconfig-new.sh" "$1" --role "$2" --ttl 10m --out "$W/$3" >"$W/log" 2>&1; }

for b in oa-readers oa-admins; do
  kubectl get clusterrolebinding "$b" >/dev/null 2>&1 || { echo "✗ no ClusterRoleBinding $b: the apps platform-rbac brick is not reconciled" >&2; exit 1; }
done
echo "=== issue ==="
issue drill-reader reader reader && ok "a reader is issued" || { bad "reader: $(cat "$W/log")"; exit 1; }
issue drill-admin admin admin && ok "an admin is issued" || { bad "admin: $(cat "$W/log")"; exit 1; }
START="$(date +%s)"
echo "=== use ==="
[ "$(as reader auth whoami -o jsonpath='{.status.userInfo.username}')" = drill-reader ] && ok "the API server names the person: drill-reader" || bad "whoami: $(as reader auth whoami)"
may reader yes "the reader lists pods" list pods -A
may reader no  "the reader reads Secrets" get secrets -A
may reader no  "the reader deletes pods" delete pods -A
may reader no  "the reader files a certificate request" create certificatesigningrequests
may admin  yes "the admin reads Secrets" get secrets -A
may admin  yes "the admin files a certificate request" create certificatesigningrequests

echo "=== renew without the shared credential ==="
KUBECONFIG="$W/admin" issue drill-admin admin admin2 && [ "$(as admin2 auth whoami -o jsonpath='{.status.userInfo.username}')" = drill-admin ] \
  && ok "the admin renews from their own kubeconfig" || bad "renewal: $(cat "$W/log")"
KUBECONFIG="$W/reader" issue drill-reader reader reader2 && bad "a reader renewed alone" || ok "a reader cannot renew alone"
openssl ecparam -name prime256v1 -genkey -noout -out "$W/k" 2>/dev/null
openssl req -new -key "$W/k" -subj "/O=system:masters/CN=drill-admin" -out "$W/csr" 2>/dev/null
OUT="$(printf 'apiVersion: certificates.k8s.io/v1\nkind: CertificateSigningRequest\nmetadata: {name: oa-drill-masters}\nspec:\n  signerName: kubernetes.io/kube-apiserver-client\n  usages: [client auth]\n  request: %s\n' "$(base64 <"$W/csr" | tr -d '\n')" \
  | kubectl --kubeconfig "$W/admin" create -f - 2>&1)"
if grep -q 'system:masters' <<<"$OUT" && grep -qi 'forbidden' <<<"$OUT"; then ok "system:masters cannot be requested, even by an admin"
else bad "system:masters request: $OUT"; kubectl delete csr oa-drill-masters --ignore-not-found >/dev/null 2>&1; fi

if [ "$CUT" = 1 ]; then
  echo "=== cut the group ==="
  kubectl get clusterrolebinding oa-readers -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' >"$W/binding.json" && BINDING="$W/binding.json"
  kubectl delete clusterrolebinding oa-readers >/dev/null; T0="$(date +%s)"
  for _ in $(seq 30); do [ "$(kubectl --kubeconfig "$W/reader" auth can-i list pods -A 2>/dev/null)" = no ] && break; sleep 1; done
  may reader no "the reader after the binding is deleted ($(($(date +%s) - T0)) s)" list pods -A
  restore
  kubectl get clusterrolebinding oa-readers >/dev/null 2>&1 && ok "the binding is back" || bad "the binding is not back"
fi

if [ "$EXPIRY" = 1 ]; then
  echo "=== expiry ==="
  while [ $(($(date +%s) - START)) -lt 720 ]; do as reader get --raw /version >/dev/null || break; sleep 5; done
  OUT="$(as reader get --raw /version)"; T=$(($(date +%s) - START))
  if grep -qiE 'unauthorized|logged in|expired|provide credentials' <<<"$OUT"; then ok "the certificate is refused after $T s"; else bad "after $T s: $(head -c 200 <<<"$OUT")"; fi
fi
[ -z "$(kubectl get csr -o name | grep '/oa-drill-')" ] && ok "no request left behind" || bad "requests left behind"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
