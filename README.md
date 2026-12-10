# Ballot config — GitOps trên kind và AWS EKS

Thư mục này là gốc của **config repo** riêng. `ballot-app` giữ source code,
Dockerfile và test; `ballot-config` giữ trạng thái Kubernetes mong muốn.
Hai Application app theo dõi nhánh `main`, tự đồng bộ dev và staging;
Application `monitoring` bổ sung Prometheus/Grafana ở bước 10.
Các bước 3–6 dùng để học triển khai thủ công; bước 8 chuyển sang GitOps.
Bước 9 mô tả CI với GHCR, promote staging và rollback image.
Bước 10 thêm monitoring; bước 11 là kịch bản demo rollback có quan sát bằng Grafana.
Bước 13 triển khai cùng ứng dụng lên EKS/ECR tại Sydney bằng Terraform.
Bước 14 giải thích Gateway API và HPA đã được tích hợp trong cả bốn overlay.

## Mục lục

- [1. Hiểu cấu trúc trước khi deploy](#1-hiểu-cấu-trúc-trước-khi-deploy)
- [2. Đọc ba phần ghi đè](#2-đọc-ba-phần-ghi-đè)
- [3. Chuẩn bị cluster và image](#3-chuẩn-bị-cluster-và-image)
- [4. Render để xem kết quả](#4-render-để-xem-kết-quả)
- [5. Tạo Secret rồi deploy dev](#5-tạo-secret-rồi-deploy-dev)
- [6. Deploy staging và thực hành ghi đè](#6-deploy-staging-và-thực-hành-ghi-đè)
- [7. Phạm vi và dữ liệu](#7-phạm-vi-và-dữ-liệu)
- [8. Cài Argo CD và kết nối config repo](#8-cài-argo-cd-và-kết-nối-config-repo)
- [9. CI với GHCR, promote staging và rollback image](#9-ci-với-ghcr-promote-staging-và-rollback-image)
- [10. Monitoring với Prometheus và Grafana](#10-monitoring-với-prometheus-và-grafana)
- [11. Demo rollback qua Git revert](#11-demo-rollback-qua-git-revert)
- [12. Xóa môi trường và dọn cluster](#12-xóa-môi-trường-và-dọn-cluster)
- [13. AWS: Terraform, EKS và ECR](#13-aws-terraform-eks-và-ecr)
- [14. Gateway API và HPA](#14-gateway-api-và-hpa)

## 1. Hiểu cấu trúc trước khi deploy

```text
ballot-config/
├── argocd/
│   ├── ballot-dev.yaml
│   ├── ballot-staging.yaml
│   └── monitoring.yaml
├── base/
│   ├── kustomization.yaml
│   ├── vote.yaml
│   ├── worker.yaml
│   ├── result.yaml
│   ├── redis.yaml
│   └── db.yaml
├── overlays/
│   ├── dev/
│   │   ├── kustomization.yaml
│   │   └── namespace.yaml
│   └── staging/
│       ├── kustomization.yaml
│       └── namespace.yaml
├── components/              # Gateway/HTTPRoute và HPA dùng chung
├── platform/                # GatewayClass/EnvoyProxy; thêm gp3 cho AWS
├── bootstrap/               # Helm values cho controller
├── monitoring/              # Helm wrapper: kube-prometheus-stack + dashboard/rule
│   ├── Chart.yaml
│   ├── Chart.lock
│   ├── values.yaml
│   ├── templates/
│   ├── dashboards/
│   ├── rules/
│   └── tests/
├── docs/
│   └── rollback-demo.md
├── terraform/               # Toàn bộ mã tạo hạ tầng AWS (bước 13)
│   ├── bootstrap/           # S3 backend và tests
│   └── eks/                 # VPC, EKS, ECR, IAM, add-ons và tests
└── README.md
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
| Replicas khởi tạo vote / worker / result | 1 / 1 / 1 | 2 / 2 / 2 |
| HPA vote / result | 1–3 replicas, CPU 70% | 2–4 replicas, CPU 70% |
| Replicas Redis / PostgreSQL     | 1 / 1        | 1 / 1            |
| Image của ba app                | GHCR, do CI cập nhật | `v1` local hoặc GHCR khi promote |
| Redis PVC / PostgreSQL PVC      | 1Gi / 2Gi    | 1Gi / 2Gi        |

Ban đầu hai overlay dùng image local tag `v1`. Sau bước CI, dev dùng GHCR;
staging chỉ đổi khi bạn promote và có thể quay lại `v1` khi revert lần promote đầu.
Có thể đổi tag từng môi trường độc lập; tên Service, Secret, PVC giống nhau nhưng thuộc namespace khác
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
  container `vote`. `newTag` thay tag; `newName` thay tên đầy đủ của image,
  ví dụ `ghcr.io/ntquang13/ballot-vote`. Khi chuyển sang ECR, đổi `newName`
  thành URI repository ECR.

Các trường có sẵn này đủ cho bài học. Khi cần đổi cấu trúc như resources hoặc
probe theo môi trường, dùng `patches` thay vì nhân bản manifest.

`base/kustomization.yaml` dùng `configMapGenerator` để tạo `ballot-config` từ
các biến không nhạy cảm. Kustomize thêm hash vào tên ConfigMap và cập nhật các
tham chiếu trong Deployment. Sửa cấu hình rồi apply overlay sẽ đổi Pod template
và kích hoạt rollout. Kustomize không tự xóa ConfigMap hash cũ khi dùng
`kubectl apply -k`; có thể xem và dọn sau khi các Pod cũ đã ngừng sử dụng.

## 3. Chuẩn bị cluster và image

Yêu cầu Docker, kind, Helm và kubectl có tích hợp Kustomize. Các lệnh dưới dùng Bash.
Nếu clone hai repo từ GitHub, đặt chúng cạnh nhau dưới cùng một thư mục workspace.
Chạy từ thư mục workspace chứa cả `ballot-app/` và `ballot-config/`:

Các lệnh build/load dưới đây dành cho overlay dùng image local `ballot-*:v1`.
Nếu overlay đã trỏ tới GHCR, bỏ qua build/load: kind pull image public trực tiếp
từ registry. Xem `images` trong overlay và kiểm tra bằng `kubectl kustomize`.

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

**Trước khi apply overlay ở bước 5/6**, cài Envoy Gateway, Metrics Server và
GatewayClass theo [14.1](#141-chuẩn-bị-controller). Overlay hiện có Gateway API
custom resources; thiếu CRD sẽ gây lỗi `no matches for kind Gateway`/`HTTPRoute`.

## 4. Render để xem kết quả

Các lệnh tiếp theo chạy trong `ballot-config/`:

```bash
kubectl kustomize base
kubectl kustomize overlays/dev
kubectl kustomize overlays/staging
```

Đây là bước render local, chưa thay đổi cluster. Quan sát `metadata.namespace`,
`spec.replicas`, `image` và tên ConfigMap được thêm hash. Mỗi overlay render ra
18 đối tượng: 1 Namespace, 1 ConfigMap, 5 Deployment, 4 Service, 2 PVC,
1 Gateway, 2 HTTPRoute và 2 HPA. `base/` vẫn giữ 12 đối tượng app; hai component
được thêm ở overlay. Các trường `replicas` là giá trị khởi tạo; sau khi chạy, HPA
quản lý số replica của vote/result trong khoảng min/max của môi trường.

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

Ở mức tối thiểu, app dev có 5 Pod, staging có 8; HPA có thể tăng vote/result.
Controller và Envoy proxy dùng thêm tài nguyên. Nếu máy thiếu tài nguyên khi chạy cả hai,
chạy từng môi trường và kiểm tra tài nguyên máy/Docker; kind không dùng các cờ
`--cpus` / `--memory` của Minikube. Xem sự kiện bằng
`kubectl --context=kind-ballot -n ballot-staging describe pod <tên-pod>`.

Bài tập:

1. Đổi `count` của worker trong overlay dev từ 1 thành 2. Render rồi apply dev;
   kiểm tra staging vẫn giữ nguyên cấu hình.
2. Sau khi sửa app, build và load image `ballot-vote:v2` như bước 3. Đổi riêng
   `newTag` của `ballot-vote` trong dev thành `v2`, rồi render/apply dev.
   Staging vẫn dùng `v1` cho tới khi bạn sửa overlay staging.
3. Đổi `OPTION_A` / `OPTION_B` trong base, render/apply và quan sát ConfigMap hash
   cùng Pod mới. Cấu hình nhãn của vote/result phải khớp nhau.
4. Khôi phục các file vừa sửa về cấu hình trước rồi apply lại để tập rollback
   khai báo. Khi đã dùng Git, dùng `git revert <commit>` rồi apply overlay;
   khi chuyển sang Argo CD ở bước 8, chỉ cần revert rồi push để tự đồng bộ.

Các bài tập render/apply phía trên dành cho giai đoạn triển khai thủ công.
Sau khi Argo CD quản lý môi trường, sửa file, render kiểm tra rồi commit/push;
không apply overlay hoặc scale Deployment thủ công. Argo CD giữ cấu hình trong Git;
riêng replicas của vote/result được giao cho HPA (xem bước 14). Thay đổi `base/` ảnh hưởng cả hai môi trường.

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

## 8. Cài Argo CD và kết nối config repo

Luồng triển khai: sửa config repo → commit/push GitHub → Argo CD render overlay
→ đồng bộ cluster kind. Argo CD đọc commit trên GitHub, không đọc file đang sửa
trên máy. Repo hiện tại là `https://github.com/NTQuang13/ballot-config.git`,
nhánh `main`; nếu fork repo, sửa `spec.source.repoURL` trong cả hai Application.

### Cài và đăng nhập

Chạy một lần trên cluster kind đã chuẩn bị ở bước 3:

```bash
kubectl --context=kind-ballot create namespace argocd
kubectl --context=kind-ballot -n argocd apply --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

kubectl --context=kind-ballot -n argocd rollout status deployment \
  -l app.kubernetes.io/part-of=argocd --timeout=300s
kubectl --context=kind-ballot -n argocd rollout status \
  statefulset/argocd-application-controller --timeout=300s
kubectl --context=kind-ballot -n argocd get pods
```

Manifest cài đặt dùng nhánh `stable` cho bài lab; nên ghim phiên bản khi cần
dựng lại cùng một bản Argo CD. `--server-side` tránh giới hạn annotation của CRD;
`--force-conflicts` có thể ghi đè trường đã tùy chỉnh nếu dùng lại khi nâng cấp.

Giữ lệnh sau chạy ở terminal riêng:

```bash
kubectl --context=kind-ballot -n argocd port-forward service/argocd-server 8443:443
```

Mở https://localhost:8443, chấp nhận chứng chỉ tự ký của lab. Lấy mật khẩu ban
đầu ở terminal khác, đăng nhập bằng tài khoản `admin`, rồi đổi mật khẩu trong
phần thông tin tài khoản:

```bash
kubectl --context=kind-ballot -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 --decode
printf '\n'
```

Sau khi đổi mật khẩu thành công, xóa Secret chứa mật khẩu ban đầu:

```bash
kubectl --context=kind-ballot -n argocd delete secret argocd-initial-admin-secret
```

### Kết nối repo và tạo Application

Trong UI, vào **Settings → Repositories → Connect Repo**, chọn Git qua HTTPS
và nhập URL repo phía trên. Repo public không cần credentials; repo private dùng
GitHub username và Personal Access Token có quyền đọc repo trong trường Password.
Không lưu token hoặc credentials của repo vào manifest. Kiểm tra kết nối thành công.

Trước khi đồng bộ, cài controller/platform theo bước 14.1, rồi bảo đảm image local đúng tên/tag đã load vào kind, hoặc image
GHCR trong overlay đã publish và cluster có thể pull. Secret `ballot-db`
phải có trong từng namespace theo bước 5/6. Nếu bắt đầu trực tiếp bằng Argo CD,
chỉ chạy phần tạo Namespace/Secret trong các bước đó, bỏ qua `apply -k`.
Nếu app đã deploy thủ công, giữ tài nguyên hiện có để Argo CD tiếp quản.

Chạy từ `ballot-config/` sau khi push các manifest lên nhánh `main`
và hoàn tất controller/platform ở bước 14.1:

```bash
kubectl --context=kind-ballot apply -f argocd/envoy-gateway.yaml
kubectl --context=kind-ballot apply -f argocd/metrics-server.yaml
kubectl --context=kind-ballot apply -f argocd/platform.yaml
kubectl --context=kind-ballot apply -f argocd/ballot-dev.yaml
kubectl --context=kind-ballot apply -f argocd/ballot-staging.yaml

kubectl --context=kind-ballot -n argocd get applications
kubectl --context=kind-ballot -n ballot-dev get deployments,pods,services,pvc
kubectl --context=kind-ballot -n ballot-staging get deployments,pods,services,pvc
```

Có thể chỉ tạo Application dev trước nếu máy thiếu tài nguyên. Trong UI, kiểm tra
Application đạt **Synced** và **Healthy**. Dùng port-forward ở bước 5 để mở app.

| Application      | Đường dẫn trong repo | Namespace đích   |
| ---------------- | -------------------- | ---------------- |
| `ballot-dev`     | `overlays/dev`       | `ballot-dev`     |
| `ballot-staging` | `overlays/staging`   | `ballot-staging` |

Cả hai Application thuộc namespace `argocd`; địa chỉ đích
`https://kubernetes.default.svc` là cluster đang chạy Argo CD, nên không cần
đăng ký thêm cluster. Argo CD tự nhận diện Kustomize từ `kustomization.yaml`.
Overlay đã có Namespace nên không cần `CreateNamespace=true`.

`argocd/` nằm ngoài các overlay và được apply thủ công để thiết lập việc theo dõi
Git. Các Application hiện chưa tự quản lý manifest của chính mình: khi sửa file
trong `argocd/`, commit/push rồi apply lại file Application tương ứng. Thay đổi
trong `base/` hoặc `overlays/` được đồng bộ tự động.

### Hiểu chính sách đồng bộ

- `automated.enabled: true`: tự đồng bộ thay đổi trên nhánh `main`.
- `selfHeal: true`: sửa các thay đổi trực tiếp trên cluster cho khớp Git.
- `prune: true`: xóa tài nguyên Argo CD quản lý khi tài nguyên bị bỏ khỏi Git.
- `PruneLast=true`: prune sau khi các tài nguyên ở những bước sync trước đã healthy.

`prune` có thể xóa Namespace/PVC nếu chúng bị bỏ khỏi overlay; kiểm tra diff
trước khi push. Secret `ballot-db` tạo thủ công không được Argo CD quản lý,
nhưng vẫn bị xóa nếu namespace chứa nó bị xóa. ConfigMap hash cũ do Argo CD
quản lý được prune; ConfigMap cũ còn sót từ giai đoạn apply thủ công có thể cần
dọn riêng sau khi không còn Pod sử dụng.

### Thay đổi, rollback và chẩn đoán

Sửa replicas của worker trong dev từ 1 thành 2, rồi chạy (vote/result do HPA quản lý):

```bash
kubectl kustomize overlays/dev
git add overlays/dev/kustomization.yaml
git commit -m "scale dev worker to 2 replicas"
git push origin main
```

Bấm **Refresh** trong UI để yêu cầu kiểm tra Git sớm hơn; quan sát Deployment
worker tăng lên hai replicas. Để rollback, dùng `git revert <mã-commit>` rồi
`git push origin main`; Argo CD đồng bộ trạng thái đã khôi phục.
Khi dùng image local, build/load tag mới vào kind trước khi push thay đổi `newTag`.
Khi dùng GHCR, publish image trước khi cập nhật Git theo bước 9.

| Hiện tượng                   | Kiểm tra                                          |
| ---------------------------- | ------------------------------------------------- |
| `ComparisonError`            | URL repo, credentials, nhánh và đường dẫn overlay |
| `ImagePullBackOff`           | Image local đã load, hoặc image GHCR tồn tại và có quyền pull |
| `CreateContainerConfigError` | Secret `ballot-db` và key `password`              |
| Pod `Pending`                | Tài nguyên node, PVC và StorageClass              |

## 9. CI với GHCR, promote staging và rollback image

Workflow nằm trong [ballot-app](https://github.com/NTQuang13/ballot-app), không nằm
trong config repo: test → build/push ba image → commit vào `overlays/dev` → Argo CD
đồng bộ. Cấu hình `CONFIG_REPO_TOKEN` và quyền GHCR theo README của app repo.
Workflow chỉ cập nhật dev; cả hai Application vẫn theo dõi `main`, nhưng staging
chỉ đổi image khi có commit sửa overlay staging.

Ví dụ một mục image sau khi CI chạy:

```yaml
images:
  - name: ballot-vote
    newName: ghcr.io/ntquang13/ballot-vote
    newTag: sha-<commit-sha>-<run-id>-<attempt-tao-tag>
```

Đây là minh họa định dạng; không dùng placeholder làm tag triển khai.
Cả ba app dùng tag do workflow tạo sau khi test thành công. Tag được truyền qua
job output để lần chạy lại riêng job thất bại không trỏ sang tag chưa publish.
GHCR package mới mặc định private; chuyển cả ba thành Public để kind pull không
cần credentials, hoặc cấu hình `imagePullSecrets` nếu giữ private.
Argo CD đọc Git và Kubernetes pull image; credentials Git của Argo CD không cấp
quyền pull image từ registry.

### Promote phiên bản đã kiểm tra lên staging

Chạy từ config repo, cập nhật bản local sau khi bot đã push:

```bash
git pull --ff-only origin main
```

Sau khi kiểm tra dev, chép ba mục trong `images` của `overlays/dev/kustomization.yaml`
sang `overlays/staging/kustomization.yaml`, gồm cả `name`, `newName`, `newTag`.
Giữ namespace và replicas của staging. Review image trước khi push:

```bash
kubectl kustomize overlays/staging > /dev/null
git diff -- overlays/staging/kustomization.yaml
git add overlays/staging/kustomization.yaml
git commit -m "chore(staging): promote tested ballot images"
git push origin main

kubectl --context=kind-ballot -n argocd get applications
kubectl --context=kind-ballot -n ballot-staging get deployments,pods
```

Chờ Argo CD đồng bộ commit mới và ba Deployment hoàn tất rollout trước khi thử app.
Promote dùng lại image đã kiểm tra; không build lại cho staging.

### Rollback qua Git

```bash
git pull --ff-only origin main
git log --oneline -10
# Thay abc1234 bằng mã commit cập nhật image cần rollback.
image_commit=abc1234
git show "$image_commit"
git revert "$image_commit"
git push origin main
```

Chọn commit promote để rollback staging; chọn commit `chore(dev): update ballot images...`
để rollback dev. Revert môi trường này không đổi image của môi trường kia.
Commit sửa README hoặc Application không phải commit cập nhật image.

Giữ image cũ trên GHCR để cluster còn pull khi rollback. Revert lần chuyển đầu
từ local sang GHCR có thể đưa overlay về `ballot-*:v1`; các image local này phải
còn trong node kind hoặc được build/load lại theo bước 3. Rollback image không
khôi phục dữ liệu DB/PVC. Lần CI mới cập nhật dev sẽ triển khai phiên bản mới tiếp.

## 10. Monitoring với Prometheus và Grafana

Chạy các lệnh từ **gốc `ballot-config/`**, dùng Bash. Cần Helm 3 hoặc 4, kubectl,
cluster `kind-ballot`, Argo CD và hai môi trường đã hoạt động theo các bước trước.

### 10.1. Hiểu các thành phần

`monitoring/` là Helm chart nhỏ bọc dependency **kube-prometheus-stack 94.6.0**.
`Chart.yaml` ghim phiên bản; `Chart.lock` khóa dependency để dựng lại.
Argo CD tải dependency, render Helm rồi đồng bộ tài nguyên vào namespace
`monitoring`. Helm dùng làm công cụ render, nên không có Helm release để chạy
`helm upgrade`/`helm uninstall`; thay đổi cấu hình qua Git và Argo CD.

| Thành phần          | Nhiệm vụ                                                             |
| ------------------- | -------------------------------------------------------------------- |
| Prometheus Operator | Quản lý Prometheus, Alertmanager và cấu hình scrape/rule qua CRD     |
| Prometheus          | Scrape metrics mỗi 30 giây, đánh giá rule mỗi 30 giây                |
| kube-state-metrics  | Replicas, Pod status, restart, PVC và trạng thái resource Kubernetes |
| kubelet/cAdvisor    | CPU và RAM của container                                             |
| node-exporter       | CPU và RAM của node                                                  |
| Grafana             | Dashboard provision từ ConfigMap, datasource UID `prometheus`        |
| Alertmanager        | Hiển thị và nhóm alert; chưa gửi email/Slack                         |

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

### 10.2. Render và kiểm tra trước khi push

Chạy từ thư mục `ballot-config`. Đăng ký Helm repository trước khi tải dependency
(cần làm lại nếu đã xóa cấu hình Helm trên máy):

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update prometheus-community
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

### 10.3. Push config rồi bootstrap Application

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

Nếu `Pending`, xem `describe pod` và events để phân biệt thiếu tài nguyên với PVC
chưa provision. Máy cần đủ RAM cho cả Ballot, Argo CD và monitoring; tăng tài
nguyên Docker khi thiếu, không giảm requests một cách tùy ý để ép scheduling.

### 10.4. Mở UI và kiểm tra dữ liệu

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

### 10.5. Alert và demo

| Alert                         | Điều kiện duy trì 2 phút                            |
| ----------------------------- | --------------------------------------------------- |
| `BallotDeploymentUnavailable` | Available replicas ít hơn desired                   |
| `BallotRolloutStuck`          | Updated replicas ít hơn desired                     |
| `BallotContainerRestarts`     | Một container restart hơn 3 lần trong cửa sổ 5 phút |

Ngưỡng 2 phút phục vụ lab; rollout bình thường lâu hơn ngưỡng cũng có thể báo.
`Updated` bao gồm Pod mới chưa Ready: riêng rule rollout không bao quát mọi kiểu
lỗi rollout, nên xem đồng thời availability, waiting reason và trạng thái Argo CD.
Các alert mặc định của chart vẫn theo dõi thêm sức khỏe cluster và monitoring.

Trong Prometheus **Alerts**, alert chuyển `pending` → `firing` sau thời gian `for`.
Alertmanager tại http://localhost:9093 hiển thị alert đang firing. Receiver `null`
cố ý không gửi thông báo ra ngoài; Grafana Alerting không phải nơi tạo các rule
này vì rule do Prometheus Operator quản lý.

Thực hiện [demo rollback bằng Git revert](docs/rollback-demo.md) để quan sát
`BallotRolloutStuck` trên staging có hai replicas. Rule tự resolve khi điều kiện
không còn đúng; `for: 2m` là thời gian trước khi firing, không phải thời gian chờ
resolve. Dữ liệu lịch sử vẫn còn trên biểu đồ sau khi alert đã hết.

## 11. Demo rollback qua Git revert

Làm theo [kịch bản demo](docs/rollback-demo.md): kiểm tra baseline staging → commit
image tag không tồn tại → quan sát Pod lỗi và alert → revert đúng commit → push
để Argo CD khôi phục cấu hình. Kịch bản chỉ sửa image vote của staging và giữ
nguyên dữ liệu; thực hiện sau khi cả app và monitoring đã hoạt động.

## 12. Xóa môi trường và dọn cluster

Dừng các lệnh `port-forward` bằng `Ctrl+C` ở terminal đang chạy chúng. Các lệnh
xóa overlay bên dưới chạy trong thư mục `ballot-config/`.
Để gỡ riêng Prometheus/Grafana, xem phần [gỡ monitoring](#gỡ-monitoring) bên dưới.

### Gỡ monitoring

Chỉ chạy khi muốn gỡ stack. Các lệnh xóa PVC monitoring và lịch sử metrics/silence;
không tác động PVC của Ballot. Dừng port-forward trước, rồi gỡ Application theo
kiểu orphan để có thể dọn tài nguyên mà giữ CRD dùng chung:

```bash
kubectl --context=kind-ballot -n argocd patch application monitoring \
  --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl --context=kind-ballot -n argocd delete application monitoring

# Giữ Operator chạy cho tới khi hai custom resource được xóa xong.
kubectl --context=kind-ballot -n monitoring delete prometheus,alertmanager \
  --all --ignore-not-found=true --timeout=180s

# Không thêm --include-crds: giữ CRD cấp cluster.
helm template monitoring monitoring --namespace monitoring \
  --kube-version 1.37.0 > /tmp/ballot-monitoring-delete.yaml
kubectl --context=kind-ballot delete -f /tmp/ballot-monitoring-delete.yaml \
  --ignore-not-found=true --wait=false
kubectl --context=kind-ballot delete namespace monitoring --timeout=180s
```

Nếu báo timeout, `deleted` chỉ xác nhận API đã nhận yêu cầu xóa. Kiểm tra nguyên
nhân trước khi tiếp tục:

```bash
kubectl --context=kind-ballot get namespace monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{": "}{.message}{"\n"}{end}'
kubectl --context=kind-ballot -n monitoring get pods,pvc
kubectl --context=kind-ballot get apiservice v1beta1.metrics.k8s.io
kubectl --context=kind-ballot -n kube-system get pods \
  -l app.kubernetes.io/name=metrics-server
```

`NamespaceDeletionDiscoveryFailure` nhắc tới `metrics.k8s.io` nghĩa là namespace
controller chưa truy vấn được Metrics API; cần khôi phục Metrics Server nếu còn
giữ cluster. Không xóa finalizer namespace/PVC để bỏ qua bước dọn tài nguyên.
Nếu muốn bỏ toàn bộ local lab, dùng [xóa cluster kind](#xóa-toàn-bộ-cluster-kind)
trực tiếp; không cần chờ từng namespace và không ảnh hưởng EKS.

Namespace deletion dọn cả PVC do Operator tạo và Secret `grafana-admin` tạo tay.
CRD còn lại có thể dùng khi cài lại; chỉ xóa CRD nếu đã chắc không còn stack nào
khác dùng, vì xóa CRD sẽ xóa mọi custom resource thuộc loại đó trên cluster.
Không gỡ monitoring chỉ bằng cách revert commit thêm chart: Application bootstrap
không tự quản lý chính nó. Muốn dựng lại, tạo Secret rồi apply Application sau
khi Git đã có chart.

### Dừng Argo CD quản lý trước khi xóa môi trường

Nếu môi trường đã có Application, vào UI và xóa Application tương ứng bằng
**Non-Cascading / Orphan** để giữ tài nguyên cho bước xóa overlay bên dưới.
Nếu bỏ qua bước này, `selfHeal` có thể tạo lại tài nguyên vừa xóa.

Cũng có thể thực hiện bằng kubectl, ví dụ với dev:

```bash
kubectl --context=kind-ballot -n argocd patch application ballot-dev \
  --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl --context=kind-ballot -n argocd delete application ballot-dev
```

Với staging, thay `ballot-dev` bằng `ballot-staging`. Chỉ chạy các lệnh này khi
Application tồn tại. Xóa finalizer ở đây chủ động chọn giữ tài nguyên khi xóa
Application. Manifest hiện không khai báo finalizer xóa dây chuyền, nhưng UI/CLI
có thể thêm finalizer khi chọn cascade. Chọn cascade sẽ xóa tài nguyên được quản
lý, bao gồm Namespace và PVC của overlay.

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

Để deploy lại môi trường đã xóa, tạo lại namespace và Secret theo bước 5 hoặc 6.
Nếu dùng GitOps, apply lại Application tương ứng theo bước 8; nếu triển khai
thủ công, apply overlay theo bước 5 hoặc 6.

### Xóa toàn bộ cluster kind

Khi muốn dọn toàn bộ lab, chạy từ bất kỳ thư mục nào:

```bash
kind delete cluster --name ballot
kind get clusters
```

Lệnh này xóa cluster `ballot`, cả hai môi trường, image đã load trong node và dữ
liệu local-path bên trong node container. Không cần xóa từng overlay trước.
Source code, manifest và image đã build trong Docker trên máy vẫn còn.
Muốn học lại từ đầu, tạo cluster và chuẩn bị image local/GHCR theo bước 3, rồi tạo Secret theo
bước 5/6. Với GitOps, cài lại Argo CD, kết nối lại repo và apply Application theo
bước 8; cluster cũ chứa cả cấu hình Argo CD và credentials kết nối repo.

## 13. AWS: Terraform, EKS và ECR

Mỗi nhóm lệnh bên dưới bắt đầu từ gốc **ballot-config**. Với Terraform, dùng
`cd` vào đúng stack rồi chạy lệnh; nhóm lệnh kết thúc bằng cách trở về gốc repo.
Các phần 3–12 vẫn dành cho kind;
AWS dùng context **ballot-eks**, overlay **overlays/aws/** và Application
**argocd/aws/**. Hai cluster không chia sẻ database, Redis hoặc lịch sử monitoring.
Dữ liệu đã có trong kind không được tự chuyển sang AWS.

Thứ tự dựng AWS từ đầu là **13.2 (S3) → 13.3 (EKS/ECR) → 13.6 (cấu hình CI và
publish image) → 14.1 (controller EKS) → 13.4 (namespace/Secret) → 13.5 (Argo CD,
dev và monitoring) → 13.6 (promote staging) → 13.7 (kiểm tra)**. Nếu dùng CI để
publish image, bỏ phần sao chép GHCR bằng `seed-ecr.sh`. Chỉ tạo Application
staging sau khi overlay staging đã trỏ tới bộ image tồn tại trong ECR mới.

**Toàn bộ mã Terraform tạo tài nguyên AWS nằm trong `terraform/`.** Overlay,
Application Argo CD và Helm values vẫn ở các thư mục Kubernetes bên dưới để Argo CD
theo dõi Git. EC2, security group và Auto Scaling Group của managed node group do
EKS tạo; EBS cho PVC do CSI tạo theo StorageClass. Các tài nguyên con này không
có từng khai báo `aws_*` riêng trong Terraform state. Vì vậy cần dọn PVC trước khi
destroy hạ tầng như phần 13.8. Argo CD và workload được triển khai ở các bước sau
khi Terraform đã tạo xong cluster.

### 13.1. Kiến trúc và chi phí

```text
GitHub Actions -- OIDC --> IAM role -- push --> ECR (vote / worker / result)
       | cập nhật overlays/aws/dev
       v
ballot-config/main <-- Argo CD trên EKS --> dev / staging / monitoring
                                             |
                              private EC2 nodes + EBS gp3
Terraform --> S3 state + VPC + EKS + IAM + ECR + add-ons
```

| Đường dẫn | Trách nhiệm |
| --- | --- |
| `terraform/bootstrap/` | S3 backend: versioning, AES256, chặn public, bắt buộc TLS |
| `terraform/eks/` | VPC hai AZ, EKS 1.37, hai node `m7i-flex.large`, ECR, IAM/OIDC, add-ons |
| `bootstrap/aws/argocd-values.yaml` | Cấu hình cài Argo CD lần đầu bằng Helm |
| `platform/aws/` | StorageClass `gp3` và GatewayClass/EnvoyProxy dùng chung |
| `overlays/aws/dev/`, `overlays/aws/staging/` | Image ECR, namespace/replicas riêng, PVC dùng `gp3` |
| `argocd/aws/` | Application platform, dev, staging, monitoring; dùng thêm `argocd/envoy-gateway.yaml` |
| `monitoring/values-aws.yaml` | Ghi đè PVC Prometheus/Alertmanager sang `gp3` |

Node nằm trong private subnet, không có public IP/SSH. Một NAT Gateway cung cấp
outbound cho việc tải image; S3 gateway endpoint giảm NAT traffic cho ECR layers.
EKS API bật private endpoint, public endpoint chỉ nhận các IP trong `admin_cidrs`.
Node mặc định dùng `m7i-flex.large`. Kiểm tra loại instance được phép dùng, quota
và giá ở tài khoản/Region của bạn trước khi apply; không mặc định lab được miễn phí.
IAM access entry cấp quyền Kubernetes cho `admin_principal_arn`; CI chỉ có quyền
push ba ECR repository, không có quyền truy cập cluster.
EBS CSI dùng EKS Pod Identity. VPC CNI dùng policy trên node role; IMDSv2 bắt buộc,
hop limit 1 để Pod thường không lấy được credentials của node.

Đây là lab: một NAT là điểm gián đoạn nếu AZ chứa nó lỗi; PostgreSQL/Redis mỗi
môi trường vẫn chỉ có một replica và volume EBS theo AZ. Hai node không biến
các database này thành HA. Gateway dùng Service ClusterIP và port-forward; chưa mở endpoint public.

**Có phí ngay khi tạo tài nguyên.** EKS standard support hiện là $0.10/giờ chỉ
cho control plane; cộng EC2, NAT Gateway/IPv4, EBS, logs, ECR/S3 và data transfer.
Giữ cluster chạy liên tục không phải lab miễn phí. Xem
[EKS pricing](https://aws.amazon.com/eks/pricing/) và
[AWS Calculator](https://calculator.aws/) với Region Sydney.

### 13.2. Khởi tạo S3 state

Cần AWS CLI đã đăng nhập, Terraform >= 1.10, Docker, Helm và kubectl.
Không đưa access key, `.tfstate`, plan hoặc mật khẩu vào Git.
Hai file `.terraform.lock.hcl` phải commit để cố định AWS provider.

Có thể kiểm tra trước bằng AWS mock; các test chỉ lập plan giả lập, không cần
AWS credentials và không tạo tài nguyên. `init -backend=false` tải provider nhưng
không kết nối S3 backend. Tests kiểm tra bảo vệ state, private subnet, quyền CI,
Pod Identity và từ chối các đầu vào IAM/CIDR không phù hợp:

```bash
cd terraform
terraform fmt -check -recursive
cd bootstrap
terraform init -backend=false
terraform validate
terraform test
cd ../eks
terraform init -backend=false
terraform validate
terraform test
cd ../..
```

Sau đó đăng nhập AWS bằng profile/SSO của bạn và kiểm tra đúng tài khoản trước
khi tạo S3. Các lệnh `plan`/`apply` dưới đây dùng AWS thật:

```bash
aws sts get-caller-identity
cd terraform/bootstrap
terraform init
terraform plan -out=bootstrap.tfplan
terraform apply bootstrap.tfplan
cd ../..
```

Lần đầu bootstrap dùng local state vì bucket chưa tồn tại. Sau khi apply, sao
chép `terraform/bootstrap/backend.tf.example` thành `backend.tf`, đổi bucket
thành output `state_bucket`, rồi chuyển **state của chính bootstrap** lên S3:

```bash
cd terraform/bootstrap
cp backend.tf.example backend.tf
# Sửa bucket trong backend.tf theo output state_bucket.
terraform init -migrate-state
cd ../..
```

`backend.tf` được ignore. Khi clone repo trên máy mới và bucket đã tồn tại,
tạo lại `backend.tf` trước lần `init` đầu để đọc đúng remote state;
không chạy bootstrap mới bằng local state vào bucket đã được quản lý.
S3 dùng `use_lockfile = true`, không cần DynamoDB. Bucket được bảo vệ bằng
`prevent_destroy`, nằm ngoài stack EKS để không mất state khi dọn cluster.

Khi dựng lại sau khi đã xóa bucket, bootstrap phải dùng local backend và state
cũ phải rỗng. Nếu còn cache backend trong `.terraform/` nhưng không còn
`backend.tf`, dùng `terraform init -reconfigure` thay cho `terraform init` ở
lần đầu. Sau khi tạo lại bucket, vẫn dùng `terraform init -migrate-state` để
chuyển state bootstrap mới lên S3. Không xóa state còn quản lý tài nguyên.

### 13.3. Tạo EKS/ECR

```bash
cd terraform/eks
test -f terraform.tfvars || cp terraform.tfvars.example terraform.tfvars
test -f sydney.backend.hcl || cp backend.hcl.example sydney.backend.hcl
# Sửa admin_principal_arn, admin_cidrs (IP hiện tại/32) và tên bucket.
terraform init -backend-config=sydney.backend.hcl
terraform fmt -check
terraform validate
terraform plan -out=sydney.tfplan
terraform apply sydney.tfplan
terraform output
cd ../..
aws eks update-kubeconfig --region ap-southeast-2 --name ballot-eks --alias ballot-eks
kubectl --context=ballot-eks get nodes
kubectl --context=ballot-eks -n kube-system get pods
```

Nếu chuyển mạng/VPN khiến API timeout, cập nhật `admin_cidrs` và chạy plan/apply
lại; không cần mở API ra `0.0.0.0/0`. `admin_principal_arn` nhận IAM user/role,
không dùng STS assumed-role session ARN. Nếu tài khoản đã có GitHub OIDC provider,
đặt `existing_github_oidc_provider_arn` thay vì tạo trùng.

Add-on gồm VPC CNI, kube-proxy, CoreDNS, Pod Identity Agent, EBS CSI và metrics-server.
Terraform chọn bản mới nhất tương thích 1.37 khi plan; xem thay đổi version trong
plan trước mỗi apply. GitHub OIDC `sub` phải khớp chính xác app repo/main.
Repo này tạo sau 15/07/2026 nên dùng immutable subject chứa ID owner/repo;
repo cũ hoặc repo tùy chỉnh claim có thể dùng subject khác.
Nếu dùng fork, sửa `github_oidc_subject` theo claim của repo đó, không dùng wildcard.
Xem [GitHub OIDC reference](https://docs.github.com/en/actions/reference/security/oidc).

### 13.4. Chuẩn bị image và Secret

Node role pull ECR trực tiếp, không cần `imagePullSecrets` hoặc token ECR ghi
trong manifest. Trước lần sync đầu phải có đủ ba image/tag. Ưu tiên chạy CI ECR
ở phần 13.6, đợi workflow thành công rồi `git pull --ff-only origin main` để nhận
tag mới trong `overlays/aws/dev`. Khi dựng lại ECR, các tag cũ trong Git chưa chắc
còn tồn tại; kiểm tra dev rồi promote staging trước khi tạo Application staging.

Cài controller theo [14.1](#141-chuẩn-bị-controller) với
`cluster_context=ballot-eks` và `platform_overlay=platform/aws` trước khi tiếp tục.
Metrics Server trên EKS đã do Terraform quản lý, không cài chart kind lên EKS.

**Chỉ chạy khối sao chép image dưới đây nếu không dùng CI cho lần bootstrap.**
Nó sao chép bộ GHCR đã test sang ECR và cập nhật cả hai overlay. Với môi trường
đang chạy, giữ tag đã test ở dev; không dùng khối này để ghi đè release hiện tại.

```bash
cd terraform/eks
registry=$(terraform output -raw ecr_registry)
cd ../..
image_tag=sha-e0df52e72b50406fde59f0e26a2e1546a65723fa-48234017719-1
# Dùng registry của chính tài khoản bạn; không giữ account ID của tác giả nếu fork.
for environment in dev staging; do
  (
    cd "overlays/aws/$environment"
    for service in vote worker result; do
      kustomize edit set image "ballot-$service=$registry/ballot-$service:$image_tag"
    done
  )
done
kubectl kustomize overlays/aws/dev > /dev/null
kubectl kustomize overlays/aws/staging > /dev/null
bash scripts/seed-ecr.sh "$image_tag"
```

Với cả hai cách chuẩn bị image, tạo platform và namespace trước khi tạo Secret:

```bash
kubectl --context=ballot-eks apply -k platform/aws
kubectl --context=ballot-eks create namespace monitoring --dry-run=client -o yaml | \
  kubectl --context=ballot-eks apply -f -
for environment in dev staging; do
  kubectl --context=ballot-eks apply -f "overlays/aws/$environment/namespace.yaml"
done
```

Tạo mật khẩu riêng cho AWS, không sao chép Secret kind hoặc đưa password vào
Terraform state. Lệnh dưới chỉ tạo Secret còn thiếu, không in mật khẩu và
không xoay mật khẩu database đã có volume:

```bash
python3 - <<'PYSECRETS'
import json
import secrets
import subprocess

for namespace, name, keys in [
    ("ballot-dev", "ballot-db", {"password": None}),
    ("ballot-staging", "ballot-db", {"password": None}),
    ("monitoring", "grafana-admin", {"admin-user": "admin", "admin-password": None}),
]:
    command = ["kubectl", "--context=ballot-eks", "-n", namespace]
    existing = subprocess.run(command + ["get", "secret", name, "--ignore-not-found", "-o", "name"],
                              check=True, capture_output=True, text=True)
    if existing.stdout.strip():
        continue
    manifest = {"apiVersion": "v1", "kind": "Secret",
                "metadata": {"name": name, "namespace": namespace},
                "type": "Opaque",
                "stringData": {key: value if value is not None else secrets.token_urlsafe(32)
                               for key, value in keys.items()}}
    subprocess.run(command + ["create", "-f", "-"], input=json.dumps(manifest),
                   text=True, check=True)
PYSECRETS
```

Script `seed-ecr.sh` lấy registry từ Terraform output, chỉ push ba repository
Ballot, dùng Docker credentials trong thư mục tạm và dọn sau khi chạy.
Sau bootstrap dùng CI build từ source thay cho sao chép GHCR.

### 13.5. Cài Argo CD, kết nối Git

**Commit/push config AWS lên main trước khi tạo Application.** Argo CD đọc GitHub,
không đọc working tree local. Config repo hiện public nên không cần repo token.
Với repo private, thêm credentials qua Argo CD như bước 8, không commit token.
Chỉ chạy dòng apply `ballot-staging.yaml` khi overlay staging dùng image đã
publish trong ECR và đã được kiểm tra ở dev; có thể bỏ qua dòng đó ở lần dựng dev đầu.

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update argo
helm upgrade --install argocd argo/argo-cd --version 10.20.6 \
  --kube-context ballot-eks --namespace argocd --create-namespace \
  -f bootstrap/aws/argocd-values.yaml --wait --timeout 10m
kubectl --context=ballot-eks apply -f argocd/envoy-gateway.yaml
kubectl --context=ballot-eks apply -f argocd/aws/platform.yaml
kubectl --context=ballot-eks apply -f argocd/aws/ballot-dev.yaml
kubectl --context=ballot-eks apply -f argocd/aws/ballot-staging.yaml
kubectl --context=ballot-eks apply -f argocd/aws/monitoring.yaml
kubectl --context=ballot-eks -n argocd get applications
```

StorageClass đã bootstrap ở 13.4 nên không phụ thuộc thứ tự reconcile giữa các
Application. Platform không bật auto-prune để tránh xóa nhầm StorageClass.
Application monitoring dùng chart chung nhưng nạp thêm `values-aws.yaml`.

Nếu `envoy-gateway` hoặc `monitoring` giữ trạng thái **OutOfSync / Healthy** lâu,
kiểm tra controller trước khi sync lại:

```bash
kubectl --context=ballot-eks -n argocd get pods \
  -l app.kubernetes.io/name=argocd-application-controller
kubectl --context=ballot-eks -n argocd get pod argocd-application-controller-0 \
  -o jsonpath='{range .status.containerStatuses[*]}{.name}{": restarts="}{.restartCount}{", lastReason="}{.lastState.terminated.reason}{"\n"}{end}'
```

`OOMKilled` cho biết controller vượt giới hạn RAM; các workload vẫn có thể Healthy
trong lúc sync bị gián đoạn. Helm values AWS đặt controller request `512Mi`, limit
`2Gi` để xử lý cache Gateway API/Prometheus CRD. Với cluster đã cài bằng values cũ,
chạy lại lệnh `helm upgrade --install argocd` ở trên để áp dụng values mới, rồi
kiểm tra controller và Application:

```bash
kubectl --context=ballot-eks -n argocd rollout status \
  statefulset/argocd-application-controller --timeout=5m
kubectl --context=ballot-eks -n argocd get applications
```

Nếu StatefulSet đã có limit `2Gi` nhưng Pod cũ vẫn `CrashLoopBackOff` với `512Mi`,
tạo lại riêng Pod controller để nhận template mới, rồi chạy lại lệnh Helm upgrade
nếu lần nâng cấp trước báo lỗi chờ Pod cũ:

```bash
kubectl --context=ballot-eks -n argocd delete pod argocd-application-controller-0
kubectl --context=ballot-eks -n argocd rollout status \
  statefulset/argocd-application-controller --timeout=5m
```

```bash
kubectl --context=ballot-eks -n argocd port-forward service/argocd-server 8443:443
```

Mở `https://localhost:8443`, chấp nhận certificate self-signed của lab, user
`admin`. Mỗi cluster có mật khẩu riêng; mật khẩu Argo CD trên kind không dùng
cho EKS. Nếu cổng `8443` đã có phiên port-forward khác, dừng phiên cũ hoặc dùng
`8445:443` và mở `https://localhost:8445`. Lấy mật khẩu khởi tạo EKS trong terminal riêng:

```bash
kubectl --context=ballot-eks -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 --decode
```

### 13.6. CI ECR và promote staging

App workflow hỗ trợ GHCR cho kind và ECR cho AWS. Trong **ballot-app → Settings
→ Secrets and variables → Actions → Variables**, đặt:

| Variable | Giá trị |
| --- | --- |
| `REGISTRY_PROVIDER` | `ecr` |
| `AWS_REGION` | `ap-southeast-2` |
| `ECR_REGISTRY` | output `ecr_registry` |
| `AWS_ROLE_ARN` | output `github_actions_role_arn` |

Giữ secret `CONFIG_REPO_TOKEN` với Contents write cho config repo. Không tạo
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` trong GitHub. Publish job nhận OIDC token,
assume role giới hạn app/main, push ECR; chỉ khi cả ba image thành công mới cập
nhật **overlays/aws/dev**. Kind `overlays/dev` không đổi. Commit app workflow rồi
push main hoặc chạy workflow_dispatch để kiểm tra toàn bộ đường CI → Git → Argo CD.
Nếu không đặt `REGISTRY_PROVIDER`, workflow vẫn dùng GHCR/kind như trước.

Sau khi kiểm tra dev, dùng đúng tag đã test để promote **AWS staging**:

```bash
cd terraform/eks
registry=$(terraform output -raw ecr_registry)
cd ../..
image_tag='THAY_BANG_TAG_DA_TEST_O_DEV'
(
  cd overlays/aws/staging
  for service in vote worker result; do
    kustomize edit set image "ballot-$service=$registry/ballot-$service:$image_tag"
  done
)
kubectl kustomize overlays/aws/staging > /dev/null
git diff --check
git add overlays/aws/staging/kustomization.yaml
git commit -m "promote tested ballot images on EKS"
git pull --rebase origin main
git push origin main
```

### 13.7. Kiểm tra và truy cập

```bash
kubectl --context=ballot-eks -n argocd get applications
kubectl --context=ballot-eks -n ballot-dev get deployments,pods,pvc
kubectl --context=ballot-eks -n ballot-staging get deployments,pods,pvc
kubectl --context=ballot-eks -n monitoring get pods,pvc
kubectl --context=ballot-eks top nodes
kubectl --context=ballot-eks -n ballot-staging rollout status deployment/vote --timeout=5m
```

Cần năm Application **Synced / Healthy** (envoy-gateway, platform, hai app, monitoring), Pod Ready và PVC Bound. Mở từng
port-forward trong terminal riêng (dùng 28080/28081/4000 để tránh trùng lab kind):

```bash
kubectl --context=ballot-eks -n ballot-staging port-forward service/vote 28080:8080
kubectl --context=ballot-eks -n ballot-staging port-forward service/result 28081:8080
kubectl --context=ballot-eks -n monitoring port-forward service/monitoring-grafana 4000:80
kubectl --context=ballot-eks -n monitoring port-forward service/monitoring-prometheus 19090:9090
kubectl --context=ballot-eks -n monitoring port-forward service/monitoring-alertmanager 19093:9093
```

Vote tại `http://localhost:28080`, result tại `http://localhost:28081`, Grafana
`http://localhost:4000`. Grafana user `admin`, lấy password từ Secret **trên EKS**:

```bash
kubectl --context=ballot-eks -n monitoring get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | base64 --decode
```

Dashboard **Ballot / Application** vẫn chọn namespace dev/staging như kind.
[Demo rollback cũ](docs/rollback-demo.md) giữ nguyên cho kind. Nếu thực hành trên
AWS, dùng context `ballot-eks`, file `overlays/aws/staging/kustomization.yaml` và
image `ECR_REGISTRY/ballot-vote:rollback-demo-missing`; revert đúng commit gây lỗi.
ECR giữ tagged images để các tag cũ còn pull được. Git revert không khôi phục
nội dung database hoặc volume.

### 13.8. Dọn AWS sau khi học

**Các lệnh này xóa dữ liệu AWS**; backup nếu muốn giữ phiếu hoặc lịch sử metrics.
Dọn workload/PVC khi node và EBS CSI còn chạy để driver xóa được volume; không
chạy Terraform destroy trước rồi bỏ lại EBS ngoài state.

Nếu tiếp tục push app sau khi dọn AWS, đặt lại repository Variable
`REGISTRY_PROVIDER=ghcr` trong ballot-app để CI dùng registry local. Khi vẫn để
`ecr`, CI cần IAM role và ECR còn tồn tại; muốn chạy lại pipeline ECR thì dựng lại
hạ tầng trước. Không lưu AWS access key để thay thế role đã bị xóa.

```bash
# Dừng Argo CD tự tạo lại workload. Các Application này không có delete finalizer.
for application in ballot-dev ballot-staging monitoring platform envoy-gateway; do
  kubectl --context=ballot-eks -n argocd patch application "$application" \
    --type=merge -p '{"metadata":{"finalizers":null}}'
  kubectl --context=ballot-eks -n argocd delete application "$application"
done
# Xóa CR trước để Operator dọn StatefulSet; sau đó xóa namespace và PVC.
kubectl --context=ballot-eks -n monitoring delete prometheus,alertmanager --all --wait=true
kubectl --context=ballot-eks delete namespace ballot-dev ballot-staging monitoring --wait=true
# Gateway của hai môi trường đã bị xóa cùng namespace; dọn controller sau cùng.
helm --kube-context ballot-eks -n envoy-gateway-system uninstall envoy-gateway
kubectl --context=ballot-eks delete namespace envoy-gateway-system
kubectl --context=ballot-eks get pv
aws ec2 describe-volumes --region ap-southeast-2 \
  --filters Name=tag:ebs.csi.aws.com/cluster,Values=true \
  --query 'Volumes[].{Id:VolumeId,State:State,Tags:Tags}'
```

Chỉ tiếp tục khi PV của lab đã biến mất và volume EBS tương ứng được xóa.
Không xóa volume của cluster khác. Nếu ECR còn image, mặc định Terraform từ chối
xóa repository (`force_delete = false`). Khi đã quyết định xóa toàn bộ lab,
xóa ba repository kèm image trước, rồi destroy; AWS provider sẽ refresh state:

```bash
for service in vote worker result; do
  aws ecr delete-repository --region ap-southeast-2 \
    --repository-name "ballot-$service" --force
done
cd terraform/eks
terraform plan -destroy -out=destroy.tfplan
terraform apply destroy.tfplan
cd ../..
aws eks list-clusters --region ap-southeast-2
```

Mặc định bước trên giữ S3 backend vì bucket thuộc stack **bootstrap** riêng và
có `prevent_destroy = true`, `force_destroy = false`. ECR có
`force_delete = false` để bảo vệ các release cũ. Các cờ này giải thích vì sao
`terraform destroy` chưa xóa được repository còn image hoặc bucket backend.

Nếu đã xóa EKS trước khi xóa PVC, EBS do CSI tạo có thể còn lại ở trạng thái
`available`; chúng không nằm trong Terraform state. Xác định đúng volume bằng
tag `kubernetes.io/cluster/ballot-eks=owned`, namespace/PVC và trạng thái không
gắn instance. Xóa volume khi đã quyết định bỏ dữ liệu:

```bash
aws ec2 describe-volumes --region ap-southeast-2 \
  --filters Name=tag:kubernetes.io/cluster/ballot-eks,Values=owned \
  --query 'Volumes[].{Id:VolumeId,State:State,SizeGiB:Size,Tags:Tags}'
# Chỉ thay bằng ID volume của lab đã kiểm tra và đồng ý xóa dữ liệu.
aws ec2 delete-volume --region ap-southeast-2 --volume-id vol-THAY_BANG_ID_CAN_XOA
```

#### Xóa cả S3 backend khi kết thúc lab

Chỉ làm phần này khi stack EKS đã destroy xong, không còn managed resource trong
state EKS và không có lệnh Terraform khác đang chạy. Xóa bucket sẽ xóa cả lịch sử
state. Với bucket bật versioning, `aws s3 rm --recursive` không xóa hết các version
và delete marker; cần xóa chúng hoặc để Terraform xử lý bằng `force_destroy`.

Các bước sau chạy cùng một terminal Bash, từ gốc config repo, **khi bucket còn
tồn tại**. Sao lưu state hiện tại và cấu hình trước:

```bash
backup_dir="$(pwd)/terraform/.cleanup-backups/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$backup_dir"
chmod 700 "$backup_dir"
cd terraform/eks
terraform state list
terraform state pull > "$backup_dir/eks-before.tfstate"
cd ../bootstrap
terraform state pull > "$backup_dir/bootstrap-before.tfstate"
cd ../..
cp terraform/eks/versions.tf "$backup_dir/eks-versions.tf"
cp terraform/bootstrap/main.tf "$backup_dir/bootstrap-main.tf"
```

Tạm bỏ dòng `backend "s3" {}` trong `terraform/eks/versions.tf`. Di chuyển file
backend bootstrap vào thư mục backup rồi migrate **cả hai backend** sang local;
kiểm tra yêu cầu copy state trước khi trả lời `yes`:

```bash
mv terraform/bootstrap/backend.tf "$backup_dir/bootstrap-backend.tf"
cd terraform/eks
terraform init -migrate-state
cd ../bootstrap
terraform init -migrate-state
terraform state list
cd ../..
```

Nếu `aws_s3_bucket.state` không còn trong bootstrap state nhưng bucket vẫn tồn
tại, import bucket vào **local state** trước. Bỏ qua lệnh import nếu resource đã
được quản lý. Dùng đúng tên bucket của tài khoản đang dọn:

```bash
cd terraform/bootstrap
terraform import aws_s3_bucket.state \
  ballot-tfstate-123456789012-ap-southeast-2
cd ../..
```

Trong `terraform/bootstrap/main.tf`, tạm đổi `force_destroy = true` và
`prevent_destroy = false`. Ghi cờ `force_destroy` vào state trước khi destroy:

```bash
cd terraform/bootstrap
terraform plan -target=aws_s3_bucket.state \
  -out=enable-cleanup.tfplan
terraform apply enable-cleanup.tfplan
terraform plan -destroy -out=delete-backend.tfplan
terraform apply delete-backend.tfplan
cd ../..
```

`-target` ở đây phục vụ khôi phục quyền quản lý bucket còn sót trước khi xóa;
plan đầu chỉ được cập nhật bucket đã có, không tạo tài nguyên mới. Destroy plan
chỉ được xóa tài nguyên S3 của bootstrap. Vì backend đã local, Terraform lưu
state sau destroy trên máy thay vì ghi vào bucket vừa bị xóa.

Khôi phục cấu hình nguồn đã sao lưu để giữ các cờ bảo vệ cho lần dựng tiếp theo.
Giữ file `bootstrap-backend.tf` trong thư mục backup vì bucket cũ đã bị xóa:

```bash
cp "$backup_dir/eks-versions.tf" terraform/eks/versions.tf
cp "$backup_dir/bootstrap-main.tf" terraform/bootstrap/main.tf
```

Thư mục `.cleanup-backups/` và các state local được Git ignore. Đây là backup
metadata Terraform, không phải backup dữ liệu PostgreSQL/Redis hoặc metrics.
Muốn dựng lại, chạy bootstrap với local backend theo 13.2, tạo bucket mới rồi
migrate bootstrap state lên S3. Khi state EKS cũ đã rỗng, kết nối backend S3 mới:

```bash
cd terraform/eks
terraform init -reconfigure -backend-config=sydney.backend.hcl
cd ../..
```

Không dùng `terraform state rm` để giả vờ tài nguyên đã được dọn. Kiểm tra thêm
EBS, NAT Gateway/EIP, Load Balancer (nếu tự tạo sau này) và billing trên Console.

## 14. Gateway API và HPA

### 14.1. Chuẩn bị controller

Cả kind và EKS dùng Envoy Gateway **v1.10.0**, Gateway API `v1` và Service
**ClusterIP**. Không tạo AWS Load Balancer. GatewayClass `ballot` trỏ tới
EnvoyProxy giới hạn tài nguyên trong `platform/gateway/`; mỗi namespace có
Gateway riêng, chỉ nhận HTTPRoute cùng namespace. HTTPRoute tách hostname vote
và result; result giữ kết nối WebSocket qua cùng route `/`.

Chạy từ gốc config repo. Chọn **một** cặp biến tương ứng với cluster đang dựng:

```bash
# kind:
cluster_context=kind-ballot
platform_overlay=platform/kind
# Với EKS, thay hai giá trị trên bằng ballot-eks và platform/aws.
```

Bootstrap controller trước khi apply các overlay có Gateway/HTTPRoute:

```bash
helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm \
  --version v1.10.0 --kube-context "$cluster_context" \
  --namespace envoy-gateway-system --create-namespace \
  -f bootstrap/gateway/values.yaml --wait --timeout 10m
kubectl --context="$cluster_context" wait \
  --for=condition=Established --timeout=180s \
  crd/gateways.gateway.networking.k8s.io \
  crd/httproutes.gateway.networking.k8s.io \
  crd/envoyproxies.gateway.envoyproxy.io
kubectl --context="$cluster_context" apply -k "$platform_overlay"
kubectl --context="$cluster_context" wait gatewayclass/ballot \
  --for=condition=Accepted --timeout=180s
```

Chỉ **kind** cần cài Metrics Server bằng Helm. Tùy chọn bỏ kiểm tra chứng chỉ
kubelet dưới đây chỉ dành cho chứng chỉ tự ký của lab kind. EKS dùng add-on
`metrics-server` do Terraform quản lý, không áp dụng Application/chart kind:

```bash
if [[ "$cluster_context" == kind-ballot ]]; then
  helm upgrade --install metrics-server metrics-server \
    --repo https://kubernetes-sigs.github.io/metrics-server/ --version 3.14.0 \
    --kube-context kind-ballot --namespace kube-system \
    -f bootstrap/kind/metrics-server-values.yaml --wait --timeout 5m
fi
kubectl --context="$cluster_context" wait apiservice/v1beta1.metrics.k8s.io \
  --for=condition=Available --timeout=180s
kubectl --context="$cluster_context" top nodes
```

Sau bootstrap, commit/push config trước khi apply các Application mới.
`argocd/envoy-gateway.yaml` và `argocd/metrics-server.yaml` dùng hai source:
chart upstream được ghim phiên bản, còn Helm values lấy từ config repo/main.
Khi Argo CD tiếp quản, sửa Helm values qua Git; không tiếp tục nâng cấp cùng
release thủ công bằng Helm. `platform` không auto-prune để bảo vệ tài nguyên
cấp cluster. Các Application bootstrap không tự quản lý chính manifest của
chúng: khi sửa source/sync options, cần apply lại file Application tương ứng.

Trước khi đưa commit thêm HPA lên GitHub cho một cluster đang chạy, cài xong
controller như trên và apply lại hai Application app để bật quy tắc nhường
replicas cho HPA. Dùng `argocd/ballot-*.yaml` cho kind hoặc `argocd/aws/ballot-*.yaml`
cho EKS. Sau khi push, apply thêm Application envoy-gateway/platform; riêng kind
có thêm metrics-server. Hướng dẫn đầy đủ nằm ở bước 8 và 13.5.

### 14.2. Truy cập qua Gateway

Sau khi app đồng bộ, chọn môi trường và kiểm tra trạng thái. Ví dụ staging:

```bash
environment=staging
app_namespace="ballot-$environment"
kubectl --context="$cluster_context" -n "$app_namespace" wait gateway/ballot \
  --for=condition=Programmed --timeout=180s
kubectl --context="$cluster_context" -n "$app_namespace" get gateway,httproute
kubectl --context="$cluster_context" -n "$app_namespace" get httproute \
  -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .status.parents[*].conditions[*]}{.type}{"="}{.status}{" "}{end}{"\n"}{end}'
gateway_service=$(kubectl --context="$cluster_context" -n envoy-gateway-system get service \
  -l "gateway.envoyproxy.io/owning-gateway-name=ballot,gateway.envoyproxy.io/owning-gateway-namespace=$app_namespace" \
  -o jsonpath='{.items[0].metadata.name}')
kubectl --context="$cluster_context" -n envoy-gateway-system \
  port-forward "service/$gateway_service" 18082:80
```

Gateway phải `Programmed=True`, cả hai route có `Accepted=True` và
`ResolvedRefs=True`. Giữ terminal port-forward chạy. Ở terminal khác:

```bash
curl --fail -H 'Host: vote.staging.ballot.test' http://localhost:18082/
curl --fail -H 'Host: result.staging.ballot.test' http://localhost:18082/
```

Để dùng trình duyệt, thêm dòng sau vào `/etc/hosts` trên máy của bạn:

```text
127.0.0.1 vote.dev.ballot.test result.dev.ballot.test vote.staging.ballot.test result.staging.ballot.test
```

Mở `http://vote.staging.ballot.test:18082` và
`http://result.staging.ballot.test:18082`. Với dev, đổi `environment=dev`, lấy lại
Service, chạy lại port-forward và dùng hostname `.dev.`. Một port-forward trỏ tới
Gateway của một môi trường. Cách truy cập trực tiếp Service ở các bước trước
vẫn hữu ích khi kiểm tra backend; Gateway ở đây dùng để kiểm tra định tuyến.

### 14.3. HPA và quyền quản lý replicas

Hai HPA `autoscaling/v2` điều chỉnh Deployment **vote/result** theo CPU trung bình
70% so với CPU requests. Dev giữ 1–3 Pod; staging giữ 2–4 Pod. Worker vẫn 1/2 Pod,
Redis/PostgreSQL giữ 1 Pod. Đây là HPA cho Pod, không phải autoscaler cho EC2 node;
thiếu tài nguyên node có thể khiến replica mới Pending.

Bốn Application app chỉ bỏ qua `/spec/replicas` của vote/result và dùng
`RespectIgnoreDifferences=true`. Argo CD vẫn kiểm soát image, probes, resources
và các trường khác. Thay đổi khả năng scale bằng min/max/metric của HPA trong Git;
`replicas` trong overlay phục vụ khởi tạo, không ép HPA về số cố định mỗi lần sync.
Worker không được bỏ qua replicas nên vẫn có thể dùng để học scale qua Git.

```bash
kubectl --context="$cluster_context" -n ballot-dev get hpa
kubectl --context="$cluster_context" -n ballot-dev top pods
kubectl --context="$cluster_context" -n ballot-dev describe hpa vote
kubectl --context="$cluster_context" -n ballot-dev get hpa -w
```

Để thử tăng tải vote, mở riêng **Gateway dev** ở cổng `18083`, tránh nhầm với
Gateway staging ở cổng `18082` của ví dụ 14.2. Chọn context bạn đang kiểm tra
(`kind-ballot` hoặc `ballot-eks`), rồi giữ terminal này chạy:

```bash
cluster_context=ballot-eks # Đổi thành kind-ballot nếu kiểm tra local.
dev_gateway_service=$(kubectl --context="$cluster_context" -n envoy-gateway-system get service \
  -l 'gateway.envoyproxy.io/owning-gateway-name=ballot,gateway.envoyproxy.io/owning-gateway-namespace=ballot-dev' \
  -o jsonpath='{.items[0].metadata.name}')
kubectl --context="$cluster_context" -n envoy-gateway-system \
  port-forward "service/$dev_gateway_service" 18083:80
```

Ở terminal khác, kiểm tra một request trước:

```bash
curl --fail --silent --show-error -o /dev/null -w 'HTTP %{http_code}\n' \
  -H 'Host: vote.dev.ballot.test' http://localhost:18083/
```

Chỉ tạo tải khi nhận `HTTP 200`. Nếu `404`, kiểm tra port-forward có trỏ đúng
Gateway dev và HTTPRoute có hostname `vote.dev.ballot.test`; Gateway staging
không nhận hostname dev. Đây chỉ là GET trang bỏ phiếu, không thêm phiếu hay ghi DB:

```bash
seq 1 20000 | xargs -P 16 -I{} curl --fail --silent --show-error \
  -o /dev/null -H 'Host: vote.dev.ballot.test' http://localhost:18083/
```

Quan sát CPU và `DESIRED`/`REPLICAS` của HPA; cần tải đủ lớn và đủ lâu mới vượt
ngưỡng. Sau khi hết tải, HPA có cửa sổ ổn định scale-down 300 giây nên không giảm
ngay. `<unknown>` kéo dài: kiểm tra `kubectl top`, APIService Metrics Server,
requests CPU và events của HPA. Với demo rollback staging, dừng bài tăng tải,
đợi staging về baseline **2 replicas** rồi chạy tài liệu demo như cũ.

### 14.4. Dọn Gateway và Metrics Server trên kind

Xóa Gateway/HTTPRoute/HPA cùng overlay/namespace theo bước 12 trước. Sau khi
không còn môi trường cần dùng, dừng các Application điều khiển rồi gỡ controller.
Không gỡ GatewayClass/controller khi vẫn còn Gateway cần phục vụ:

```bash
for application in platform envoy-gateway metrics-server; do
  kubectl --context=kind-ballot -n argocd patch application "$application" \
    --type=merge -p '{"metadata":{"finalizers":null}}'
  kubectl --context=kind-ballot -n argocd delete application "$application"
done
kubectl --context=kind-ballot delete -k platform/kind --ignore-not-found=true
helm --kube-context kind-ballot -n envoy-gateway-system uninstall envoy-gateway
helm --kube-context kind-ballot -n kube-system uninstall metrics-server
kubectl --context=kind-ballot delete namespace envoy-gateway-system
```

Các lệnh uninstall áp dụng cho release đã bootstrap bằng Helm ở 14.1. CRD của
Gateway API được giữ lại; không xóa CRD nếu còn tài nguyên khác dùng chúng.
Nếu xóa toàn bộ cluster kind theo bước 12 thì không cần gỡ riêng controller.

## Tài liệu tham khảo

- [Kubernetes — Kustomize](https://kubernetes.io/docs/tasks/manage-kubernetes-objects/kustomization/)
- [kind — Quick Start](https://kind.sigs.k8s.io/docs/user/quick-start/)
- [Argo CD — Getting Started](https://argo-cd.readthedocs.io/en/stable/getting_started/)
- [Argo CD — Sync Options](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/)
- [Argo CD — App Deletion](https://argo-cd.readthedocs.io/en/stable/user-guide/app_deletion/)
- [GitHub — GHCR](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry)
- [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/kube-prometheus-stack-94.6.0/charts/kube-prometheus-stack)
- [Argo CD Helm](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/)
- [Server-side apply](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#server-side-apply)
- [Startup probe](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/)
- [Prometheus rule tests](https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/)

- [Terraform S3 backend và native locking](https://developer.hashicorp.com/terraform/language/backend/s3)
- [EKS Kubernetes versions](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)
- [EBS CSI trên EKS](https://docs.aws.amazon.com/eks/latest/userguide/ebs-csi.html)
- [GitHub OIDC trên AWS](https://github.com/aws-actions/configure-aws-credentials)

- [S3 — xóa object versions và delete markers](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)
- [Terraform — prevent_destroy](https://developer.hashicorp.com/terraform/language/meta-arguments/lifecycle#prevent_destroy)
- [Terraform — mock provider tests](https://developer.hashicorp.com/terraform/language/tests/mocking)

- [Envoy Gateway — Helm và tương thích phiên bản](https://gateway.envoyproxy.io/docs/install/install-helm/)
- [Argo CD — multiple sources](https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/)
- [Argo CD — RespectIgnoreDifferences](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs)
- [Kubernetes — HPA](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/)
- [Metrics Server](https://github.com/kubernetes-sigs/metrics-server)
