# Demo: rollout lỗi → alert → Git revert → phục hồi

Mục tiêu: chứng minh Git là nguồn trạng thái triển khai. Một commit cấu hình gây
lỗi rollout; commit `git revert` khôi phục cấu hình trước đó; Argo CD tự đồng bộ
và monitoring cho thấy quá trình phục hồi. Chạy trên **staging của lab kind**.

## 1. Chuẩn bị baseline

Hoàn tất [monitoring](../README.md#10-monitoring-với-prometheus-và-grafana) trước. Chạy từ gốc `ballot-config/`,
dùng cùng terminal Bash cho các biến commit trong các bước dưới. Working tree cần
sạch; hoàn tất commit monitoring trước khi bắt đầu. Tránh promote staging khác
trong lúc demo. CI app vẫn chỉ cập nhật dev.

```bash
git switch main
git pull --ff-only origin main
git status --short
kubectl --context=kind-ballot -n argocd get applications
kubectl --context=kind-ballot -n ballot-staging get deployments,pods,pvc
kubectl --context=kind-ballot -n ballot-staging rollout status \
  deployment/vote --timeout=180s
baseline_image=$(kubectl --context=kind-ballot -n ballot-staging get deployment vote \
  -o jsonpath='{.spec.template.spec.containers[0].image}')
printf 'Image baseline: %s\n' "$baseline_image"
```

Chỉ tiếp tục khi `ballot-staging` và `monitoring` đều **Synced / Healthy**,
vote có **2 desired / 2 available / 2 updated**, và hai PVC staging Bound.
Nếu staging còn dùng local `ballot-*:v1`, giữ các image đã load trong kind theo
README chính. Nếu dùng GHCR, giữ tag tốt trên registry để có thể pull lại.

Mở Grafana **Ballot / Application**, chọn `ballot-staging`, khoảng thời gian
Last 15 minutes, refresh 30s. Mở Prometheus Alerts và Alertmanager ở các tab khác
theo hướng dẫn monitoring. Gửi thử một phiếu và xem result trước khi gây lỗi.

## 2. Tạo một commit lỗi có chủ đích

Trong `overlays/staging/kustomization.yaml`, chỉ sửa **mục `ballot-vote`** thành:

```yaml
  - name: ballot-vote
    newName: ghcr.io/ntquang13/ballot-vote
    newTag: rollback-demo-missing
```

Đây là tag dành riêng cho demo, không được build/push lên GHCR. Giữ nguyên
worker/result, namespace và replicas. Nếu vote đã có `newName`, thay giá trị
hiện có, không thêm một entry hay key trùng. Không sửa base hoặc overlay dev.

```bash
kubectl kustomize overlays/staging > /dev/null
git diff --check
git diff -- overlays/staging/kustomization.yaml
git add overlays/staging/kustomization.yaml
git commit -m "demo(staging): deploy missing vote image"
git pull --rebase origin main
git push origin main
bad_commit=$(git rev-parse HEAD)
printf 'Commit cần revert: %s\n' "$bad_commit"
```

Nếu push bị từ chối vì bot vừa cập nhật dev, chạy lại pull/rebase rồi push; lấy
lại `bad_commit` sau khi push thành công vì rebase có thể đổi SHA. Không force-push.
Ghi lại SHA này và `baseline_image` nếu đổi terminal.

## 3. Quan sát lỗi rollout

Yêu cầu Argo CD refresh ngay, hoặc chờ lần kiểm tra Git tiếp theo:

```bash
kubectl --context=kind-ballot -n argocd annotate application ballot-staging \
  argocd.argoproj.io/refresh=hard --overwrite
kubectl --context=kind-ballot -n ballot-staging wait deployment/vote \
  --for='jsonpath={.spec.template.spec.containers[0].image}=ghcr.io/ntquang13/ballot-vote:rollback-demo-missing' \
  --timeout=240s
kubectl --context=kind-ballot -n ballot-staging get deployment vote
kubectl --context=kind-ballot -n ballot-staging get pods -l app=vote
kubectl --context=kind-ballot -n ballot-staging get events \
  --field-selector type=Warning --sort-by=.metadata.creationTimestamp
```

Lệnh wait xác nhận image lỗi đã vào Deployment. Trong UI Argo CD, kiểm tra revision
và lịch sử sync tương ứng. Nếu CI vừa cập nhật dev, revision có thể là commit mới
hơn trên main vẫn chứa thay đổi demo staging.

Kỳ vọng:

- Pod vote mới gặp `ErrImagePull` / `ImagePullBackOff` vì tag không tồn tại.
- Staging có 2 replicas; RollingUpdate mặc định cho phép thêm 1 Pod và không giảm
  available replicas trong tình huống này. Hai Pod cũ có thể vẫn phục vụ; rollout
  thường có **2 available nhưng chỉ 1 updated**. Updated không có nghĩa Ready.
- Argo CD có thể **Synced / Progressing**: manifest đã áp dụng, rollout chưa xong.
  Sau progress deadline của Deployment, health có thể thành **Degraded**.
- Sau khoảng 2–3 phút từ khi metrics phản ánh rollout, `BallotRolloutStuck`
  chuyển pending → firing. `BallotDeploymentUnavailable` có thể không firing vì
  Pod cũ vẫn available. Dashboard waiting reason cho thấy lỗi pull image.

Trong Prometheus có thể query:

```promql
ALERTS{alertname="BallotRolloutStuck",namespace="ballot-staging"}
```

Nếu Pod lỗi `Pending` do thiếu CPU/RAM thay vì lỗi pull, xử lý tài nguyên cluster
rồi chạy lại demo; không coi đó là đã xác nhận kịch bản missing image.
Nếu chưa có alert, kiểm tra rule group `ballot.workloads` và Targets trước.

## 4. Revert đúng commit rồi push

Commit cần revert là commit demo vừa tạo, không nhất thiết là `HEAD` hiện tại
vì CI có thể vừa thêm commit cập nhật dev:

```bash
git pull --ff-only origin main
git show --stat "$bad_commit"
git show "$bad_commit" -- overlays/staging/kustomization.yaml
git revert --no-edit "$bad_commit"
git diff --check
kubectl kustomize overlays/staging > /dev/null
git pull --rebase origin main
git push origin main
rollback_commit=$(git rev-parse HEAD)

kubectl --context=kind-ballot -n argocd annotate application ballot-staging \
  argocd.argoproj.io/refresh=hard --overwrite
kubectl --context=kind-ballot -n ballot-staging wait deployment/vote \
  --for="jsonpath={.spec.template.spec.containers[0].image}=$baseline_image" \
  --timeout=240s
kubectl --context=kind-ballot -n ballot-staging rollout status \
  deployment/vote --timeout=180s
```

Nếu đã đổi terminal, gán lại `bad_commit` và `baseline_image` bằng giá trị đã ghi.
Nếu có conflict,
đọc diff và chỉ khôi phục entry vote về image tốt đã ghi nhận; không lấy nguyên
file cũ đè lên thay đổi khác. Khi rebase lại do push bị từ chối, lấy lại
`rollback_commit` sau push thành công. Đối chiếu commit revert này trong lịch sử
sync của Argo CD; lệnh wait kiểm tra image baseline đã trở lại Deployment.

`git revert` tạo commit mới đảo ngược thay đổi, giữ lịch sử để audit. Argo CD
đưa cluster về Git; rollback bằng thao tác trực tiếp trên Deployment sẽ bị
`selfHeal` đưa trở lại image lỗi nếu Git vẫn chứa image lỗi.

## 5. Chứng minh phục hồi

```bash
kubectl --context=kind-ballot -n argocd get applications
kubectl --context=kind-ballot -n ballot-staging get deployment vote
kubectl --context=kind-ballot -n ballot-staging get pods -l app=vote
kubectl --context=kind-ballot -n ballot-staging get deployment vote \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl --context=kind-ballot -n ballot-staging get pvc
git log --oneline -5
```

Kết quả đạt: Application **Synced / Healthy**, image trở về giá trị baseline,
vote có **2 desired / 2 available / 2 updated**, Pod lỗi được thu hồi, PVC vẫn
Bound. Chờ lần scrape/evaluation tiếp theo để alert resolve; Alertmanager có thể
cập nhật chậm hơn. Biểu đồ lịch sử vẫn giữ đoạn lỗi, giúp trình bày diễn biến.
Gửi phiếu mới và kiểm tra result cập nhật; nếu port-forward gắn vào Pod đã bị
thay thế thì chạy lại port-forward Service.

Khi demo/phỏng vấn, lưu bốn bằng chứng: diff commit lỗi, Pod/events và alert đang
firing, commit revert trong Git log, dashboard và Application sau phục hồi.
Rollback này khôi phục cấu hình triển khai, không khôi phục dữ liệu DB/PVC hay
đảo ngược migration. Với lần promote thực tế, dùng cùng quy trình nhưng chọn
commit promote chỉ sửa `images` của staging như [README chính](../README.md).

Tham khảo: [Git revert](https://git-scm.com/docs/git-revert),
[Kubernetes Deployment](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/),
[Argo CD auto-sync](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/).
