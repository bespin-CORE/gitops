# `platform/aws/fluent-bit`

- **담당:** 모니터링
- **설치:** `bootstrap-eks.sh` (Helm `eks/aws-for-fluent-bit` **0.2.1**, `monitoring`)
- **인증:** Pod Identity `monitoring/aws-for-fluent-bit` → `vetcore-aws-prod-sec-app-iam-fluentbit`

앱 파드의 표준 출력 로그를 CloudWatch Logs 로 보냅니다.

## 설정 (`values.yaml`)

| 항목 | 값 | 이유 |
| --- | --- | --- |
| 보낼 곳 | `/aws/eks/vetcore-aws-prod-pri-app-eks/application` | infra `modules/aws/eks` 가 미리 만든 로그 그룹 (보관 30일) |
| 스트림 접두사 | `eks-` | |
| `autoCreateGroup` | `false` | 권한이 그 로그 그룹 하나에 쓰기뿐이라 새로 만들 수 없음 |
| 필터 | `vetcore-prod` 네임스페이스만 | 시스템 로그는 비용 때문에 보내지 않음 |
| 배치 | **모든 노드** (`tolerations: Exists`) | DaemonSet 이라 시스템·앱 노드 모두 |
| firehose / kinesis / elasticsearch | 끔 | |

## 확인

```bash
kubectl get ds -n monitoring aws-for-fluent-bit         # DESIRED = 노드 수
kubectl logs -n monitoring ds/aws-for-fluent-bit --since=10m | grep -iE 'error|denied'
aws logs tail /aws/eks/vetcore-aws-prod-pri-app-eks/application --since 10m
```

## 주의

- infra 의 로그 그룹 이름이나 보관 기간을 바꾸면 여기 `logGroupName` 도 같이 바꿉니다.
- 다른 네임스페이스 로그도 필요하면 `additionalFilters` 의 정규식을 넓힙니다. 로그 양만큼 비용이 늘어납니다.
- `values.yaml` 주석의 역할 이름(`iam-fluent-bit`)은 오타이고, 실제 이름은 `iam-fluentbit` 입니다.
