<!--
제목: 커밋 메시지 형식 (예: deploy(aws-prod): petclinic 이미지 a1b2c3d)
public 레포입니다. 계정 ID·ARN·엔드포인트·IP·키·Notion URL은 적지 않습니다.
-->

> ⚠️ Argo CD가 `main`을 자동 동기화합니다. **머지 = 배포**입니다. 머지 시점을 팀 채널에 알립니다.

## 요약
<!-- 1~3줄 -->

Closes #

## 변경 유형
- [ ] 이미지 버전 갱신
- [ ] 설정 변경 (replicas, 리소스, 환경변수)
- [ ] 새 리소스 추가
- [ ] Argo CD 설정
- [ ] DR 관련 (GCP 오버레이, replicas 0 ↔ N)

## 배포 대상
| 클러스터 (오버레이) | 바뀌는 것 |
|---|---|
| AWS `aws-prod` / GCP `gcp-prod` | |

## 변경 내용
-

## 검증
- [ ] 바꾼 오버레이마다 `kustomize build overlays/<이름> | kubeconform -strict -summary` 통과
- [ ] 이미지 태그는 커밋 SHA (ECR·Artifact Registry 같은 SHA)
- [ ] 머지 후 확인 계획: Argo CD Synced·Healthy, 헬스체크 응답

## 위험도 · 롤백
- 위험도: 낮음 / 중간 / 높음
- 롤백 방법: <!-- 기본: 이 PR revert → 자동 동기화 -->

## 체크리스트
- [ ] 평문 시크릿 없음
- [ ] 8081 관리 포트를 Ingress·외부 Service로 열지 않음
- [ ] 기본값이 붙은 접속 정보를 `aws-prod`·`gcp-prod`에서 환경변수로 덮어씀
- [ ] `kubectl` 직접 변경과 겹치지 않음 (Argo CD만 배포)

## 리뷰어에게
