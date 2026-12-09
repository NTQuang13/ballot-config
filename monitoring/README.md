# Monitoring trên kind

Chạy các lệnh từ **gốc `ballot-config/`**, dùng Bash. Cần Helm 3 hoặc 4, kubectl,
cluster `kind-ballot`, Argo CD và hai môi trường đã hoạt động theo README chính.

## 1. Hiểu các thành phần

`monitoring/` là Helm chart nhỏ bọc dependency **kube-prometheus-stack 94.6.0**.
`Chart.yaml` ghim phiên bản; `Chart.lock` khóa dependency để dựng lại.
Argo CD tải dependency, render Helm rồi đồng bộ tài nguyên vào namespace
`monitoring`. Helm dùng làm công cụ render, nên không có Helm release để chạy
`helm upgrade`/`helm uninstall`; thay đổi cấu hình qua Git và Argo CD.

| Thành phần | Nhiệm vụ |
| --- | --- |
| Prometheus Operator | Quản lý Prometheus, Alertmanager và cấu hình scrape/rule qua CRD |
| Prometheus | Scrape metrics mỗi 30 giây, đánh giá rule mỗi 30 giây |
| kube-state-metrics | Replicas, Pod status, restart, PVC và trạng thái resource Kubernetes |
| kubelet/cAdvisor | CPU và RAM của container |
| node-exporter | CPU và RAM của node |
| Grafana | Dashboard provision từ ConfigMap, datasource UID `prometheus` |
| Alertmanager | Hiển thị và nhóm alert; chưa gửi email/Slack |

Các giá trị trong `values.yaml` nằm dưới key `kube-prometheus-stack` vì đó là
dependency. Hai template riêng tạo dashboard ConfigMap và PrometheusRule từ file
JSON/YAML. Rule có label `release: monitoring`, khớp selector của Prometheus.
Giữ `helm.releaseName: monitoring` trong Application đồng nhất với cấu hình này.

Stack chung theo dõi cả dev và staging. App không có `/metrics`, vì vậy dashboard
app hiển thị metrics workload, không hiển thị request rate, HTTP latency hay số
phiếu bầu. `/healthz` và `/readyz` không phải endpoint metrics để Prometheus scrape.

Cấu hình local tắt monitor/rule etcd, scheduler, controller-manager và kube-proxy
vì kind không cung cấp các endpoint đó theo mặc định của chart. Kubelet, API
server, CoreDNS và các exporter vẫn được theo dõi. Admission webhook của Operator
tắt cho lab; kiểm tra custom rule bằng `promtool` trước khi push.

Prometheus giữ tối đa 24 giờ hoặc giới hạn retention size 2GB, dùng PVC 3Gi;
Alertmanager dùng PVC 1Gi. PVC dùng StorageClass mặc định của kind. Grafana dùng
storage tạm: dashboard/datasource được dựng lại từ Git, còn thay đổi UI không phải
nguồn cấu hình lâu dài. Node-exporter trên kind phản ánh node container/máy host
bên dưới; đừng coi đó là một máy vật lý độc lập.

## 2. Render và kiểm tra trước khi push

```bash
helm dependency build monitoring
helm lint monitoring
helm template monitoring monitoring --namespace monitoring \
  --kube-version 1.37.0 --include-crds > /tmp/ballot-monitoring.yaml

promtool check rules monitoring/rules/ballot.yaml
promtool test rules monitoring/tests/rules.test.yaml

kubectl kustomize overlays/dev > /dev/null
kubectl kustomize overlays/staging > /dev/null
git diff --check
```

Thay `--kube-version` bằng phiên bản server hiển thị trong `kubectl version` khi
cluster của bạn khác. `helm dependency build` dựng dependency từ lock; không cần
commit thư mục `monitoring/charts/`. Muốn nâng chart, sửa phiên bản trong
`Chart.yaml`, chạy `helm dependency update monitoring`, review cả lock và manifest.

`promtool` là binary trong bản phát hành Prometheus; nên dùng cùng phiên bản
Prometheus của dependency (chart này dùng 3.16.0). Nếu chưa cài binary, có thể chạy
hai bước kiểm tra rule bằng Docker:

```bash
docker run --rm --entrypoint /bin/promtool \
  --mount "type=bind,src=$PWD/monitoring,dst=/work,readonly" \
  --workdir /work prom/prometheus:v3.16.0 \
  check rules rules/ballot.yaml

docker run --rm --entrypoint /bin/promtool \
  --mount "type=bind,src=$PWD/monitoring,dst=/work,readonly" \
  --workdir /work prom/prometheus:v3.16.0 \
  test rules tests/rules.test.yaml
```

Tests kiểm tra rule không báo khi khỏe, chỉ áp dụng hai namespace Ballot, tôn
trọng thời gian `for`, phát hiện lỗi và tự resolve sau phục hồi. Có riêng tình
huống rollout staging bị kẹt trong khi Pod cũ vẫn đủ available replicas.

## 3. Push config rồi bootstrap Application

Trước tiên tạo namespace và Secret ngoài Git. Chỉ tạo Secret lần đầu:

```bash
kubectl --context=kind-ballot create namespace monitoring \
  --dry-run=client -o yaml | kubectl --context=kind-ballot apply -f -

read -r -s -p 'Mật khẩu admin Grafana: ' BALLOT_GRAFANA_PASSWORD
printf '\n'
kubectl --context=kind-ballot -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$BALLOT_GRAFANA_PASSWORD"
unset BALLOT_GRAFANA_PASSWORD
```

Commit/push tất cả thay đổi của bước monitoring, sau đó mới apply Application:

```bash
git add .gitignore README.md argocd/monitoring.yaml monitoring docs/rollback-demo.md
git commit -m "feat: add GitOps monitoring and rollback demo"
git push origin main

kubectl --context=kind-ballot apply -f argocd/monitoring.yaml
kubectl --context=kind-ballot -n argocd get applications
```

Nếu config repo private, credentials kết nối repo hiện có của Argo CD vẫn được
dùng. Argo CD cần truy cập được Helm repository/GitHub để tải dependency. Chờ UI
hiển thị Application `monitoring` **Synced / Healthy**; lần đầu có thể mất vài phút
để tải image và tạo CRD/StatefulSet. `ServerSideApply=true` trong Application
giúp apply các CRD lớn, tránh giới hạn annotation của client-side apply.

```bash
kubectl --context=kind-ballot -n monitoring get pods,services,pvc
kubectl --context=kind-ballot -n monitoring get prometheus,alertmanager,prometheusrules
kubectl --context=kind-ballot -n monitoring rollout status \
  deployment/monitoring-grafana --timeout=600s
```

Pod Grafana cần Secret `grafana-admin`; Prometheus và Alertmanager cần PVC Bound.
Nếu events báo `secret "grafana-admin" not found`, tạo Secret theo lệnh ở trên
trong đúng namespace `monitoring`; kubelet sẽ tự thử lại, không cần xóa Pod.
Prometheus/Alertmanager có thể tạm `Degraded` khi Pod chưa Ready trong lần pull
image đầu tiên. Xem events để phân biệt đang tải image với `ImagePullBackOff`.

Grafana cần thời gian migration SQLite và nạp plugin trước khi HTTP server sẵn
sàng. `startupProbe` cho phép tối đa 5 phút sau khi container chạy, giữ liveness
và readiness chờ tới khi `/healthz` trả thành công. Nếu restart kèm liveness lỗi
trong lúc log vẫn đang migration, kiểm tra cấu hình này đã được Argo CD sync;
xem `kubectl logs --previous` để phân biệt với lỗi cấu hình hoặc `OOMKilled`.
Sau khi Grafana khởi động, readiness `/api/health` vẫn quyết định Pod có phục vụ
được hay không. Secret được tạo ngoài Git; không commit mật khẩu vào values.

Nếu đã có startup probe mà Application vẫn `Progressing` lâu và Grafana restart,
đọc log **đúng Pod mới nhất**, gồm log trước lần restart:

```bash
kubectl --context=kind-ballot -n monitoring get pods \
  -l app.kubernetes.io/name=grafana --sort-by=.metadata.creationTimestamp
grafana_pod=$(kubectl --context=kind-ballot -n monitoring get pods \
  -l app.kubernetes.io/name=grafana --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1].metadata.name}')
kubectl --context=kind-ballot -n monitoring logs "$grafana_pod" -c grafana --tail=80
kubectl --context=kind-ballot -n monitoring logs "$grafana_pod" -c grafana \
  --previous --tail=80
```

`--previous` chỉ có dữ liệu sau khi container từng restart. Khi rolling update
còn Pod cũ, `logs deployment/monitoring-grafana` có thể chọn Pod cũ và gây hiểu
nhầm về trạng thái bản sửa. Metrics throttling có thể kiểm tra trong Prometheus:

```promql
sum by (pod) (
  rate(container_cpu_cfs_throttled_periods_total{namespace="monitoring",container="grafana"}[2m])
)
/
sum by (pod) (
  rate(container_cpu_cfs_periods_total{namespace="monitoring",container="grafana"}[2m])
)
```

Giá trị gần 1 nghĩa là phần lớn chu kỳ CPU có throttling; kết hợp CPU usage và
log để đánh giá. Cấu hình Grafana hiện request `500m` CPU / `256Mi` RAM, limit
`2` CPU / `768Mi` RAM. Giới hạn cũ `500m` / `256Mi` không đủ dư địa khởi động
cho Grafana 13 trên lab này. Startup probe một mình chưa giải quyết được vấn đề.

Grafana dùng `Recreate` để dừng Pod cũ trước khi tạo Pod mới, hạn chế tranh tài
nguyên trong lab một node. UI Grafana gián đoạn lúc cập nhật; Prometheus và
Alertmanager vẫn chạy riêng. Sau thay đổi, commit/push để Argo CD sync; kiểm tra
Pod mới dùng đúng resources và strategy, thay vì scale/xóa Pod liên tục.

Nếu `Pending`, xem `describe pod` và events để phân biệt thiếu tài nguyên với PVC
chưa provision. Máy cần đủ RAM cho cả Ballot, Argo CD và monitoring; tăng tài
nguyên Docker khi thiếu, không giảm requests một cách tùy ý để ép scheduling.

## 4. Mở UI và kiểm tra dữ liệu

Mỗi lệnh `port-forward` chạy trong một terminal riêng, dừng bằng `Ctrl+C`:

```bash
kubectl --context=kind-ballot -n monitoring port-forward \
  service/monitoring-grafana 3000:80
```

```bash
kubectl --context=kind-ballot -n monitoring port-forward \
  service/monitoring-prometheus 9090:9090
```

```bash
kubectl --context=kind-ballot -n monitoring port-forward \
  service/monitoring-alertmanager 9093:9093
```

Grafana: http://localhost:3000, user `admin`, mật khẩu vừa tạo. Mở **Dashboards**:

- **Ballot / Application**: chọn `ballot-dev` hoặc `ballot-staging`; xem desired,
  available, updated replicas; CPU, memory, restarts, waiting reason và alert.
- **Ballot / Cluster**: node Ready, CPU/RAM, Pod phases theo namespace, tỷ lệ CPU
  requests, PVC chưa Bound và scrape target down.
- Dashboard Kubernetes có sẵn của chart giúp xem chi tiết thêm. Hai dashboard
  Ballot được lưu trong `monitoring/dashboards/*.json`; chỉnh file rồi commit/push
  để chia sẻ và dựng lại được, thay vì chỉ sửa UI.

Prometheus: http://localhost:9090. Kiểm tra **Targets** để kubelet,
kube-state-metrics và node-exporter có trạng thái UP. Thử các query:

```promql
up
kube_deployment_spec_replicas{namespace="ballot-staging"}
kube_deployment_status_replicas_available{namespace="ballot-staging"}
kube_deployment_status_replicas_updated{namespace="ballot-staging"}
ALERTS{team="ballot"}
```

Đợi khoảng 5 phút để biểu đồ `rate(...[5m])` có dữ liệu ổn định. Panel waiting
reason/alert/PVC lỗi/target down trống có thể là bình thường; luôn kiểm tra Targets
để phân biệt không có lỗi với mất nguồn metrics. Prometheus **Rules** phải có group
`ballot.workloads`; Grafana datasource dùng UID `prometheus`.

Nếu dashboard Ballot chưa hiện, kiểm tra ConfigMap có label `grafana_dashboard=1`
và log container sidecar của Grafana. Nếu chỉ CPU/RAM container trống, kiểm tra
target kubelet `/metrics/cadvisor` trước khi đổi query. Không tạo ServiceMonitor
cho các HTTP probe endpoint của app.

## 5. Alert và demo

| Alert | Điều kiện duy trì 2 phút |
| --- | --- |
| `BallotDeploymentUnavailable` | Available replicas ít hơn desired |
| `BallotRolloutStuck` | Updated replicas ít hơn desired |
| `BallotContainerRestarts` | Một container restart hơn 3 lần trong cửa sổ 5 phút |

Ngưỡng 2 phút phục vụ lab; rollout bình thường lâu hơn ngưỡng cũng có thể báo.
`Updated` bao gồm Pod mới chưa Ready: riêng rule rollout không bao quát mọi kiểu
lỗi rollout, nên xem đồng thời availability, waiting reason và trạng thái Argo CD.
Các alert mặc định của chart vẫn theo dõi thêm sức khỏe cluster và monitoring.

Trong Prometheus **Alerts**, alert chuyển `pending` → `firing` sau thời gian `for`.
Alertmanager tại http://localhost:9093 hiển thị alert đang firing. Receiver `null`
cố ý không gửi thông báo ra ngoài; Grafana Alerting không phải nơi tạo các rule
này vì rule do Prometheus Operator quản lý.

Thực hiện [demo rollback bằng Git revert](../docs/rollback-demo.md) để quan sát
`BallotRolloutStuck` trên staging có hai replicas. Rule tự resolve khi điều kiện
không còn đúng; `for: 2m` là thời gian trước khi firing, không phải thời gian chờ
resolve. Dữ liệu lịch sử vẫn còn trên biểu đồ sau khi alert đã hết.

## 6. Gỡ monitoring

Chỉ chạy khi muốn gỡ stack. Các lệnh xóa PVC monitoring và lịch sử metrics/silence;
không tác động PVC của Ballot. Dừng port-forward trước, rồi gỡ Application theo
kiểu orphan để có thể dọn tài nguyên mà giữ CRD dùng chung:

```bash
kubectl --context=kind-ballot -n argocd patch application monitoring \
  --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl --context=kind-ballot -n argocd delete application monitoring

# Không thêm --include-crds: giữ CRD cấp cluster.
helm template monitoring monitoring --namespace monitoring \
  --kube-version 1.37.0 > /tmp/ballot-monitoring-delete.yaml
kubectl --context=kind-ballot delete -f /tmp/ballot-monitoring-delete.yaml \
  --ignore-not-found=true
kubectl --context=kind-ballot delete namespace monitoring
```

Namespace deletion dọn cả PVC do Operator tạo và Secret `grafana-admin` tạo tay.
CRD còn lại có thể dùng khi cài lại; chỉ xóa CRD nếu đã chắc không còn stack nào
khác dùng, vì xóa CRD sẽ xóa mọi custom resource thuộc loại đó trên cluster.
Không gỡ monitoring chỉ bằng cách revert commit thêm chart: Application bootstrap
không tự quản lý chính nó. Muốn dựng lại, tạo Secret rồi apply Application sau
khi Git đã có chart.

Tham khảo: [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/kube-prometheus-stack-94.6.0/charts/kube-prometheus-stack),
[Argo CD Helm](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/),
[Server-side apply](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#server-side-apply),
[Startup probe](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/),
[Prometheus rule tests](https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/).
