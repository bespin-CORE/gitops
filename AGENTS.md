# AGENTS.md (gitops 레포)

AI 도구(Claude Code, Codex, Cursor, Copilot 등)가 읽는 gitops 레포지토리(`bespin-CORE/gitops`) 표준 규칙입니다.
각 레포지토리 루트에 `AGENTS.md`라는 이름으로 배치하여 사용하며, `CLAUDE.md`에는 `@AGENTS.md` 한 줄만 유지합니다.
- 구성: 공통 규칙(A1~A12) + gitops 레포 세부 규칙(B2).
- 기준: 2026-11-30 팀 거버넌스 및 GitOps 파이프라인 확정안(Internal ALB HTTPS `443` 단독 전환, `CONFIG_AND_SECRET_SPEC.md` 통합 명세 반영). DR은 **Pilot Light** 모델을 채택합니다.
- 이 파일은 30,000바이트 이하의 안전한 크기를 유지합니다.

---

# 공통

## A1. 프로젝트 개요

- **시스템 정의**: VetCore는 Spring PetClinic 기반 동물병원 희귀질환 특화 진료 예약 및 DR 플랫폼입니다. AWS 서울 리전(`ap-northeast-2`)이 주(Primary), GCP 서울 리전(`asia-northeast3`)이 DR Standby인 멀티클라우드 액티브-스탠바이(Pilot Light) 아키텍처를 채택합니다.
- **레포지토리 3개 분리 체제**:
  - `app` (`bespin-CORE/app`): Spring Boot 소스, SQL 초기화 스크립트(`schema.sql`·`data.sql`), WEB Nginx Dockerfile, 단위 테스트, CI 파이프라인.
  - `gitops` (`bespin-CORE/gitops`): Kustomize base·overlay(`aws-prod`, `gcp-prod`), Argo CD app-of-apps, ExternalSecret, 복귀용 1회 덤프·복원 CronJob(`suspend: true`), GKE 주 1회 점검 CronJob. (클라우드 리소스 및 앱 코드 제외)
  - `infra` (`bespin-CORE/infra`): Terraform IaC(`bootstrap/`, `envs/`, `modules/`), tfvars 예시, plan CI, Makefile.
- **문서 원본 위치 (SSOT)**:
  - 이슈 및 일정: GitHub Projects `CORE-Final`
  - 의사결정·회의록·런북·거버넌스: Notion
  - 코드 및 엔지니어링 규칙: 각 레포지토리의 독립된 `AGENTS.md`
- **AI 경계 제약**: AI는 작업 중인 `gitops` 레포지토리 경계 밖의 파일(Java 백엔드 소스, Terraform HCL 등)을 직접 생성하거나 수정하지 않습니다. 인프라 또는 애플리케이션 변경이 필요할 경우 변경 내용과 영향도를 요약하여 작업자에게 인계합니다.

## A2. 인프라 규칙 – 네이밍

- **클라우드 연동 리소스 명명 기본형 (LBC가 생성하는 ALB 등)**: `vetcore-<cloud>-<env>-<zone>-<tier>-<resource>[-<role>]`
  - K8s 내부 리소스(Namespace, Deployment, Service 등)는 `vetcore-was`, `vetcore-web`, `vetcore-prod`와 같이 간결형을 적용합니다.
  - 네임스페이스: `vetcore-prod` (단일 운영 환경 기준)
  - Deployment / Service: `vetcore-was`, `vetcore-web`
  - Kustomize Overlay: `aws-prod`, `gcp-prod`
  - Argo CD Application: `vetcore-aws-prod` (운영 네임스페이스), `vetcore-gcp-prod` (GCP DR)
- **내부(Internal) ALB Ingress 명명 및 어노테이션 규격**: LBC가 Ingress 어노테이션을 감시하여 프라이빗 서브넷 전용 내부 ALB 1대(`aws-prod`)를 프로비저닝하므로, 공개 레포 보안 원칙(계정 ID가 포함된 `certificate-arn` 및 SG ID 노출 금지)에 따라 `security-groups`에는 SG `Name`을 지정하고 ACM 인증서는 `spec.tls.hosts` 자동 탐색으로 연결합니다 (`security-groups` 지정 시 `manage-backend-security-group-rules` 필수 포함, `spec.rules`는 `host` 없이 유지):
  ```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/load-balancer-name: vetcore-aws-prod-pri-web-alb
    alb.ingress.kubernetes.io/group.name: vetcore
    alb.ingress.kubernetes.io/scheme: internal
    alb.ingress.kubernetes.io/security-groups: vetcore-aws-prod-pri-web-sg-alb
    alb.ingress.kubernetes.io/manage-backend-security-group-rules: "true"
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS": 443}]'
spec:
  tls:
    - hosts:
        - bespin-core.cloud
        - health-aws.bespin-core.cloud
  ```

## A3. 인프라 규칙 – 태그/라벨

- GCP 라벨 제약 및 OpsNow 비용 관제 호환을 위해 **모든 태그/라벨 키는 소문자 snake_case로 통일**합니다 (라벨 값은 하이픈 및 소문자 허용, AWS `Name` 태그 제외).
- **LBC 프로비저닝 리소스 태깅**: LBC가 생성하는 ALB 및 TargetGroup에 필수 11대 태그가 누락되지 않도록 Helm values의 `defaultTags`에 11대 태그 전체를 명시합니다:
  ```yaml
defaultTags:
  project: vetcore
  env: prod
  cloud: aws
  dr_role: primary
  team: devops
  owner: platform-team
  cost_center: cc-vetcore-01
  managed_by: argocd
  tier: web
  lifecycle: permanent
  part: k8s
  ```

## A4-A5. 인프라 IaC 규칙 (참조 안내)

- Terraform IaC 모듈 및 원격 State 관리는 `bespin-CORE/infra` 레포지토리에서 전담합니다.
- 세부 인프라 프로비저닝, 4개 루트(`bootstrap/aws`, `bootstrap/gcp`, `envs/aws-prod`, `envs/gcp-prod`) + 18개 Child Module(`naming` 1·`aws` 10·`gcp` 7; `eks`/`iam`/`pod-identity`·`gke` 포함) 구조, State 잠금, 적용 순서는 infra 레포지토리 루트의 `AGENTS.md`를 참조합니다.

## A6. 배포 및 승인 거버넌스 규칙 (Ruleset)

- 모든 배포는 `gitops` 레포지토리의 Git 커밋과 Argo CD를 통해서만 수행하며, 앱 워크로드에 대한 `kubectl apply/edit` 직접 수정은 금지합니다.
- 이미지 태그는 `latest`를 금지하며 SHA 7자리 불변 태그(+ Digest 고정 권장)를 사용합니다.
- **Public 레포 예외 및 이미지 승격(Promotion) 경로**:
  - 공개 레포에 계정 ID(`<AWS_ACCOUNT_ID>`)·프로젝트 ID(`<GCP_PROJECT_ID>`)를 노출하지 않기 위해, Git(`overlays/{aws-prod,gcp-prod}/kustomization.yaml`)에는 자리표시자를 유지하고 **Argo CD Application 등록·이미지 승격 시 클러스터 내부에만 `kubectl -n argocd patch application`(또는 `argocd app set --kustomize-image`)으로 실제 레지스트리 URI와 SHA 7자리 불변 태그(+ Digest)를 런타임 주입**합니다(`README.md` 및 `argocd/{eks,gke}/vetcore-{aws,gcp}-prod.yaml` 절차 따름).
  - 단, `app` CI(`main` 머지) 이후 승격 시에는 **AWS(`vetcore-aws-prod`)와 GCP(`vetcore-gcp-prod`) 양쪽에 동일한 SHA 7자리 불변 태그를 반영**하고 **사람 1명 승인**(또는 운영자 확인)을 거쳐 DR 전환 시 GKE 구버전 기동을 방지합니다. (비공개 레포 전환 시에는 `overlays/*/kustomization.yaml` PR 자동 생성 방식으로 전환 가능)
- **승인 기준 (1인 승인 현실화)**:
  - CODEOWNERS 파일은 별도로 운영하지 않으며, PR 작성자가 해당 파트 부담당을 리뷰어로 직접 지정합니다.
  - `gitops` 일반 매니페스트 및 이미지 태그 업데이트: **1명 승인**.
  - **`overlays/gcp-prod` 변경**: **1명 승인** (단, PR 본문에 DR 영향도 분석 내용을 필수로 기술).
  - **긴급 장애 시 예외**: DR 전환 및 복구 진행 중 `overlays/gcp-prod` PR은 `incident` 라벨을 부착하고, ④(실행) 작성 ➔ ①(지휘) 승인 절차를 거쳐 신속하게 머지합니다.
- **[DR 긴급 수동 조치 예외]**: 장애 선언 후 Notion DR 런북에 명시된 절차에 한해 사람이 수동 조작(GKE 노드풀 수동 확장, LB 경로 전환 등)을 수행할 수 있으며, 24시간 이내에 Git에 반영하여 드리프트를 해소합니다.

## A7. 보안 규칙

- K8s 매니페스트에 비밀번호나 API 키를 평문 Secret 또는 ConfigMap으로 하드코딩하는 행위를 절대 금지합니다.
- **시크릿 주입 (External Secrets Operator)**:
  - AWS·GCP Secrets Manager에서 ESO로 K8s Secret(`vetcore-db-app`, `vetcore-mail`, AWS 전용 `vetcore-redis`·`vetcore-db-exporter`·`vetcore-grafana-admin`)을 생성합니다.
  - 키 이름: AWS `vetcore/prod/{db/app,mail,redis,db/exporter,grafana}`, GCP `vetcore-prod-{db-app,mail}` (상세 키는 `CONFIG_AND_SECRET_SPEC.md` 참조).
  - **AWS `ClusterSecretStore` 공유**: AWS는 `platform/aws/eso/clustersecretstore.yaml` 1개(ESO Pod Identity)를 사용하되 `spec.conditions`로 `vetcore-prod`·`monitoring` 네임스페이스만 허용하며, GKE는 `vetcore-prod` 네임스페이스의 `SecretStore`(Workload Identity)를 사용합니다.
  - **`mysqld_exporter` 최소 권한 원칙**: 앱 쓰기 계정(`vetcore_app`) 재사용을 금지하고 읽기 전용 계정(`PROCESS`, `REPLICATION CLIENT`, `SELECT ON performance_schema.*`)을 `vetcore-db-exporter`로 분리 주입합니다. (GCP 모니터링은 `Cloud Monitoring`을 단독 사용하므로 GKE에는 `mysqld_exporter`·`Prometheus`·`Grafana`를 배포하지 않습니다.)
- **포트 격리 및 외부 라우팅 제한**:
  - **Internal ALB + CloudFront VPC Origins 단일 진입 및 포트 격리**: AWS ALB는 프라이빗 서브넷 전용 내부 로드밸런서(`scheme: internal`)로 배치되어 외부 인터넷에서 직접 접근할 수 없으며, 오직 CloudFront VPC Origins를 통해서만 연결됩니다(비밀 헤더 검증 불필요).
  - Route 53 DR 헬스체크(`/dr-health`)를 포함한 모든 외부 인입 트래픽은 CloudFront를 경유해 Nginx WEB(80) 포트로만 안전하게 인입됩니다. Nginx WEB이 `/dr-health`를 WAS(`vetcore-was:8080`)로 프록시하고 Spring Security는 이 경로만 `permitAll`합니다.
  - **헬스체크 전용 도메인(`health-aws`) 및 `Forwarded-Proto` 처리**: Ingress는 `host:` 조건 없는 기본 규칙으로 두어 서비스·헬스체크 호스트를 단일 규칙으로 수용하며, Nginx도 `/dr-health` 요청 Host를 제한하지 않습니다. Route 53 헬스체크가 `<배포>.cloudfront.net`으로 호출하면 CloudFront ➔ ALB 구간 TLS/Host 불일치로 `502`가 발생하므로, 헬스체크 대상은 **`health-aws.<도메인>/dr-health` 고정 레코드**(서울 ACM 및 `us-east-1` CloudFront ACM SAN 모두 포함)로 분리합니다. 내부 ALB는 서울 ACM 기반 HTTPS `443` 단독 종단(`bespin-core.cloud`) + CloudFront VPC Origin `https-only`로만 운영하며, `nginx.conf`에서 `$http_x_forwarded_proto`를 사용하는 이유는 ALB가 전달한 `X-Forwarded-Proto`(`https`) 값을 그대로 WAS에 넘기기 위함입니다.
  - Spring Boot WAS의 비즈니스 포트(8080)는 클러스터 내부(WEB ➔ WAS)에서만 통신하며 외부에 직접 노출하지 않습니다.
  - WAS Actuator 관리 포트(8081)는 K8s 내부 프로브(Liveness/Readiness) 및 `monitoring` 네임스페이스 **`Prometheus Agent`**의 `/actuator/prometheus` 스크랩 전용이므로 외부 노출을 원천 차단하며, **K8s `NetworkPolicy`로 `:8081` 인바운드를 `monitoring` 네임스페이스의 Prometheus Agent 파드로만 제한**합니다 (EKS `vpc-cni` NetworkPolicy 활성화 확인 필수).

## A8. DR 규칙 (Pilot Light)

- **DR 모델**: 평시 GCP GKE는 시스템 노드풀만 상시 가동(Argo CD, ESO 경량 상주; 모니터링은 GCP `Cloud Monitoring` 단독 사용으로 GKE 내 Grafana·VictoriaMetrics·Prometheus 미배치)하며, `overlays/gcp-prod`의 앱 워크로드는 **`replicas: 0` 상태로 형상만 동기화**합니다. 단, **주 1회 Pilot Light 점검 CronJob**(`cronjob-pilotlight-check.yaml`: 이미지 풀링·시크릿 주입·파드 기동 검증, Cloud Monitoring 8일 미성공 알람 연계)을 통해 DR 무결성을 사전 확인합니다.
- **Argo CD 토폴로지**:
  - AWS EKS 및 GCP GKE 각각에 **독립 Argo CD 클러스터를 설치**하여 AWS 리전 다운 시에도 GKE 배포 제어권을 유지합니다 (App-of-Apps 패턴 적용).
- **Route 53 2-헬스체크 수동 전환 및 CloudFront 1차 점검 페이지 (`Q39`)**:
  - **Primary 및 장애 1차 노출**: 내부 ALB는 CloudFront VPC Origins(`https-only`)로만 연결하며, 백엔드/ALB 장애(`500/502/503/504`) 시 Route 53이 90초 후 GCP로 자동 우회하지 않고 CloudFront `CustomErrorResponses`가 즉시 S3 정적 점검 페이지(`503`)를 노출합니다.
  - **헬스체크 2분할 (`Q39`)**: (1) **알람용**(`health-aws.<도메인>/dr-health`, HTTPS, 30초×3회)은 레코드 미부착으로 `CloudWatch ➔ SNS ➔ Slack` 경보만 보냅니다. (2) **전환용**은 Primary 레코드에 부착하되 평소 `disabled = true`(자동 전환 차단)로 두고, DR 확정 시 지휘(①)가 `invert_healthcheck = true`로 반전해 GCP LB로 수동 전환합니다.
  - **CloudFront 무결성 규칙**: `/dr-health` 전용 Cache Behavior에 `Managed-CachingDisabled`를 필수 적용하며, `500/502/503/504 ➔ 503` S3 점검 페이지는 허용하되 `5xx ➔ 2xx` 변환 Custom Error Response는 전면 금지합니다.
  - **Secondary (GCP LB)**: **헬스체크를 절대 걸지 않습니다** (공지 페이지 오판 회귀 방지).
- **승인 후 수동 전환 절차**:
  - 지휘(①)가 DR 전환 선언 시 **RDS SG 인바운드 차단**을 주 차단선으로 먼저 적용해 쓰기를 원천 차단합니다(EKS가 살아 있어 AWS WAS 파드까지 내려야 하는 경우에는 `overlays/aws-prod/scaledobject-was.yaml`에 `autoscaling.keda.sh/paused-replicas: "0"`을 적용해 KEDA와 `Rollout`을 0으로 중지). 이후 `DMS 지연 0 확인 ➔ Cloud SQL 승격` 순으로 진행한 뒤, 실행(④)이 `overlays/gcp-prod` `replicas 0 ➔ 2` PR 생성 ➔ 지휘(①) 승인·머지로 GKE 기동 ➔ GCP LB 백엔드를 GKE NEG로 전환 ➔ 지휘(①)가 전환용 헬스체크 반전(`invert_healthcheck`)으로 트래픽을 전환합니다.

## A9. 비용 규칙 (FinOps)

- 평시 GKE 클러스터의 앱 워크로드는 `replicas: 0`을 엄격히 유지하여 불필요한 노드 프로비저닝 과금을 원천 차단합니다.
- 개발용/사용자용 웹 환경을 분리하지 않고 단일 EKS 운영 네임스페이스(`vetcore-prod`)로 일원화하여 클러스터 및 운영 환경 중복 비용을 방어합니다.

## A10. AI 권한 (3단계)

- **① 항상 하기**: 매니페스트 전체 블록 유지(생략 주석 금지), 매니페스트 변경 시 영향받는 클러스터(EKS/GKE)와 네임스페이스 요약 작성.
- **② 먼저 묻기 (사전 승인)**:
  - `overlays/aws-prod/`, `overlays/gcp-prod/` 매니페스트 변경.
  - `base/` 공통 Deployment, Service, ExternalSecret 스펙 변경.
  - `platform/` 클러스터 공통 도구 설정 변경.
  - `argocd/` Application 대상 경로 및 동기화 옵션 변경.
- **③ 하지 않기 (사람 또는 CI 전용 도구가 직접 수행)**:
  - `kubectl apply/delete/edit`, `helm` 직접 실행 (로컬 제외).
  - 이미지 태그 갱신 PR 생성 및 커밋 조작 (CI 자동화 전용 GitHub App의 고유 영역).
  - `main` 직접 push, `git push --force`.
  - 평문 시크릿 매니페스트 커밋.

## A11. 작업 후 확인 (DoD 체크리스트)

AI는 작업 범위에 해당하는 검사를 반드시 수행하고 결과를 요약 보고합니다:
- K8s 매니페스트 구문 검증: 변경된 오버레이마다 Datree CRD 카탈로그를 참조한 `kubeconform` 통과:
  ```bash
  kustomize build overlays/<오버레이이름> | kubeconform -strict -summary \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
  ```
- QoS 검증: Pod 매니페스트에 `resources.requests` 및 `limits`가 CPU/Memory 누락 없이 명시됨을 확인.
- 포트 격리 검증: 외부 Ingress/LB에 8080/8081이 연결되지 않고 Nginx WEB(80)만 연결됨을 확인.

## A12. 참고 문서

- `app` 레포 루트: `CONTRIBUTING.md`
- Notion: 아키텍처 결정 레코드(ADR), DR 페일오버 런북, 거버넌스 가이드라인, 네이밍·태그 규칙
- GitHub Projects: `CORE-Final`

---

# gitops 레포

## B2. gitops 레포 세부 기술 표준

- **Kustomize 디렉토리 토폴로지**:
```text
bespin-CORE/gitops/
├── AGENTS.md / CLAUDE.md                     # CLAUDE.md는 `@AGENTS.md` 한 줄
├── CONFIG_AND_SECRET_SPEC.md                 # ConfigMap·Secret 키 이름·출처 명세서 (SSOT, 값 금지)
├── README.md
├── .github/workflows/validate.yml            # PR: kustomize build | kubeconform -strict (A11)
├── base/                                     # 앱 공통 매니페스트 (클라우드 중립 코어; AZ 분산·Graceful Shutdown 포함)
│   ├── namespace.yaml                        # vetcore-prod 네임스페이스
│   ├── kustomization.yaml
│   ├── web/{deployment,service}.yaml         # Nginx WEB (/healthz:80, ClusterIP: 80)
│   └── was/{configmap,deployment,service}.yaml # WAS (8081 프로브, ClusterIP: 8080만)
├── overlays/
│   ├── aws-prod/                             # EKS 운영 환경 (vetcore-prod)
│   │   ├── kustomization.yaml                # ECR 이미지, 참조용 Deployment/vetcore-was replicas 0
│   │   ├── ingress.yaml                      # AWS LBC 내부 ALB (group.name: vetcore, internal, HTTPS 443, host 미지정)
│   │   ├── pdb.yaml                          # PodDisruptionBudget (minAvailable: 1)
│   │   ├── rollout-was.yaml                  # Argo Rollouts (workloadRef Canary 25→50→100%)
│   │   ├── service-was-canary.yaml           # WAS Canary 검증 전용 Service
│   │   ├── analysistemplate-was.yaml         # VictoriaMetrics 5xx 자동 롤백
│   │   ├── scaledobject-{web,was}.yaml       # KEDA 반응형 스케일러 (Nginx 요청 수 / Rollout CPU)
│   │   ├── externalsecret.yaml               # AWS ESO ExternalSecret (ClusterSecretStore 참조: db-app, mail, redis)
│   │   ├── podmonitor-{web,was}.yaml         # 스크랩 대상 정의 (WEB 사이드카 / WAS :8081)
│   │   ├── networkpolicy-was.yaml            # :8080←WEB, :8081←monitoring Prometheus Agent 제한
│   │   ├── patch-web-exporter.yaml           # WEB 사이드카 nginx-prometheus-exporter 패치
│   │   ├── serviceaccount-db-backup.yaml     # vetcore-db-backup (Pod Identity db_backup)
│   │   └── cronjob-db-failback-restore.yaml  # 복귀 때 1회 GCS→새 RDS 복원 (suspend: true)
│   └── gcp-prod/                             # GKE DR 대기 (vetcore-prod, 평시 replicas: 0)
│       ├── kustomization.yaml                # AR 이미지(같은 SHA), replicas 0
│       ├── configmap-patch.yaml              # gcp-prod 프로필·SQL never·메일/스케줄러 true 패치
│       ├── patch-disable-redis.yaml          # Redis Secret 및 환경변수 제거 패치
│       ├── service-neg-patch.yaml            # WEB 독립형 NEG, WAS sessionAffinity ClientIP
│       ├── secretstore.yaml                  # GCP Secret Manager SecretStore (Workload Identity)
│       ├── externalsecret.yaml               # GCP ESO ExternalSecret
│       ├── serviceaccount-db-backup.yaml     # 복귀 덤프용 KSA (Workload Identity)
│       ├── cronjob-db-failback-dump.yaml     # 복귀 때 1회 Cloud SQL→GCS 덤프 (suspend: true)
│       └── cronjob-pilotlight-check.yaml     # 주 1회 Pilot Light 점검 CronJob
├── platform/                                 # 클러스터 공통 도구 (AWS: ng-system / DaemonSet은 Exists)
│   ├── aws/
│   │   ├── argocd/{values,ingress}.yaml      # B안 운영 ALB(server.insecure: true, argocd.ops.bespin-core.cloud)
│   │   ├── lbc/values.yaml                    # defaultTags 11개
│   │   ├── eso/{values,clustersecretstore}.yaml
│   │   ├── karpenter/{values,nodepool,ec2nodeclass}.yaml
│   │   ├── keda/values.yaml
│   │   ├── argo-rollouts/values.yaml
│   │   ├── victoria-metrics/{values,storageclass-gp3}.yaml # VictoriaMetrics·vmalert·Alertmanager(gp3 PVC)
│   │   ├── prometheus-agent/values.yaml      # 지표 수집(ng-system) + node-exporter(Exists)
│   │   ├── grafana/{values,ingress,externalsecret}.yaml + dashboards/ # B안 grafana.ops.bespin-core.cloud(운영 내부 ALB)
│   │   ├── fluent-bit/values.yaml            # 앱 파드(vetcore-prod) stdout ➔ CloudWatch Logs(14~30일, Exists)
│   │   └── mysqld-exporter/{values,externalsecret}.yaml # .my.cnf 템플릿 마운트
│   └── gcp/
│       ├── argocd/values.yaml                # GKE Argo CD (AWS 장애 시 배포 제어권 유지)
│       └── eso/values.yaml                   # Workload Identity SA 어노테이션 (vetcore-prod-eso)
└── argocd/
    ├── eks/{root,platform-aws,vetcore-aws-prod}.yaml # App-of-Apps
    └── gke/{root,platform-gcp,vetcore-gcp-prod}.yaml
```

- **platform 설치 방식, `sync-wave` 및 관제 스택 연동**:
  - `argocd/*/platform-*.yaml`은 Helm 차트 저장소·버전을 고정하고 `values`는 Multi-Source(`$values/platform/<cloud>/<도구>/values.yaml`)로 참조합니다. `argocd` 자체는 관리 EC2에서 최초 1회 Helm 설치 후 `root.yaml`을 적용합니다.
  - `sync-wave`로 `argocd·eso(+ClusterSecretStore)·lbc·karpenter ➔ nodepool/ec2nodeclass(SkipDryRunOnMissingResource=true) ➔ keda·argo-rollouts·victoria-metrics·prometheus-agent·grafana·fluent-bit·mysqld-exporter ➔ vetcore-aws-prod` 순서를 보장합니다.
  - `Prometheus Agent`가 WAS/WEB/exporter 지표를 수집해 `VictoriaMetrics`(`gp3` PVC, `ng-system`)로 `remote_write`하고 `vmalert + Alertmanager` ➔ Slack(`#vetcore-alerts`)으로 발송합니다. Grafana는 `monitoring` Pod Identity(`ap-northeast-2`·`us-east-1` CloudWatch 읽기 전용)를 연결하고 `GF_USERS_ALLOW_SIGN_UP=false`·`admin` ESO 주입·개인 `Viewer`·내부 ALB(임시 도메인)를 적용합니다. `node-exporter`·`aws-for-fluent-bit`(`fluent_bit` Pod Identity, CW Logs 14~30일)는 `tolerations: Exists`로 전 노드에, 나머지 관제 파드는 `ng-system`에 배치하며 `mysqld-exporter`는 ESO `.my.cnf` 마운트를 씁니다.
  - `nodeSelector: node-role: app`은 Karpenter `NodePool`과 `ng-system` Taint 검증 확인 후 `overlays/aws-prod`에 추가합니다.
- **정기 백업 및 페일백 1회 덤프·복원**:
  - 평시 백업은 RDS·Cloud SQL 자동 백업 + PITR로 운영하며 **정기 덤프 CronJob은 두지 않습니다**.
  - AWS 복귀(페일백) 직전에만 `cronjob-db-failback-dump.yaml`(Cloud SQL ➔ GCS)과 `cronjob-db-failback-restore.yaml`(GCS ➔ 새 RDS)을 런북 절차에 따라 1회 수동 기동합니다(평시 `suspend: true`).

- **Ingress 배치 및 단일 운영 도메인 라우팅**:
  - **`base/` 배치 금지**: GKE는 독립형 NEG를 쓰고 Ingress를 쓰지 않으므로 `ingress.yaml`은 `overlays/aws-prod/`에만 둡니다(`base/` 배치 시 GKE 불필요 LB 생성 충돌).
  - **내부 ALB·CloudFront 접속**: `overlays/aws-prod/ingress.yaml` 단일 Ingress(`group.name: vetcore`, `scheme: internal`, `security-groups`)로 내부 ALB 1대를 생성해 CloudFront VPC Origin 트래픽을 처리합니다.

- **KEDA ScaledObject 배치 및 DR 격리**:
  - **`base/` 배치 금지**: `platform/gcp`에 KEDA CRD가 없으므로 `base/` 배치 시 GKE Argo CD가 Sync Failed로 실패하고 평시 `replicas: 0` 원칙이 깨집니다. `overlays/aws-prod/` 전용으로 격리합니다.
  - **Argo CD Diff 충돌 및 Replicas 덮어쓰기 방어**: AWS EKS 환경에서 HPA/KEDA의 동적 스케일링으로 변경된 `spec.replicas`를 Argo CD가 Git의 기본값으로 강제 롤백하지 않도록 `argocd/eks/vetcore-aws-prod.yaml`에 `RespectIgnoreDifferences=true`와 `ignoreDifferences`(`/spec/replicas` 대상 `Deployment`, `Rollout`)를 함께 적용하며, `overlays/aws-prod/kustomization.yaml`에서 참조용 `Deployment/vetcore-was`는 `replicas: 0`으로 고정해 `Rollout/vetcore-was`와 중복 기동되지 않게 합니다.
    ```yaml
spec:
  syncPolicy:
    syncOptions:
      - RespectIgnoreDifferences=true
  ignoreDifferences:
    - group: apps
      kind: Deployment
      jsonPointers:
        - /spec/replicas
    - group: argoproj.io
      kind: Rollout
      jsonPointers:
        - /spec/replicas
    ```
  - **WAS 파드 비율 기반 Canary 배포 규격 (`WEB Rolling + WAS Canary`)**: `ALB ➔ WEB(Nginx:80) ➔ WAS(8080)` 2-Tier 및 포트 격리 원칙을 유지하기 위해, `WEB`은 `Deployment` Rolling Update를 유지하고 `overlays/aws-prod`의 `WAS`만 `Argo Rollouts`(파드 비율 기반 `setWeight` + `VictoriaMetrics` `:8081` `5xx` `analysistemplate-was.yaml` 자동 롤백)를 적용합니다. `Nginx`가 호출하는 `vetcore-was` Service(`selector: app=vetcore-was`)는 `Rollout`의 `stableService`로 지정하지 않아야 구·신버전 파드에 비율대로 트래픽이 분산되며, 단독 검증용 `vetcore-was-canary`만 `canaryService`로 연결합니다. `base/was/deployment.yaml`은 GKE 동기화 보호를 위해 수정하지 않으며, `scaledobject-was.yaml`의 `scaleTargetRef`는 `argoproj.io/v1alpha1` `kind: Rollout`으로 지정합니다. 피크 최대치 긴급 배포에 대비해 RDS(`db.m6i.large`, 파드당 HikariCP `10`, 최대 13파드 = 130커넥션)·`NodePool.limits`에 여유 버퍼를 둡니다(`maxSurge: "25%"`).
  - **KEDA 반응형 스케일링 & Karpenter 가드레일 연계**: `overlays/aws-prod`의 `ScaledObject`는 고정 `Cron`(매월 1일 예시 스케줄)을 두지 않고 `CPU`(WAS)와 `VictoriaMetrics` Nginx 요청 수(WEB) 반응형 트리거를 사용하며(사전 예열이 필요할 때만 실제 오픈 일정에 맞춰 일시 추가), `stabilizationWindowSeconds`와 `maxReplicaCount`(단일 RDS `max_connections`·vCPU 역산 상한)를 명시합니다. `platform/aws`의 Karpenter `NodePool`은 `m6i` 주력(최소 `8 GiB` RAM, `t3`·`4 GiB` 제외), `spec.limits`, 기본 `disruption.budgets` `nodes: "10%"`, `consolidateAfter: 3m` 및 `EC2NodeClass` IMDSv2 강제·AMI 버전 별칭 고정을 함께 적용합니다.
  - **KEDA 메트릭 트리거 지표 출처**: Nginx 요청 수 기반 트리거는 VPN 단절에 영향받지 않고 KEDA Pod Identity 추가 권한(`CloudWatch`)도 불필요하도록 EKS 클러스터 내부 **`VictoriaMetrics` (`Prometheus Agent` 수집)**의 Nginx `stub_status` 메트릭 엔드포인트를 단일 연동원으로 사용합니다.

- **GCP DR 환경 (`overlays/gcp-prod`) 세부 규격**:
  - **평시 `replicas: 0` 고정**: DR 전환 전까지 앱 워크로드를 0대로 유지하여 노드 프로비저닝 과금을 원천 차단합니다.
  - **격리 이미지 레지스트리 (Artifact Registry)**: AWS 전면 장애 시 GKE가 ECR에서 이미지를 풀할 수 없으므로, `overlays/gcp-prod/kustomization.yaml`의 `images:` 설정을 통해 GCP Artifact Registry 주소(`asia-northeast3-docker.pkg.dev/<프로젝트ID>/vetcore/was`, `web`)로 오버라이드합니다 (동일 SHA 7자리 태그 + Digest 고정).
  - **Valkey/Redis 의존성 완전 제거 (ExternalSecret & 환경변수)**: GCP Standby에는 Valkey가 없으므로, Kustomize 패치를 통해 Redis 관련 ExternalSecret 항목과 애플리케이션 환경변수(`SPRING_DATA_REDIS_HOST` 등)를 완전히 제거하여 GCP ESO 동기화 실패 및 WAS 기동 충돌을 방지합니다.
  - **ConfigMap 패치 (`overlays/gcp-prod/configmap-patch.yaml`)**: `SPRING_PROFILES_ACTIVE=gcp-prod`(`vetcore.session.mode=memory` 고정), `SPRING_SQL_INIT_MODE=never`, `VETCORE_SCHEDULING_ENABLED=true`, `VETCORE_MAIL_ENABLED=true`로 고정합니다(평시 `replicas: 0`·주 1회 점검 시 시크릿 검증, 부하 테스트 시만 `false`; `AWS WAS 0 ➔ RDS SG 차단 ➔ DMS 지연 0 ➔ 승격 ➔ GKE 기동` 순으로 `PENDING` 대기분 인계·중복 1회 허용). 상세 키는 `CONFIG_AND_SECRET_SPEC.md` 참조.
  - **서비스 도메인 변경 시 메일 ConfigMap 연동** (`app/docs/operations/domain-change.md` 연동):
    - `VETCORE_MAIL_ENABLED=true` 환경에서는 `base/was/configmap.yaml`(및 필요 시 오버레이 패치)의 `VETCORE_MAIL_BASE_URL`을 **`https://<환경별_공개도메인>`**(AWS 운영 기준 `https://bespin-core.cloud`)으로 일치시켜 반영하고 모든 WAS 파드를 재시작합니다. (`http://` 지정 시 `localhost`/`127.0.0.1` 외에는 기동 실패)
    - `VETCORE_MAIL_DOMAIN`은 비워 두어(`""`) 기준 URL 호스트가 자동 도출되게 두며, 기존 도메인에서 신규 도메인 이전 시 인증(24시간)·재설정(30분) 링크 만료 전까지 기존 도메인 리다이렉트를 최소 24시간 유지합니다.
  - **세션 어피니티 정책**: 인메모리 세션 전환에 따라 GCP 외부 LB(쿠키 기반 세션 어피니티 ➔ WEB Service NEG 연동)와 WAS Service(`sessionAffinity: ClientIP`)를 병행 적용하며, 전환 후 재로그인이 필요합니다 (알려진 제약).

- **운영 최초 배포 스키마 초기화 절차**:
  - `overlays/aws-prod`의 기본 Deployment는 `SPRING_SQL_INIT_MODE=never`로 안전하게 유지합니다.
  - 최초 프로비저닝 시 1회에 한해 스키마 초기화 동시 실행 충돌을 방지하기 위해 GitOps 매니페스트에서 **replicas를 1로 축소**하고 `SPRING_SQL_INIT_MODE=always` 패치를 적용하여 Argo CD 동기화로 DB 스키마(`schema.sql`/`data.sql`)를 생성한 후, 정상 완료 확인 즉시 replicas를 정상 복원하고 `never`로 원복합니다 (담당: ⑤·④).
  - RDS 스키마가 생성된 이후에 GCP DMS 복제 태스크가 시작되어야 하므로 **'GitOps 1회 초기화 완료 ➔ DMS 복제 기동'**의 선후 관계를 엄수합니다.

- **프로브(Probe) 규격**:
  - **WAS Liveness**: `httpGet /actuator/health/liveness`, port `8081` (DB 확인 제외)
  - **WAS Readiness**: `httpGet /actuator/health/readiness`, port `8081` (DB 확인 포함)  
    *(app 레포 인계 사항: Spring Boot 기본 readiness 그룹에는 DB 헬스체크가 포함되지 않으므로, app 레포 `application.properties`에 `management.endpoint.health.group.readiness.include=readinessState,db` 설정이 필수 반영되어야 함)*
  - **WEB Probe**: `httpGet /healthz`, port `80` (Nginx 자체 200 응답)
  - **Service 포트 표준**: K8s 프로브 및 클러스터 내부 `Prometheus Agent` 메트릭 스크랩(`NetworkPolicy`로 `:8081` 접근을 `monitoring` 네임스페이스로 제한)은 Pod 엔드포인트(`8081`)에 직접 접근하므로, `service-was.yaml`에는 비즈니스 포트인 **`8080`만 노출**하고 8081은 Service 포트에서 제외합니다.
