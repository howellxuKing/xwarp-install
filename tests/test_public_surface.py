import json
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import gateway
import public_surface
from public_surface import (
    REGISTER_PAGE, commit_fields, env_with_public_listen, evaluate_probe,
    hide_panel_subscribe, listen_ports, listener_ready, loopback_upstream, patch_caddy,
)
from upgrade import upgrade_spec


def redirect_only():
    return {"apps": {"http": {"http_port": 80, "servers": {"srv0": {
        "listen": [":80"],
        "routes": [{"match": [{"host": ["aa.xwarp.me"]}], "handle": [{
            "handler": "static_response",
            "headers": {"Location": ["https://{http.request.host}:50240{http.request.uri}"]},
            "status_code": 301,
        }]}],
    }}}}}


def camouflage_on_443():
    config = redirect_only()
    config["apps"]["http"]["servers"]["srv1"] = {
        "listen": [":443"],
        "routes": [{"handle": [{"handler": "file_server", "root": "/tpdata/web/", "index_names": ["index.html"]}]}],
        "automatic_https": {"disable": True},
    }
    return config


class PublicSurfaceTests(unittest.TestCase):
    def test_caddy_redirect_to_panel_port_gains_443_without_moving(self):
        original = redirect_only()
        patched = patch_caddy(original, "aa.xwarp.me", "/tpdata/web/")
        srv0 = patched["apps"]["http"]["servers"]["srv0"]
        self.assertEqual(srv0["listen"], [":80"])
        self.assertEqual(srv0["routes"], original["apps"]["http"]["servers"]["srv0"]["routes"])
        self.assertIn(":50240", json.dumps(srv0))
        public = patched["apps"]["http"]["servers"]["srv_public"]
        self.assertEqual(public["listen"], [":443"])
        encoded = json.dumps(public)
        for path in ("/api/auth/health", "/api/auth/register", "/api/auth/setting",
                     "/api/auth/subscribe/*", "/api/auth/generateCaptcha", "/api/image/logo", "/register"):
            self.assertIn(path, encoded)
        self.assertIn("127.0.0.1:8083", encoded)
        self.assertNotIn("127.0.0.1:8081", encoded)
        self.assertNotIn("trojan-panel-ui", encoded)
        self.assertNotIn("0.0.0.0", encoded)
        self.assertEqual(patch_caddy(patched, "aa.xwarp.me"), patched)

    def test_existing_443_camouflage_keeps_its_listen_and_root(self):
        original = camouflage_on_443()
        patched = patch_caddy(original, "aa.xwarp.me")
        servers = patched["apps"]["http"]["servers"]
        self.assertNotIn("srv_public", servers)
        self.assertEqual(servers["srv1"]["listen"], [":443"])
        self.assertEqual(servers["srv0"]["listen"], [":80"])
        self.assertIn(":50240", json.dumps(servers["srv0"]))
        routes = servers["srv1"]["routes"]
        self.assertEqual(routes[-1]["handle"][0]["root"], "/tpdata/web/")
        self.assertEqual(routes[0]["handle"][0]["upstreams"][0]["dial"], "127.0.0.1:8083")
        self.assertNotIn("trojan-panel-ui", json.dumps(routes))

    def test_panel_subscribe_hide_keeps_the_saved_port_and_admin_upstream(self):
        original = "server {\n    listen       50240 ssl;\n    listen [::]:50240 ssl;\n    location /api {\n        proxy_pass http://127.0.0.1:8081;\n    }\n}\n"
        hidden = hide_panel_subscribe(original)
        self.assertEqual(listen_ports(hidden), {50240})
        self.assertIn("proxy_pass http://127.0.0.1:8081", hidden)
        self.assertIn("location ^~ /api/auth/subscribe/ { return 404; }", hidden)
        self.assertEqual(hide_panel_subscribe(hidden), hidden)
        self.assertNotIn("listen 443", hidden)
        generated = gateway.render(dict(panel_path="/", panel_domain="aa.xwarp.me", subscription_domain="aa.xwarp.me",
                                        panel_port=50240, subscription_port=443, certificate="/cert/test.crt",
                                        private_key="/cert/test.key", entry_key_enabled=False))
        self.assertEqual(hide_panel_subscribe(generated), generated)

    def test_origin_is_committed_only_for_a_ready_allowlist_and_keeps_the_panel(self):
        saved = {"panel_port": 50240, "panel_path": "/p-0123456789abcdef/", "panel_domain": "aa.xwarp.me",
                 "subscription_port": 18443, "subscription_base": "", "certificate": "/cert/test.crt",
                 "entry_key_enabled": True, "knock_enabled": False}
        updated = commit_fields(saved, "aa.xwarp.me")
        self.assertEqual(updated["panel_port"], 50240)
        self.assertEqual(updated["panel_path"], saved["panel_path"])
        self.assertEqual(updated["certificate"], "/cert/test.crt")
        self.assertTrue(updated["entry_key_enabled"])
        self.assertEqual(updated["subscription_base"], "https://aa.xwarp.me")
        self.assertEqual(updated["subscription_port"], 443)
        self.assertNotIn(":50240", updated["subscription_base"])
        self.assertNotIn(":443", updated["subscription_base"])
        with self.assertRaises(ValueError):
            commit_fields({"panel_port": 443}, "aa.xwarp.me")
        ready = {
            "GET /api/auth/health": (204, ""),
            "GET /api/auth/setting": (200, '{"captchaEnable":0}'),
            "POST /api/auth/login": (404, ""),
            "GET /api/auth/generateCaptcha": (200, "{}"),
            "GET /api/image/logo": (404, ""),
            "GET /register": (200, REGISTER_PAGE),
            "GET /": (200, "ordinary website"),
        }
        self.assertTrue(evaluate_probe(ready, 50240))
        ready["POST /api/auth/login"] = (200, "")
        self.assertFalse(evaluate_probe(ready, 50240))
        ready["POST /api/auth/login"] = (404, "")
        ready["GET /register"] = (200, '<html><script>window.__XWARP_BASE__="/"</script></html>')
        self.assertFalse(evaluate_probe(ready, 50240))
        ready["GET /register"] = (200, REGISTER_PAGE + ":50240")
        self.assertFalse(evaluate_probe(ready, 50240))
        ready["GET /api/auth/health"] = (502, "")
        self.assertFalse(evaluate_probe(ready, 50240))

    def test_public_listener_stays_on_loopback_and_is_not_published(self):
        env = env_with_public_listen(["server_port=8081", "mariadb_pas=secret", "XWARP_PUBLIC_BIND=0.0.0.0"])
        self.assertEqual(env, ["server_port=8081", "mariadb_pas=secret", "XWARP_PUBLIC_LISTEN=1", "XWARP_PUBLIC_BIND=127.0.0.1"])
        self.assertNotIn("XWARP_SUBSCRIPTION_BASE_URL", " ".join(env))
        self.assertNotIn("8083", " ".join(env))
        self.assertEqual(env_with_public_listen(env), env)
        with self.assertRaises(ValueError):
            loopback_upstream("0.0.0.0:8083")
        with self.assertRaises(ValueError):
            loopback_upstream("127.0.0.1:8081")
        snapshot = dict(Name="/trojan-panel", Image="sha256:" + "a" * 64, HostConfig=dict(NetworkMode="host", PortBindings={"8083/tcp": [{"HostPort": "8083"}]}),
                        Config=dict(Env=["server_port=8081", "FIXTURE=secret"], Entrypoint=["/bin/app"], Cmd=["start"]), Mounts=[])
        plan = upgrade_spec(snapshot, "example/backend@sha256:" + "b" * 64, dict(Entrypoint=["/bin/app"], Cmd=["start"]))
        self.assertIn("XWARP_PUBLIC_LISTEN=1", plan)
        self.assertIn("XWARP_PUBLIC_BIND=127.0.0.1", plan)
        self.assertIn("FIXTURE=secret", plan)
        self.assertNotIn("--publish", plan)
        self.assertNotIn("-p", plan)
        self.assertEqual(snapshot["Config"]["Env"], ["server_port=8081", "FIXTURE=secret"])
        self.assertNotIn("iptables", Path(public_surface.__file__).read_text())
        self.assertNotIn("registerQuota", REGISTER_PAGE)
        self.assertNotIn("type=\"password\"", REGISTER_PAGE)
        self.assertNotIn("__XWARP_BASE__", REGISTER_PAGE)
        self.assertNotIn("50240", REGISTER_PAGE)
        for path in ("/api/auth/register", "/api/auth/setting", "/api/auth/generateCaptcha"):
            self.assertIn(path, REGISTER_PAGE)

    def test_missing_public_listener_does_not_count_as_ready(self):
        self.assertFalse(listener_ready("127.0.0.1:59999", timeout=0.2))

    def test_caddy_frontend_does_not_bind_443_in_nginx(self):
        rendered = gateway.render(dict(panel_path="/", panel_domain="aa.xwarp.me", subscription_domain="aa.xwarp.me",
                                       panel_port=50240, subscription_port=443, certificate="/cert/test.crt",
                                       private_key="/cert/test.key", entry_key_enabled=False, public_frontend="caddy"))
        self.assertEqual(listen_ports(rendered), {50240})
        self.assertIn("/api/auth/subscribe/ { return 404; }", rendered)
        self.assertIn("127.0.0.1:8081", rendered)
        self.assertNotIn("127.0.0.1:8083", rendered)

    def test_gateway_generation_leaves_the_origin_empty(self):
        with tempfile.TemporaryDirectory() as directory:
            state, output = Path(directory) / "gateway.json", Path(directory) / "default.conf"
            args = ["gateway.py", "--panel-domain", "aa.xwarp.me", "--certificate", "/cert/test.crt",
                    "--private-key", "/cert/test.key", "--panel-port", "50240", "--state", str(state),
                    "--output", str(output), "--simple-panel"]
            with patch("sys.argv", args), patch("certificates.matched_pair"):
                gateway.main()
            saved = json.loads(state.read_text())
            self.assertEqual(saved["panel_port"], 50240)
            self.assertEqual(saved["subscription_base"], "")
            self.assertEqual(saved["subscription_port"], 443)


class ProbeClientTests(unittest.TestCase):
    def test_probe_reads_the_allowlist_from_the_local_socket(self):
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def respond(self, status, body):
                payload = body.encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            def do_GET(self):
                if self.path == "/api/auth/health":
                    self.respond(204, "")
                elif self.path == "/api/auth/setting":
                    self.respond(200, '{"captchaEnable":1}')
                elif self.path == "/api/auth/generateCaptcha":
                    self.respond(200, "{}")
                elif self.path == "/register":
                    self.respond(200, REGISTER_PAGE)
                elif self.path == "/":
                    self.respond(200, "ordinary website")
                else:
                    self.respond(404, "")
            def do_POST(self):
                self.respond(404, "")
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(directory / "key.pem"),
                            "-out", str(directory / "cert.pem"), "-days", "1", "-subj", "/CN=aa.xwarp.me"],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(directory / "cert.pem", directory / "key.pem")
            server.socket = context.wrap_socket(server.socket, server_side=True)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                responses = public_surface.probe_public("aa.xwarp.me", connect_host="127.0.0.1", public_port=port, timeout=5)
            finally:
                server.shutdown()
                server.server_close()
        self.assertTrue(evaluate_probe(responses, 50240))


class NginxTemplateTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("docker"), "Docker required")
    def test_public_443_template_passes_nginx_validation(self):
        rendered = gateway.render(dict(panel_path="/", panel_domain="aa.xwarp.me", subscription_domain="aa.xwarp.me",
                                       panel_port=50240, subscription_port=443, certificate="/cert/aa.xwarp.me.crt",
                                       private_key="/cert/aa.xwarp.me.key", entry_key_enabled=False))
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            (directory / "nginx").mkdir()
            (directory / "cert").mkdir()
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(directory / "cert/aa.xwarp.me.key"),
                            "-out", str(directory / "cert/aa.xwarp.me.crt"), "-days", "1", "-subj", "/CN=aa.xwarp.me"],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            (directory / "nginx/default.conf").write_text(rendered.replace("/cert/", "/cert/"))
            completed = subprocess.run(["docker", "run", "--rm", "--network", "none",
                                        "-v", str(directory / "nginx") + ":/etc/nginx/conf.d:ro",
                                        "-v", str(directory / "cert") + ":/cert:ro",
                                        "nginx:1.30.5-alpine", "nginx", "-t"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())


if __name__ == "__main__":
    unittest.main()
