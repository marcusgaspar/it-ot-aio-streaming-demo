"""Offline regressions for the normal idle baseline and real MQTT acknowledgement parsing."""

from datetime import datetime, timezone
import unittest
from unittest.mock import MagicMock, Mock, patch

from tools import validate_environment as validation


class EdgeValidationTests(unittest.TestCase):
    def test_idle_load_generator_is_valid_but_active_load_is_not(self):
        deployment = {"metadata": {"name": "loadgen", "generation": 2},
                      "spec": {"replicas": 0}, "status": {"observedGeneration": 2}}
        validation.ready_workloads([deployment], ("loadgen",))
        deployment["spec"]["replicas"] = 1
        deployment["status"]["readyReplicas"] = 1
        with self.assertRaisesRegex(validation.CheckFailure, "0 replicas"):
            validation.ready_workloads([deployment], ("loadgen",))

    def test_missing_workloads_or_unreconciled_generation_are_not_green(self):
        with self.assertRaises(validation.CheckFailure):
            validation.ready_workloads([])
        deployment = {"metadata": {"name": "lkv-svc", "generation": 3},
                      "spec": {"replicas": 1}, "status": {"readyReplicas": 1, "observedGeneration": 2}}
        with self.assertRaisesRegex(validation.CheckFailure, "geracao"):
            validation.ready_workloads([deployment])

    def test_running_but_unready_pod_fails_and_completed_job_is_allowed(self):
        completed = {"metadata": {"name": "job"}, "status": {"phase": "Succeeded"}}
        validation.ready_pods([completed])
        unready = {"metadata": {"name": "app"}, "status": {"phase": "Running", "conditions": []}}
        with self.assertRaisesRegex(validation.CheckFailure, "app"):
            validation.ready_pods([completed, unready])
        with self.assertRaises(validation.CheckFailure):
            validation.ready_pods([])

    def test_fragmented_successful_mqtt_connack_is_read_completely(self):
        stream = Mock()
        stream.recv.side_effect = [b"\x20", b"\x03", b"\x00", b"\x00\x00"]
        self.assertIn("Success", validation.mqtt_connack(stream))

    def test_mqtt_authentication_rejection_and_early_eof_fail(self):
        for chunks in ([b"\x20", b"\x03", b"\x00\x87\x00"], [b""]):
            with self.subTest(chunks=chunks):
                stream = Mock()
                stream.recv.side_effect = chunks
                with self.assertRaises(validation.CheckFailure):
                    validation.mqtt_connack(stream)

    def test_service_lb_requires_expected_port_and_real_ingress_ip(self):
        config = validation.Config({"AIO_NODE_IP": "10.50.1.4"})
        service = {"metadata": {"name": "lst-ext"},
                   "spec": {"type": "LoadBalancer", "ports": [{"port": 8883}]},
                   "status": {"loadBalancer": {"ingress": [{"ip": "10.50.1.4"}]}}}
        self.assertEqual(validation.load_balancer(config, service, 8883), "lst-ext")
        service["status"]["loadBalancer"]["ingress"] = []
        with self.assertRaisesRegex(validation.CheckFailure, "ServiceLB"):
            validation.load_balancer(config, service, 8883)

    def test_freshness_enforces_threshold_future_time_and_timezone(self):
        now = datetime(2026, 12, 9, 12, 0, tzinfo=timezone.utc)
        validation.fresh("2026-12-09T11:58:00Z", 120, now)
        for timestamp in ("2026-12-09T11:57:59Z", "2026-12-09T12:00:06Z", "2026-12-09T12:00:00"):
            with self.subTest(timestamp=timestamp):
                with self.assertRaises(validation.CheckFailure):
                    validation.fresh(timestamp, 120, now)

    def test_kusto_hundred_nanosecond_timestamps_are_normalized_for_python_310(self):
        parsed = validation.instant("2026-12-09T12:00:00.1234567Z")
        self.assertEqual(parsed.microsecond, 123456)
        self.assertEqual(validation.instant("2026-12-09T12:00:00.1Z").microsecond, 100000)

    def test_port_forward_is_terminated_when_probe_fails(self):
        process = Mock()
        process.poll.return_value = None

        def start_process(*args, **kwargs):
            kwargs["stdout"].write("Forwarding from 127.0.0.1:41234 -> 8080\n")
            kwargs["stdout"].flush()
            return process

        with patch.object(validation.subprocess, "Popen", side_effect=start_process):
            with self.assertRaisesRegex(validation.CheckFailure, "backend failure"):
                with validation.forward(validation.Config({"KUBECONFIG_FILE": "test-kubeconfig"}), "demo", "lkv-api", 80) as port:
                    self.assertEqual(port, 41234)
                    raise validation.CheckFailure("backend failure")
        process.terminate.assert_called_once()
        process.wait.assert_called_once_with(timeout=5)

    def test_http_probe_never_sends_credentials_to_an_external_url(self):
        with patch.object(validation, "HTTPConnection") as connection:
            with self.assertRaisesRegex(validation.CheckFailure, "loopback"):
                validation.http(validation.Config({}), "http://unrelated.invalid/api",
                                {"Ocp-Apim-Subscription-Key": "test-key"})
        connection.assert_not_called()

    def test_http_probe_does_not_follow_redirects_or_use_system_proxies(self):
        client = Mock()
        response = MagicMock()
        response.__enter__.return_value = response
        response.status = 302
        response.read.return_value = b""
        client.getresponse.return_value = response
        with patch.object(validation, "HTTPConnection", return_value=client) as connection:
            status, _ = validation.http(validation.Config({}, timeout=9), "http://127.0.0.1:41234/lkv",
                                        {"Ocp-Apim-Subscription-Key": "test-key"})
        self.assertEqual(status, 302)
        connection.assert_called_once_with("127.0.0.1", 41234, timeout=9)
        client.request.assert_called_once_with("GET", "/lkv", headers={"Ocp-Apim-Subscription-Key": "test-key"})
        client.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
