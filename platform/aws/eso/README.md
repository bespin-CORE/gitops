# `platform/aws/eso`

- **담당:** EKS
- **설치:** `bootstrap-eks.sh` (Helm `external-secrets/external-secrets` **2.15.0**, `external-secrets`) → `clustersecretstore.yaml` 적용
- **인증:** Pod Identity `external-secrets/external-secrets` → `vetcore-aws-prod-sec-app-iam-eso`

AWS Secrets Manager 값을 쿠버네티스 Secret 으로 옮겨 줍니다. Git 에는 **어떤 키를 가져올지**만 있고 값은 없습니다.

## 만드는 것

| 파일 | 내용 |
| --- | --- |
| `values.yaml` | CRD 설치(`installCRDs`), SA `external-secrets`, 컨트롤러·webhook·certController 모두 시스템 노드 |
| `clustersecretstore.yaml` | ClusterSecretStore `aws-secretsmanager` (서울). **`vetcore-prod`, `monitoring` 네임스페이스만** 사용 가능 |

## 이 스토어를 쓰는 ExternalSecret

| Secrets Manager 키 | → Secret | 네임스페이스 | 정의 위치 |
| --- | --- | --- | --- |
| `vetcore/prod/db/app` | `vetcore-db-app` | vetcore-prod | `overlays/aws-prod/externalsecret.yaml` |
| `vetcore/prod/mail` | `vetcore-mail` | vetcore-prod | 〃 |
| `vetcore/prod/redis` | `vetcore-redis` | vetcore-prod | 〃 |
| `vetcore/prod/grafana` | `vetcore-grafana-admin` | monitoring | `platform/aws/grafana/externalsecret.yaml` |
| `vetcore/prod/db/exporter` | `vetcore-db-exporter` (`.my.cnf`) | monitoring | `platform/aws/mysqld-exporter/externalsecret.yaml` |

JSON 키 이름은 루트 `CONFIG_AND_SECRET_SPEC.md` 를 따릅니다. 갱신 주기는 모두 1시간입니다.

## 권한 범위

infra 의 ESO 정책은 이름이 `vetcore/prod/*` 로 시작하는 시크릿의 `GetSecretValue`·`DescribeSecret` 만 허용합니다 (`eks_eso_secret_prefixes`). 다른 이름으로 만들면 `AccessDenied` 가 납니다. 팀은 KMS 고객 키를 쓰지 않아 `kms:Decrypt` 는 없습니다.

## 확인

```bash
kubectl get clustersecretstore aws-secretsmanager          # STATUS Valid
kubectl get externalsecret -A                              # SecretSynced
kubectl describe externalsecret <이름> -n <네임스페이스>     # 실패 이유
```

## 주의

- 새 네임스페이스에서 쓰려면 `clustersecretstore.yaml` 의 `conditions` 에 추가해야 합니다.
- Secrets Manager 값을 바꿔도 최대 1시간 뒤 반영되고, 파드는 **재시작해야** 새 값을 읽습니다 (`envFrom`).
- 바로 반영: `kubectl annotate externalsecret <이름> -n <ns> force-sync=$(date +%s) --overwrite`
