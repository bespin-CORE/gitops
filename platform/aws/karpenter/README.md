# `platform/aws/karpenter`

- **담당:** EKS
- **설치:** `bootstrap-eks.sh` (Helm `oci://public.ecr.aws/karpenter/karpenter` **1.15.3**, `kube-system`) → `ec2nodeclass.yaml` → `nodepool.yaml`
- **인증:** Pod Identity `kube-system/karpenter` → `vetcore-aws-prod-sec-app-iam-karpenter`

앱 파드가 Pending 이 되면 **앱 노드를 띄우고**, 비면 **줄이는** 컨트롤러입니다. 시스템 노드(`ng-system`)는 Terraform 관리형 노드 그룹이고, 앱 노드는 전부 Karpenter 가 만듭니다.

## 만드는 것

| 파일 | 리소스 | 내용 |
| --- | --- | --- |
| `values.yaml` | 컨트롤러 | replicas 2, 시스템 노드 배치, `interruptionQueue` 설정 |
| `ec2nodeclass.yaml` | EC2NodeClass `vetcore-app` | **어떻게** 띄울지: AMI, 역할, 서브넷·SG, 디스크, IMDS, 태그 |
| `nodepool.yaml` | NodePool `vetcore-app` | **무엇을 얼마나**: 인스턴스 타입, 한도, 축소 정책 |

## EC2NodeClass `vetcore-app`

| 항목 | 값 |
| --- | --- |
| AMI | `al2023@v20261119` 고정 (`@latest` 금지, 올릴 때 PR) |
| 노드 역할 | `vetcore-aws-prod-sec-app-iam-karpenter-node` (infra `modules/aws/iam`) |
| 서브넷·SG | 태그 `karpenter.sh/discovery: vetcore-aws-prod-pri-app-eks` 로 찾음 |
| 디스크 | gp3 40Gi, 암호화 |
| IMDS | v2 강제, hop limit 2 |
| 태그 | `Name: vetcore-aws-prod-pri-app-ec2-app` + 공통 11개 (`tier: app`) |

## NodePool `vetcore-app`

| 항목 | 값 | 뜻 |
| --- | --- | --- |
| 라벨 | `node-role: app` | |
| 타입 | `c6i` 계열 `large`(2 vCPU / 4 GiB)·`xlarge`(4 vCPU / 8 GiB) · on-demand · amd64 | CPU:메모리 1:2로 WAS(750m / 1536Mi) 비율에 맞춤. 평시는 large, 확장 시 xlarge에 WAS 최대 4개를 묶음. 2xlarge 이상은 장애 범위 때문에 제외 |
| 한도 | CPU 32 / 메모리 128Gi | 넘으면 더 안 띄움 (`c6i.xlarge` 최대 8대, CPU 기준) |
| 축소 | `WhenEmptyOrUnderutilized`, 3분 후 | 비거나 덜 쓰는 노드를 합침 |
| 축소 속도 | `Empty` 100% / `Underutilized`·`Drifted` 10% | 빈 노드는 즉시, 사용 중·드리프트 노드는 점진 교체 |
| 수명 · Drain 상한 | `expireAfter: 720h` (30일) / `terminationGracePeriod: 1h` | 오래된 노드 교체 + Drain 교착 강제 상한 |

## 외부와의 약속 (infra)

| 값 | 만드는 곳 |
| --- | --- |
| SQS `vetcore-aws-prod-sec-app-sqs-karpenter` (`settings.interruptionQueue`) | `modules/aws/eks` (EventBridge 규칙 4개가 넣음) |
| 노드 역할 + Access Entry `EC2_LINUX` | `modules/aws/iam`, `modules/aws/eks` |
| 앱 서브넷 `karpenter.sh/discovery` 태그 | `modules/aws/vpc` |
| 클러스터 SG `karpenter.sh/discovery` 태그 | `modules/aws/eks` |

## 확인

```bash
kubectl get nodepool,ec2nodeclass                     # READY True
kubectl get nodeclaim -o wide                         # 타입·AZ·Ready
kubectl get nodes -L node-role,karpenter.sh/nodepool,topology.kubernetes.io/zone
kubectl logs -n kube-system deploy/karpenter --since=30m | grep -iE 'error|denied'
```

## 노드 끄고 켜기 (밤 비용 절감)

> NodePool 만 지우면 노드가 바로 안 지워집니다. **nodeclaim 을 직접 지웁니다.** 그리고 Karpenter 컨트롤러가 시스템 노드에 있으므로, **시스템 노드는 Karpenter 노드가 다 지워진 뒤에** 내립니다.

**끄기**
1. `kubectl delete nodeclaim --all`. PDB 때문에 막히면 Argo 자동 동기화 끄기 → KEDA pause → 앱 replicas 0
2. `kubectl get nodeclaim` 이 비었는지 확인
3. infra `eks_ng_system_enabled = false` apply (시스템 노드 0)
4. infra `vpc_enable_nat = false` apply

**켜기**
1. infra `vpc_enable_nat = true`, `eks_ng_system_enabled = true` apply
2. `kubectl apply -f platform/aws/karpenter/nodepool.yaml` (지웠다면)
3. Argo 동기화·KEDA 원복

## 주의

- 순서를 거꾸로 하면(시스템 노드 먼저) Karpenter 가 사라져 앱 노드 EC2 가 고아로 남고 계속 과금됩니다.
- 한도(CPU 32)는 KEDA 최대 파드 수(WAS 10 + WEB 6)와 RDS 연결 수(`HIKARI_MAX_POOL_SIZE=20`, 최대 10파드 기준 약 200 커넥션)를 고려한 값입니다. 바꿀 때 같이 봅니다.
