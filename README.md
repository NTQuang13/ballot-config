# Ballot config — Kustomize và Argo CD trên kind

Thư mục này là gốc của **config repo** riêng. `ballot-app` giữ source code,
Dockerfile và test; `ballot-config` giữ trạng thái Kubernetes mong muốn.
Hai Application app theo dõi nhánh `main`, tự đồng bộ dev và staging;
Application `monitoring` bổ sung Prometheus/Grafana ở bước 10.
Các bước 3–6 dùng để học triển khai thủ công; bước 8 chuyển sang GitOps.
Bước 9 mô tả CI với GHCR, promote staging và rollback image.
Bước 10 thêm monitoring; bước 11 là kịch bản demo rollback có quan sát bằng Grafana.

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
| Replicas vote / worker / result | 1 / 1 / 1    | 2 / 2 / 2        |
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

Yêu cầu Docker, kind và kubectl có tích hợp Kustomize. Các lệnh dưới dùng Bash.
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
   khi chuyển sang Argo CD ở bước 8, chỉ cần revert rồi push để tự đồng bộ.

Các bài tập render/apply phía trên dành cho giai đoạn triển khai thủ công.
Sau khi Argo CD quản lý môi trường, sửa file, render kiểm tra rồi commit/push;
không apply overlay hoặc scale Deployment thủ công vì `selfHeal` đưa cluster
về trạng thái trong Git. Thay đổi `base/` ảnh hưởng cả hai môi trường.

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

kubectl --context=kind-ballot -n argocd rollout status deployment --all --timeout=300s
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

Trước khi đồng bộ, bảo đảm image local đúng tên/tag đã load vào kind, hoặc image
GHCR trong overlay đã publish và cluster có thể pull. Secret `ballot-db`
phải có trong từng namespace theo bước 5/6. Nếu bắt đầu trực tiếp bằng Argo CD,
chỉ chạy phần tạo Namespace/Secret trong các bước đó, bỏ qua `apply -k`.
Nếu app đã deploy thủ công, giữ tài nguyên hiện có để Argo CD tiếp quản.

Chạy từ `ballot-config/` sau khi push các manifest lên nhánh `main`:

```bash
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

Sửa replicas của vote trong dev từ 1 thành 2, rồi chạy:

```bash
kubectl kustomize overlays/dev
git add overlays/dev/kustomization.yaml
git commit -m "scale dev vote to 2 replicas"
git push origin main
```

Bấm **Refresh** trong UI để yêu cầu kiểm tra Git sớm hơn; quan sát Deployment
vote tăng lên hai replicas. Để rollback, dùng `git revert <mã-commit>` rồi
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
