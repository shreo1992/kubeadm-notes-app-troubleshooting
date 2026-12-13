# Notes App on kubeadm: Deployment & Cluster Troubleshooting

Deploying a Flask + Redis notes API to a self-managed **kubeadm** cluster, and the
troubleshooting that took it from `ContainerCreating` to a working end-to-end request.

The app manifest turned out to be correct. The cluster under it was missing its pod network,
kube-proxy, CoreDNS, an RBAC binding and the app's Redis backend. This repo documents each
symptom, how it was diagnosed, the root cause and the fix.

> The application itself comes from [notes-app](https://github.com/shreo1992/notes-app)
> (Docker Compose version). This project takes it onto Kubernetes.

---

## Architecture

```
                 NodePort (any node)
                        │
                   kube-proxy
                        │
        ┌───────────────┴───────────────┐   flannel (VXLAN) pod network 10.244.0.0/16
        ▼               ▼               ▼
   notes-app       notes-app       notes-app      3 replicas on node01 (local image)
        └───────────────┬───────────────┘
                        │  redis://redis:6379   (name resolved by CoreDNS)
                        ▼
                  Service: redis
                        │
                   Redis 7 Pod
```

| Component | Details |
|-----------|---------|
| Cluster | kubeadm v1.36.8, 1 control plane + 2 workers (`node01`, `node02`), containerd |
| CNI | Flannel, pod CIDR `10.244.0.0/16` |
| Services | Service CIDR `10.96.0.0/12`, cluster DNS `10.96.0.10` |
| App | Flask on port 5000: `GET /health`, `GET/POST /notes` |
| Data | Redis list `notes`, reached through the `redis` Service |
| Image | `notes-app:v1` built locally, imported into containerd on `node01` (no registry) |

## Repository layout

```
.
├── app/                              # Flask app, requirements, Dockerfile
├── k8s/
│   ├── 00-namespace.yaml
│   ├── 10-redis.yaml                 # Redis Deployment + Service
│   └── 20-notes-app.yaml             # notes-app Deployment + NodePort Service
├── fixes/
│   ├── restore-cluster-addons.sh     # kube-proxy, CoreDNS, flannel, RBAC, in order
│   ├── apiserver-kubelet-rbac.yaml   # fixes exec/logs/port-forward "Forbidden"
│   └── kubeadm-cluster-config.yaml   # rebuilds the missing kubeadm-config ConfigMap
└── scripts/
    └── smoke-test.sh                 # end-to-end test across nodes and replicas
```

## Quick start

```bash
# 1. Build the image and import it on node01 (into containerd's k8s.io namespace)
docker build -t notes-app:v1 app/
docker save notes-app:v1 -o notes-app-v1.tar
scp notes-app-v1.tar node01:
ssh node01 sudo ctr -n k8s.io images import notes-app-v1.tar
ssh node01 sudo crictl images | grep notes-app      # docker.io/library/notes-app:v1

# 2. Deploy
kubectl apply -f k8s/

# 3. Test end to end
./scripts/smoke-test.sh <node01-ip> <controlplane-ip>
```

Manual test:

```bash
NP=$(kubectl -n notes-lab get svc notes-app -o jsonpath='{.spec.ports[0].nodePort}')
curl -s -X POST -H 'Content-Type: application/json' -d '{"text":"first note"}'  http://<node01-ip>:$NP/notes
curl -s -X POST -H 'Content-Type: application/json' -d '{"text":"second note"}' http://<controlplane-ip>:$NP/notes
curl -s http://<node01-ip>:$NP/notes
# {"notes":["first note","second note"]}
```

---

## Troubleshooting log

Each fault only became visible after the one before it was fixed.

### Pre-flight: ruling out the obvious

Before blaming the cluster, I checked the things that usually break a locally imported image:

| Check | Command | Result |
|-------|---------|--------|
| Image is in the CRI namespace with the exact name | `ctr -n k8s.io images ls \| grep notes-app` | `docker.io/library/notes-app:v1`, `io.cri-containerd.image=managed` ✅ |
| Image architecture matches the node | `kubectl get node node01 -o jsonpath='{.status.nodeInfo.architecture}'` | `amd64` image, `amd64` node ✅ |
| `nodeSelector` value matches the node label | `kubectl get node node01 -L kubernetes.io/hostname` | `node01` ✅ |

Image and scheduling were fine, so the problem had to be somewhere else.

### Fault 1: Pods stuck in `ContainerCreating` (no CNI)

**Symptom**

```
notes-app-56fbdbc5db-8t27z   0/1   ContainerCreating   0   2m11s

Warning  FailedCreatePodSandBox  kubelet  Failed to create pod sandbox: ...
plugin type="flannel" failed (add): failed to load flannel 'subnet.env' file:
open /run/flannel/subnet.env: no such file or directory
```

**Diagnosis**

- The kubelet calls the flannel CNI plugin, and the plugin reads `/run/flannel/subnet.env`.
  The flannel agent pod on each node writes that file.
- `kubectl get pods -A | grep flannel` returned nothing, and **`kubectl get ds -A` returned
  no DaemonSets at all**.
- The nodes still showed `Ready` because a leftover `/etc/cni/net.d/10-flannel.conflist`
  existed. Node readiness only checks that a CNI config is present, not that it works.

**Root cause:** Flannel was never installed (or was removed). Since kube-proxy is also a
DaemonSet on kubeadm, it was missing as well.

### Fault 2: kube-proxy and CoreDNS missing

**Diagnosis**

```bash
kubectl -n kube-system get deploy,pods
# only etcd, kube-apiserver, kube-controller-manager, kube-scheduler (static pods)
```

No `coredns` Deployment and no `kube-proxy` DaemonSet. All kubeadm addons were gone, which
matches `kubeadm init --skip-phases=addon/all` or deliberate removal. Without them:

- **kube-proxy** missing → ClusterIP/NodePort Services are not routed.
- **CoreDNS** missing → Service names like `redis` don't resolve.

Before reinstalling, I verified the values the addons depend on:

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,CIDR:.spec.podCIDR
# controlplane 10.244.2.0/24, node01 10.244.0.0/24, node02 10.244.1.0/24   → controller-manager OK
grep -A1 clusterDNS /var/lib/kubelet/config.yaml
# 10.96.0.10                                                                 → service CIDR 10.96.0.0/12
```

The `kube-system/kubeadm-config` ConfigMap was **also missing**, so the cluster config had to
be read from the API server manifest and the kubelet config.

**Fix** (`fixes/restore-cluster-addons.sh`)

```bash
sudo kubeadm init phase addon all \
  --kubeconfig /etc/kubernetes/admin.conf \
  --control-plane-endpoint <controlplane-ip>:6443 \
  --pod-network-cidr 10.244.0.0/16 \
  --service-cidr 10.96.0.0/12

kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
```

**Result:** `kube-flannel` and `kube-proxy` DaemonSets 3/3, CoreDNS Running, and notes-app
pods `1/1 Running`.

### Fault 3: `kubectl exec` / `logs` forbidden (RBAC)

**Symptom**

```
error: unable to upgrade connection: Forbidden
(user=kube-apiserver-kubelet-client, verb=create, resource=nodes, subresource(s)=[proxy])
```

**Diagnosis**

For `exec`, `logs` and `port-forward`, the API server connects to the kubelet using the
`apiserver-kubelet-client` certificate. The kubelet then asks the API server, through RBAC,
whether that user is allowed in.

```bash
openssl x509 -in /etc/kubernetes/pki/apiserver-kubelet-client.crt -noout -subject
# subject=CN=kube-apiserver-kubelet-client          ← no O=system:masters group
```

With no group that bypasses RBAC, the user needs an explicit binding. kubeadm normally
creates one, but it was missing like the other bootstrap objects.

**Fix** (`fixes/apiserver-kubelet-rbac.yaml`)

```bash
kubectl create clusterrolebinding kube-apiserver-kubelet-client \
  --clusterrole=system:kubelet-api-admin \
  --user=kube-apiserver-kubelet-client
```

> Side note: running `kubectl` with no kubeconfig gives
> `The connection to the server localhost:8080 was refused`. That's a client-side problem
> (wrong host or user, `KUBECONFIG` not set), not a cluster fault.

### Fault 4: `POST /notes` returns 500 (no Redis)

**Symptom:** `/health` returned 200, but writing a note returned `500 Internal Server Error`.

**Diagnosis**

```bash
kubectl -n notes-lab logs -l app=notes-app --tail=30 --prefix
# redis.exceptions.ConnectionError: Error -2 connecting to redis:6379. Name or service not known.
```

`Error -2` is a DNS failure. To tell "no Service" apart from "DNS broken":

```bash
kubectl -n notes-lab get svc redis
# Error from server (NotFound)                                  ← no Service
kubectl -n notes-lab exec deploy/notes-app -- python -c \
  "import socket;print(socket.gethostbyname('kubernetes.default.svc.cluster.local'))"
# 10.96.0.1                                                     ← CoreDNS works
```

**Root cause:** The app's prerequisite, a Redis Service named `redis`, was never deployed.

**Fix:** `kubectl apply -f k8s/10-redis.yaml`. No app restart was needed, because the
Redis client connects on each request.

### Final verification

```
{"added":"first note"}                       ← POST through node01
{"added":"second note"}                      ← POST through controlplane (crosses nodes)
{"notes":["first note","second note"]}       ← GET: shared state in Redis
```

Full path confirmed: **NodePort → kube-proxy → flannel → notes-app → CoreDNS → Redis**.

---

## Summary of faults

| # | Symptom | Root cause | Fix |
|---|---------|-----------|-----|
| 1 | `ContainerCreating`, `FailedCreatePodSandBox`, missing `/run/flannel/subnet.env` | No CNI agent; stale CNI config made nodes look `Ready` | Install flannel |
| 2 | No DaemonSets, no CoreDNS | kubeadm addons skipped or removed | `kubeadm init phase addon all` |
| 3 | `exec`/`logs` → `Forbidden (user=kube-apiserver-kubelet-client)` | Missing ClusterRoleBinding to `system:kubelet-api-admin` | Create the binding |
| 4 | `POST /notes` → 500, `Error -2 ... Name or service not known` | Redis Service never deployed | Deploy Redis + Service |
| - | `kubeadm-config` ConfigMap missing | Bootstrap config not uploaded | `kubeadm init phase upload-config` (`fixes/kubeadm-cluster-config.yaml`) |

## Triage order that worked

1. **Pod status and Events first**: `kubectl describe pod` showed the real error (CNI) right away.
2. **Check the platform before the app**: `kubectl get ds -A` and `kubectl -n kube-system get pods`
   showed that whole components were missing.
3. **Check inputs before reinstalling anything**: pod CIDRs, service CIDR and `clusterDNS`, so
   the restored addons match what the nodes expect.
4. **Read the error's user and verb**: the `Forbidden` message named the exact identity
   and permission missing.
5. **Split DNS from Service problems**: resolve a name that always exists
   (`kubernetes.default`) before blaming CoreDNS.

## Improvements and lessons

- **`imagePullPolicy: Never`** for locally imported images. A bad import fails fast with
  `ErrImageNeverPull` instead of a misleading registry `pull access denied`.
- **Readiness should reflect dependencies.** `/health` always returns `ok`, so pods stay
  Ready while Redis is down and requests fail with 500. A `/health` that calls `r.ping()`
  and returns 503 on failure would take pods out of rotation.
- **Requests and limits** were added so three replicas on one node can't starve it.
- **Not production-ready by design:** single-node pinning (no registry), Flask dev server
  (use gunicorn), and Redis without a PersistentVolume (data is lost if the Redis pod is
  deleted).

## Author

**Shrief Elshorbagy**, Senior Linux Administrator moving into DevOps / Platform Engineering.
RHCE · RHCSA · CompTIA Linux+
