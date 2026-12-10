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

for resource, unit, allocated, requested in [("cpu", "core", 10, 9), ("memory", "byte", 1000, 900)]:
    node_resource = {**ksm, "resource": resource, "unit": unit, "node": "n"}
    fixture(f"node-requests-{resource}", [
        series("kube_node_status_allocatable", node_resource, f"{allocated}+0x5"),
        series("kube_pod_container_resource_requests",
               {**node_resource, **pod, "container": "c"}, f"{requested}+0x5"),
        series(pending, {**ksm, **pod, "phase": "Running"}, "1+0x5"),
        series("kube_pod_container_resource_requests",
               {**node_resource, **pod, "uid": "old", "container": "c"}, f"{requested}+0x5"),
        series(pending, {**ksm, **pod, "uid": "old", "phase": "Succeeded"}, "1+0x5"),
    ], [one_sample('{node="n"}', 90)])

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
