"""Exercise alert expressions from the Grafana values with Prometheus fixtures."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import yaml


def one_sample(labels, value):
    return {"labels": labels, "value": value}


def series(metric, labels, values):
    selector = ",".join(f'{key}="{value}"' for key, value in labels.items())
    return {"series": f"{metric}{{{selector}}}", "values": values}


values = yaml.safe_load(Path(__file__).with_name("cloudfront-alerting-values.yaml").read_text())
rules = {
    rule["uid"]: rule
    for group in values["alerting"]["vetcore-cloudfront.yaml"]["groups"]
    for rule in group["rules"]
}
tests = []


def fixture(slug, inputs, expected, at="5m"):
    rule = rules[f"vetcore-{slug}-gitops"]
    tests.append({
        "name": slug,
        "interval": "1m",
        "input_series": inputs,
        "promql_expr_test": [{
            "expr": rule["data"][0]["model"]["expr"],
            "eval_time": at,
            "exp_samples": expected,
        }],
    })


http = "http_server_requests_seconds_count"
was = {"namespace": "vetcore-prod", "pod": "vetcore-was-fixture"}
fixture("was-5xx", [], [])
fixture("was-5xx", [series(http, {**was, "status": "200"}, "0+0x5")], [one_sample("{}", 0)])
fixture("was-5xx", [series(http, {**was, "status": "200"}, "0+10x5")], [one_sample("{}", 0)])
fixture("was-5xx", [
    series(http, {**was, "status": "200"}, "0+19x5"),
    series(http, {**was, "status": "503"}, "0+1x5"),
    series(http, {**was, "pod": "vetcore-web-fixture", "status": "503"}, "0+999x5"),
    series(http, {**was, "namespace": "other", "status": "503"}, "0+999x5"),
], [one_sample("{}", 5)])

ksm = {"job": "kube-state-metrics"}
pod = {"namespace": "monitoring", "pod": "fixture", "uid": "p1"}
pod_labels = '{namespace="monitoring",pod="fixture",uid="p1"}'
pending = "kube_pod_status_phase"
fixture("pod-pending", [
    series(pending, {**ksm, **pod, "phase": "Pending", "instance": "a"}, "1+0x5"),
    series(pending, {**ksm, **pod, "phase": "Pending", "instance": "b"}, "1+0x5"),
], [one_sample(pod_labels, 1)])
restarts = "kube_pod_container_status_restarts_total"
fixture("pod-restarts", [
    series(restarts, {**ksm, **pod, "container": "a", "instance": "a"}, "0+0x11 1 2 3 3"),
    series(restarts, {**ksm, **pod, "container": "a", "instance": "b"}, "0+0x11 1 2 3 3"),
], [one_sample(pod_labels, 3)], at="15m")
fixture("node-not-ready", [
    series("kube_node_status_condition", {**ksm, "node": "n", "condition": "Ready", "status": "false"}, "0+0x5"),
    series("kube_node_status_condition", {**ksm, "node": "n", "condition": "Ready", "status": "unknown"}, "1+0x5"),
], [one_sample('{node="n"}', 1)])

# 노드 실제 사용률: 규칙 UID는 이전 이름(node-requests-*)을 유지하지만 node-exporter 지표로 계산합니다.
# instance(IP:포트)가 아니라 nodename이 node 라벨로 나와야 Slack의 "대상"에 노드 이름이 표시됩니다.
node_exporter = {"job": "node-exporter", "instance": "10.0.0.1:9100"}
other_node = {**node_exporter, "instance": "10.0.0.2:9100"}
other_job = {**node_exporter, "job": "other"}
uname = [
    series("node_uname_info", {**node_exporter, "nodename": "node-a"}, "1+0x10"),
    series("node_uname_info", {**other_node, "nodename": "node-b"}, "1+0x10"),
]
cpu_seconds = "node_cpu_seconds_total"
# idle이 1분에 60초 늘면 사용률 0%입니다. node-a는 두 코어가 각각 90%·80%로 평균 85%(임계값 초과),
# node-b는 두 코어 모두 25%로 정상입니다. 코어별 값을 합산하거나 노드끼리 섞으면 실패합니다.
# user 모드와 다른 job의 시계열은 계산에서 빠져야 합니다.
fixture("node-requests-cpu", uname + [
    series(cpu_seconds, {**node_exporter, "cpu": "0", "mode": "idle"}, "0+6x10"),
    series(cpu_seconds, {**node_exporter, "cpu": "1", "mode": "idle"}, "0+12x10"),
    series(cpu_seconds, {**node_exporter, "cpu": "0", "mode": "user"}, "0+54x10"),
    series(cpu_seconds, {**other_node, "cpu": "0", "mode": "idle"}, "0+45x10"),
    series(cpu_seconds, {**other_node, "cpu": "1", "mode": "idle"}, "0+45x10"),
    series(cpu_seconds, {**other_job, "cpu": "2", "mode": "idle"}, "0+60x10"),
], [one_sample('{node="node-a"}', 85), one_sample('{node="node-b"}', 25)], at="10m")
# node-a는 4000 중 500만 남아 87.5%(임계값 초과), node-b는 절반이 남아 50%로 정상입니다.
fixture("node-requests-memory", uname + [
    series("node_memory_MemTotal_bytes", node_exporter, "4000+0x10"),
    series("node_memory_MemAvailable_bytes", node_exporter, "500+0x10"),
    series("node_memory_MemTotal_bytes", other_node, "4000+0x10"),
    series("node_memory_MemAvailable_bytes", other_node, "2000+0x10"),
    series("node_memory_MemAvailable_bytes", other_job, "4000+0x10"),
], [one_sample('{node="node-a"}', 87.5), one_sample('{node="node-b"}', 50)])
# 지표가 없으면 0%가 아니라 빈 결과여야 Grafana가 No Data로 구분합니다.
fixture("node-requests-cpu", [], [])
fixture("node-requests-memory", [], [])

rollout = {**ksm, "namespace": "vetcore-prod", "rollout": "vetcore-was"}
rollout_labels = '{namespace="vetcore-prod",rollout="vetcore-was"}'
for phase, abort, observed, expected in [
    (0, None, 2, [one_sample(rollout_labels, 0)]),
    (1, None, 2, [one_sample(rollout_labels, 1)]),
    (0, 1, 2, [one_sample(rollout_labels, 1)]),
    (1, 1, 1, []),
]:
    samples = [
        series("vetcore_rollout_generation", rollout, "2+0x5"),
        series("vetcore_rollout_observed_generation", rollout, f"{observed}+0x5"),
        series("vetcore_rollout_phase", {**rollout, "phase": "Degraded"}, f"{phase}+0x5"),
    ]
    if abort is not None:
        samples.append(series("vetcore_rollout_abort", rollout, f"{abort}+0x5"))
    fixture("rollout-unhealthy", samples, expected)

mysql = {"namespace": "monitoring", "service": "mysqld-exporter-prometheus-mysql-exporter"}
fixture("mysql-down", [], [])
fixture("mysql-down", [
    series("mysql_up", mysql, "0+0x5"),
    series("mysql_up", {**mysql, "service": "other"}, "1+0x5"),
], [one_sample("{}", 0)])
connections = "mysql_global_status_threads_connected"
fixture("mysql-connections", [
    series(connections, {**mysql, "instance": "a"}, "500+0x5"),
    series(connections, {**mysql, "instance": "b"}, "500+0x5"),
    series(connections, {**mysql, "service": "other"}, "1000+0x5"),
], [one_sample("{}", 500)])

with TemporaryDirectory() as work_dir:
    fixture_file = Path(work_dir) / "alerts.yaml"
    fixture_file.write_text(yaml.safe_dump({"tests": tests}))
    subprocess.run(["promtool", "test", "rules", str(fixture_file)], check=True)
