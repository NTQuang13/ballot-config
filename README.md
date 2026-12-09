# Ballot config — Kustomize trên kind

Thư mục này là gốc của **config repo** riêng. `ballot-app` giữ source code,
Dockerfile và test; `ballot-config` giữ trạng thái Kubernetes mong muốn.

## 1. Hiểu cấu trúc trước khi deploy

```text
ballot-config/
├── base/
│   ├── kustomization.yaml
│   ├── vote.yaml
│   ├── worker.yaml
│   ├── result.yaml
│   ├── redis.yaml
│   └── db.yaml
└── overlays/
    ├── dev/
    │   ├── kustomization.yaml
    │   └── namespace.yaml
    └── staging/
        ├── kustomization.yaml
        └── namespace.yaml
```

`base/` mô tả Deployment, Service, PVC và cấu hình chung, không gắn namespace
cụ thể. Mỗi file thành phần có thể chứa nhiều manifest, ngăn bằng `---`.
Worker không cần Service vì không có thành phần khác gọi vào worker;
kubelet vẫn gọi HTTP probe trực tiếp tới Pod.

Overlay tham chiếu `../../base`, rồi tùy biến kết quả. Không cần chép Deployment
sang từng môi trường. `kustomization.yaml` là đầu vào của Kustomize;
Deployment, Service… mới là các đối tượng được gửi tới Kubernetes.

| Cấu hình                        | dev          | staging          |
| ------------------------------- | ------------ | ---------------- |
| Namespace                       | `ballot-dev` | `ballot-staging` |
| Replicas vote / worker / result | 1 / 1 / 1    | 2 / 2 / 2        |
| Replicas Redis / PostgreSQL     | 1 / 1        | 1 / 1            |
| Tag của ba app lúc bắt đầu      | `v1`         | `v1`             |
| Redis PVC / PostgreSQL PVC      | 1Gi / 2Gi    | 1Gi / 2Gi        |

Hai overlay bắt đầu cùng tag để dùng lại image đã kiểm tra. Có thể đổi tag từng
môi trường độc lập; tên Service, Secret, PVC giống nhau nhưng thuộc namespace khác
nên dữ liệu của hai môi trường tách biệt. Namespace không tự chặn traffic mạng
giữa các môi trường.

## 2. Đọc ba phần ghi đè

Ví dụ trong `overlays/staging/kustomization.yaml`:

```yaml
namespace: ballot-staging

resources:
  - ../../base
  - namespace.yaml

replicas:
  - name: vote
    count: 2

images:
  - name: ballot-vote
    newTag: v1
```

- `namespace` đặt namespace cho các resource có phạm vi namespace. Nó **không tự
  tạo Namespace**, nên overlay còn tham chiếu `namespace.yaml`.
- `replicas.name` khớp với `metadata.name` của Deployment. `count` ghi đè
  `spec.replicas` trong base; các Deployment không được liệt kê giữ nguyên.
- `images.name` khớp tên image trong base, ở đây là `ballot-vote`, không phải tên
  container `vote`. `newTag` thay tag. Khi chuyển sang ECR, có thể bổ sung
  `newName` bằng URI repository ECR.

Các trường có sẵn này đủ cho bài học. Khi cần đổi cấu trúc như resources hoặc
probe theo môi trường, dùng `patches` thay vì nhân bản manifest.

`base/kustomization.yaml` dùng `configMapGenerator` để tạo `ballot-config` từ
các biến không nhạy cảm. Kustomize thêm hash vào tên ConfigMap và cập nhật các
tham chiếu trong Deployment. Sửa cấu hình rồi apply overlay sẽ đổi Pod template
và kích hoạt rollout. Kustomize không tự xóa ConfigMap hash cũ khi dùng
`kubectl apply -k`; có thể xem và dọn sau khi các Pod cũ đã ngừng sử dụng.

## 3. Chuẩn bị cluster và image

Yêu cầu Docker, kind và kubectl có tích hợp Kustomize. Các lệnh dưới dùng Bash.
Nếu clone hai repo từ GitHub, đặt chúng cạnh nhau dưới cùng một thư mục workspace.
Chạy từ thư mục workspace chứa cả `ballot-app/` và `ballot-config/`:

```bash
kind create cluster --name ballot --wait 120s
kubectl config use-context kind-ballot
kubectl get nodes
kubectl get storageclass

docker build --target final -t ballot-vote:v1 ./ballot-app/vote
docker build --target final -t ballot-worker:v1 ./ballot-app/worker
docker build --target final -t ballot-result:v1 ./ballot-app/result

kind load docker-image ballot-vote:v1 ballot-worker:v1 ballot-result:v1 --name ballot

cd ballot-config
```

Nếu đã có cluster kind `ballot`, bỏ qua lệnh tạo cluster. Image đã build trên máy
có thể dùng lại, nhưng phải load vào cluster kind mới; image trong Minikube không
tự chuyển sang kind.
Manifest dùng `IfNotPresent` để lấy image đã load. Mỗi phiên bản mới nên dùng tag
mới, tránh ghi đè image `v1` đã nằm trong cache.

PVC dùng StorageClass mặc định của cluster, không gắn tên class trong manifest.
kind mặc định cài class `standard` dùng local-path provisioner; kiểm tra class có
đánh dấu `(default)` bằng `kubectl --context=kind-ballot get storageclass`. Class
này dùng `WaitForFirstConsumer`, nên PVC có thể chờ tới khi Pod được lên lịch.
Không cần bật addon storage như Minikube. Khi chuyển EKS, cần cấu hình storage/EBS
CSI phù hợp trước khi deploy.

Cluster kind mặc định có một node, đủ để học hai overlay và dùng port-forward.
Chưa cần file cấu hình kind hoặc `extraPortMappings`.

## 4. Render để xem kết quả

Các lệnh tiếp theo chạy trong `ballot-config/`:

```bash
kubectl kustomize base
kubectl kustomize overlays/dev
kubectl kustomize overlays/staging
```

Đây là bước render local, chưa thay đổi cluster. Quan sát `metadata.namespace`,
`spec.replicas`, `image` và tên ConfigMap được thêm hash. Mỗi overlay render ra
13 đối tượng: 1 Namespace, 1 ConfigMap, 5 Deployment, 4 Service và 2 PVC.

## 5. Tạo Secret rồi deploy dev

Secret `ballot-db` được tạo thủ công riêng cho từng namespace, không có mật khẩu
trong repo. App không tự đọc file `.env` của Compose.

```bash
kubectl --context=kind-ballot apply -f overlays/dev/namespace.yaml

read -r -s -p 'Mật khẩu PostgreSQL cho dev: ' BALLOT_DB_PASSWORD
printf '\n'
kubectl --context=kind-ballot -n ballot-dev create secret generic ballot-db \
  --from-literal=password="$BALLOT_DB_PASSWORD"
unset BALLOT_DB_PASSWORD

kubectl --context=kind-ballot apply -k overlays/dev
kubectl --context=kind-ballot -n ballot-dev get pods,services,pvc

for app in db redis worker vote result; do
  kubectl --context=kind-ballot -n ballot-dev rollout status "deployment/$app" --timeout=180s
done
```

Bước tạo Secret chỉ chạy lần đầu cho namespace đó; khi apply lại manifest, giữ
Secret hiện có. Key `password` được ánh xạ thành `POSTGRES_PASSWORD` cho PostgreSQL
và `PGPASSWORD` cho worker/result.

PostgreSQL chỉ dùng biến khởi tạo khi thư mục dữ liệu còn trống. Đổi Secret không
tự đổi mật khẩu tài khoản trong DB đã có; cần đổi tài khoản trong PostgreSQL và
khởi động lại các app dùng Secret tương ứng.

Mở hai terminal riêng để truy cập:

```bash
kubectl --context=kind-ballot -n ballot-dev port-forward service/vote 8080:8080
```

```bash
kubectl --context=kind-ballot -n ballot-dev port-forward service/result 8081:8080
```

Mở http://localhost:8080 và http://localhost:8081. Nếu cổng bị bài Compose hoặc
port-forward cũ chiếm, đổi cổng bên trái thành `18080` / `18081`.

## 6. Deploy staging và thực hành ghi đè

```bash
kubectl --context=kind-ballot apply -f overlays/staging/namespace.yaml

read -r -s -p 'Mật khẩu PostgreSQL cho staging: ' BALLOT_DB_PASSWORD
printf '\n'
kubectl --context=kind-ballot -n ballot-staging create secret generic ballot-db \
  --from-literal=password="$BALLOT_DB_PASSWORD"
unset BALLOT_DB_PASSWORD

kubectl --context=kind-ballot apply -k overlays/staging

for app in db redis worker vote result; do
  kubectl --context=kind-ballot -n ballot-staging rollout status "deployment/$app" --timeout=180s
done

kubectl --context=kind-ballot -n ballot-dev get deployments
kubectl --context=kind-ballot -n ballot-staging get deployments
```

Dev có 5 Pod mong muốn, staging có 8. Nếu máy thiếu tài nguyên khi chạy cả hai,
chạy từng môi trường và kiểm tra tài nguyên máy/Docker; kind không dùng các cờ
`--cpus` / `--memory` của Minikube. Xem sự kiện bằng
`kubectl --context=kind-ballot -n ballot-staging describe pod <tên-pod>`.

Bài tập:

1. Đổi `count` của vote trong overlay dev từ 1 thành 2. Render rồi apply dev;
   kiểm tra staging vẫn giữ nguyên cấu hình.
2. Sau khi sửa app, build và load image `ballot-vote:v2` như bước 3. Đổi riêng
   `newTag` của `ballot-vote` trong dev thành `v2`, rồi render/apply dev.
   Staging vẫn dùng `v1` cho tới khi bạn sửa overlay staging.
3. Đổi `OPTION_A` / `OPTION_B` trong base, render/apply và quan sát ConfigMap hash
   cùng Pod mới. Cấu hình nhãn của vote/result phải khớp nhau.
4. Khôi phục các file vừa sửa về cấu hình trước rồi apply lại để tập rollback
   khai báo. Khi đã dùng Git, dùng `git revert <commit>` rồi apply overlay;
   sau này ArgoCD sẽ thực hiện bước đồng bộ này.

## 7. Phạm vi và dữ liệu

Các manifest này phục vụ bài Kustomize local: probes, resource requests/limits,
ConfigMap, Secret references và PVC đã có. Redis bật AOF `appendfsync always`.
Redis/PostgreSQL dùng Deployment một replica với chiến lược `Recreate` để tránh
hai phiên bản cùng mount và ghi dữ liệu lúc cập nhật. Giữ chúng ở một replica;
đây chưa phải cấu hình DB/Redis có HA. Cập nhật chúng có thời gian gián đoạn.

PVC giữ dữ liệu khi Pod được tạo lại; không thay thế backup. Dữ liệu trong
namespace `ballot` của bài trước hoặc trong cluster Minikube không tự chuyển sang
cluster kind và hai namespace mới. Tạo lại Secret `ballot-db` theo bước 5/6; nếu
cần giữ dữ liệu cũ, phải backup và restore riêng.
Xóa namespace hoặc `kubectl delete -k` sẽ xóa cả PVC được quản lý ở đó và có thể
làm mất volume tùy reclaim policy. Dữ liệu local-path nằm trong node container:
xóa cluster bằng `kind delete cluster --name ballot` cũng xóa dữ liệu local này.
kind không có lệnh `stop` / `start` tương đương Minikube; giữ cluster để học tiếp,
chỉ xóa khi muốn tạo lại lab.

## 8. Xóa môi trường và dọn cluster

Dừng các lệnh `port-forward` bằng `Ctrl+C` ở terminal đang chạy chúng. Các lệnh
xóa overlay bên dưới chạy trong thư mục `ballot-config/`.

### Xóa một môi trường

Xóa dev:

```bash
kubectl --context=kind-ballot delete -k overlays/dev --ignore-not-found=true
```

Hoặc xóa staging:

```bash
kubectl --context=kind-ballot delete -k overlays/staging --ignore-not-found=true
```

**Mỗi overlay có cả Namespace**, nên lệnh tương ứng xóa toàn bộ namespace đó,
bao gồm Deployment, Service, ConfigMap, PVC và Secret `ballot-db` tạo thủ công.
Các ConfigMap hash cũ trong namespace cũng bị xóa. Với StorageClass `standard`
mặc định của kind có reclaim policy `Delete`, dữ liệu Redis/PostgreSQL trong
các PVC cũng bị xóa. Backup trước nếu cần giữ dữ liệu.

Xóa dev không xóa staging và ngược lại. Cluster kind và image đã load vẫn còn.
Kiểm tra namespace còn lại:

```bash
kubectl --context=kind-ballot get namespaces
```

Để deploy lại môi trường đã xóa, tạo lại namespace và Secret rồi apply overlay
theo bước 5 hoặc 6.

### Xóa toàn bộ cluster kind

Khi muốn dọn toàn bộ lab, chạy từ bất kỳ thư mục nào:

```bash
kind delete cluster --name ballot
kind get clusters
```

Lệnh này xóa cluster `ballot`, cả hai môi trường, image đã load trong node và dữ
liệu local-path bên trong node container. Không cần xóa từng overlay trước.
Source code, manifest và image đã build trong Docker trên máy vẫn còn.
Muốn học lại từ đầu, tạo cluster và load image theo bước 3, rồi tạo Secret và
deploy theo bước 5/6.

Tài liệu tham khảo: [Kubernetes — Kustomize](https://kubernetes.io/docs/tasks/manage-kubernetes-objects/kustomization/),
[kind — Quick Start](https://kind.sigs.k8s.io/docs/user/quick-start/).
