#!/usr/bin/env bash
# Restores the cluster components that were missing, in dependency order.
# Run on the control plane as root. Usage: sudo ./restore-cluster-addons.sh <controlplane-ip>
set -euo pipefail

CP_IP="${1:?usage: $0 <controlplane-ip>}"
POD_CIDR="10.244.0.0/16"
SVC_CIDR="10.96.0.0/12"
export KUBECONFIG=/etc/kubernetes/admin.conf

echo "== Sanity checks"
kubectl get nodes -o custom-columns=NAME:.metadata.name,CIDR:.spec.podCIDR
grep service-cluster-ip-range /etc/kubernetes/manifests/kube-apiserver.yaml

echo "== 1. kube-proxy + CoreDNS"
kubeadm init phase addon all \
  --kubeconfig "$KUBECONFIG" \
  --control-plane-endpoint "${CP_IP}:6443" \
  --pod-network-cidr "$POD_CIDR" \
  --service-cidr "$SVC_CIDR"

echo "== 2. Flannel CNI"
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml

echo "== 3. API server -> kubelet RBAC (exec/logs/port-forward)"
kubectl apply -f "$(dirname "$0")/apiserver-kubelet-rbac.yaml"

echo "== Waiting for DaemonSets and CoreDNS"
kubectl -n kube-flannel rollout status ds/kube-flannel-ds --timeout=180s
kubectl -n kube-system rollout status ds/kube-proxy --timeout=180s
kubectl -n kube-system rollout status deploy/coredns --timeout=180s

kubectl get ds -A
