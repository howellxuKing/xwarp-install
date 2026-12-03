#!/usr/bin/env python3
"""Serve registration and subscription on HTTPS 443 without moving the admin panel.

The panel stays on its saved port and keeps proxying to the admin API. Port 443
proxies only the public allowlist to the loopback listener and serves /register
plus the camouflage site. subscription_base is written only after that port
answers the allowlist, so new links are not pointed at 443 early.
"""
import argparse
import copy
import http.client
import json
import os
import re
import socket
import ssl
from pathlib import Path

from gateway import domain, port, safe_path, write_private


PUBLIC_UPSTREAM = "127.0.0.1:8083"
PUBLIC_BIND = "XWARP_PUBLIC_BIND=127.0.0.1"
PUBLIC_LISTEN = "XWARP_PUBLIC_LISTEN=1"
REGISTER_PAGE_MARKER = 'id="xwarp-register"'
LISTEN = re.compile(r"(?m)^\s*listen\s+(?:\[::\]:)?(\d+)\b")
LEGACY_API = re.compile(r"(?m)^(?P<indent>\s*)location\s+/api\s*\{")
SUBSCRIBE_HIDDEN = re.compile(r"location\s+\^~\s+/api/auth/subscribe/\s*\{[^}]*return\s+404\s*;", re.S)


REGISTER_PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Register</title>
<style>
body { margin: 0; font-family: sans-serif; background: #2d3a4b; color: #eee; }
main { max-width: 32rem; margin: 0 auto; padding: 4rem 1.5rem 2rem; }
h1 { font-size: 1.6rem; text-align: center; }
p, label { line-height: 1.6; }
label { display: block; margin: 0 0 1rem; }
input[type=text] { width: 100%; box-sizing: border-box; padding: .7rem; }
button { display: block; width: 100%; margin: 0 0 1rem; padding: .8rem; }
img { display: block; margin-top: .4rem; cursor: pointer; background: #fff; }
dd { font-size: 1.25rem; font-weight: 600; overflow-wrap: anywhere; }
.error { color: #ffb4b4; }
</style>
</head>
<body>
<main id="xwarp-register">
  <form id="form">
    <h1>Create an account</h1>
    <p>Choose a username. The server generates the login password and shows it once. An administrator assigns quota and expiry later; registration does not grant either.</p>
    <label>Username
      <input id="username" name="username" type="text" autocomplete="username" minlength="6" maxlength="20" pattern="[A-Za-z0-9]+" required>
    </label>
    <div id="captcha-row" hidden>
      <label>Captcha
        <input id="captcha" name="captchaCode" type="text" autocomplete="off">
      </label>
      <img id="captcha-img" alt="Captcha" width="120" height="40">
    </div>
    <button type="submit" id="submit" disabled>Register</button>
    <p id="error" class="error" role="alert"></p>
  </form>
  <section id="result" hidden>
    <h1>Save your password</h1>
    <p>This password is shown once and is not stored for later display. An administrator manages it after this.</p>
    <dl>
      <dt>Username</dt><dd id="out-user"></dd>
      <dt>Password</dt><dd id="out-pass"></dd>
    </dl>
    <button type="button" id="copy">Copy username and password</button>
    <label><input id="saved" type="checkbox"> I have saved the username and password</label>
    <button type="button" id="done" disabled>Done</button>
    <p id="done-note" hidden>Saved in this browser session. Sign in with the address your administrator gave you. Quota and expiry stay unset until an administrator assigns them.</p>
  </section>
</main>
<script>
(function () {
  var form = document.getElementById("form");
  var result = document.getElementById("result");
  var captchaRow = document.getElementById("captcha-row");
  var captchaImg = document.getElementById("captcha-img");
  var captchaInput = document.getElementById("captcha");
  var error = document.getElementById("error");
  var submit = document.getElementById("submit");
  var captchaId = "";
  var captchaOn = false;
  function unwrap(body) {
    if (body && body.code === 20000 && Object.prototype.hasOwnProperty.call(body, "data")) return body.data;
    throw new Error((body && (body.message || body.msg)) || "Request failed");
  }
  function request(method, path, payload) {
    return fetch(path, {
      method: method,
      credentials: "same-origin",
      headers: {"Accept": "application/json", "Content-Type": "application/json"},
      body: payload === undefined ? undefined : JSON.stringify(payload)
    }).then(function (response) {
      return response.json().catch(function () { return {}; }).then(function (body) {
        if (!response.ok) throw new Error((body && (body.message || body.msg)) || "Request failed");
        return unwrap(body);
      });
    });
  }
  function showError(exc) { error.textContent = exc && exc.message ? exc.message : "Request failed"; }
  function loadCaptcha() {
    return request("GET", "/api/auth/generateCaptcha").then(function (data) {
      captchaId = data.captchaId || "";
      var image = data.captchaImg || "";
      if (image && image.indexOf("data:") !== 0 && image.charAt(0) !== "/" && image.indexOf("http") !== 0) {
        image = "data:image/png;base64," + image;
      }
      captchaImg.src = image;
    });
  }
  request("GET", "/api/auth/setting").then(function (data) {
    if (data.registerEnable === 0 || data.registerEnable === false) {
      showError(new Error("Registration is closed."));
      return;
    }
    captchaOn = !!data.captchaEnable;
    captchaRow.hidden = !captchaOn;
    submit.disabled = false;
    if (captchaOn) return loadCaptcha();
  }).catch(showError);
  captchaImg.addEventListener("click", function () { loadCaptcha().catch(showError); });
  form.addEventListener("submit", function (event) {
    event.preventDefault();
    if (submit.disabled) return;
    error.textContent = "";
    var username = document.getElementById("username").value.trim();
    if (!/^[A-Za-z0-9]{6,20}$/.test(username) || username.toLowerCase().indexOf("admin") >= 0) {
      showError(new Error("Username must be 6 to 20 letters or digits and must not contain admin."));
      return;
    }
    var payload = {username: username};
    if (captchaOn) {
      payload.captchaId = captchaId;
      payload.captchaCode = captchaInput.value.trim();
    }
    submit.disabled = true;
    request("POST", "/api/auth/register", payload).then(function (data) {
      if (!data || !data.username || !data.initialPassword) throw new Error("Registration did not return a password.");
      document.getElementById("out-user").textContent = data.username;
      document.getElementById("out-pass").textContent = data.initialPassword;
      form.hidden = true;
      result.hidden = false;
    }).catch(function (exc) {
      submit.disabled = false;
      showError(exc);
      if (captchaOn) loadCaptcha().catch(showError);
    });
  });
  document.getElementById("copy").addEventListener("click", function () {
    var text = "Username: " + document.getElementById("out-user").textContent + "\\nPassword: " + document.getElementById("out-pass").textContent;
    if (navigator.clipboard && navigator.clipboard.writeText) navigator.clipboard.writeText(text).catch(function () {});
  });
  document.getElementById("saved").addEventListener("change", function (event) {
    document.getElementById("done").disabled = !event.target.checked;
  });
  document.getElementById("done").addEventListener("click", function () {
    if (document.getElementById("done").disabled) return;
    document.getElementById("out-pass").textContent = "";
    document.getElementById("done-note").hidden = false;
    document.getElementById("done").disabled = true;
  });
})();
</script>
</body>
</html>
"""


def loopback_upstream(value):
    text = str(value)
    if text.startswith("["):
        host, _, remainder = text[1:].partition("]")
        raw = remainder[1:] if remainder.startswith(":") else ""
    else:
        host, separator, raw = text.rpartition(":")
        if not separator:
            raise ValueError("Public upstream must be a loopback host and port")
    number = port(raw)
    if host not in ("127.0.0.1", "::1") or number in (443, 8081) or number < 1024:
        raise ValueError("Public upstream must be loopback and must not be 443 or the admin API")
    return "127.0.0.1:" + str(number) if host == "127.0.0.1" else "[::1]:" + str(number)


def env_with_public_listen(env):
    """Enable the loopback public API without publishing it or overriding the origin."""
    kept = [item for item in env if not item.startswith(("XWARP_PUBLIC_LISTEN=", "XWARP_PUBLIC_BIND=", "XWARP_PUBLIC_PORT="))]
    return kept + [PUBLIC_LISTEN, PUBLIC_BIND]


def install_register_page(path):
    path = Path(path)
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError("Refusing symbolic link for the registration page")
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + ".new")
    if temp.exists() or temp.is_symlink():
        raise ValueError("Registration page temp file already exists")
    fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            output.write(REGISTER_PAGE)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temp, path)
    finally:
        if temp.exists() or temp.is_symlink():
            temp.unlink()
    os.chmod(path, 0o644)


def nginx_method(path, method, proxy):
    return (
        "    location = " + path + " {\n"
        "        limit_except " + method + " { deny all; }\n"
        "        " + proxy + "\n"
        "    }"
    )


def nginx_public_server(server_name, certificate, private_key, upstream=PUBLIC_UPSTREAM, extra=""):
    """HTTPS 443 site: public allowlist, /register, and the camouflage root. No admin UI."""
    server_name = domain(server_name)
    certificate, private_key = safe_path(certificate), safe_path(private_key)
    upstream = loopback_upstream(upstream)
    proxy = (
        "proxy_set_header X-Real-IP $remote_addr;\n"
        "        proxy_set_header X-Forwarded-For $remote_addr;\n"
        "        proxy_set_header Host $host;\n"
        "        proxy_pass http://" + upstream + ";"
    )
    blocks = [
        nginx_method("/api/auth/health", "GET", proxy),
        nginx_method("/api/auth/register", "POST", proxy),
        nginx_method("/api/auth/setting", "GET", proxy),
        "    location ^~ /api/auth/subscribe/ {\n        limit_except GET { deny all; }\n        " + proxy + "\n    }",
        nginx_method("/api/auth/generateCaptcha", "GET", proxy),
        nginx_method("/api/auth/generateCaptcha/", "GET", proxy),
        nginx_method("/api/image/logo", "GET", proxy),
        "    location = /register {\n        default_type text/html;\n        alias /tpdata/web/register/index.html;\n    }",
        "    location = /register/ {\n        default_type text/html;\n        alias /tpdata/web/register/index.html;\n    }",
    ]
    if extra:
        blocks.append(extra.rstrip("\n"))
    blocks.append("    location ^~ /api/ { return 404; }")
    blocks.append("    location / { root /tpdata/web; index index.html; try_files $uri $uri/ =404; }")
    body = "\n".join(blocks)
    return (
        "server {\n"
        "    listen 443 ssl;\n"
        "    listen [::]:443 ssl;\n"
        "    server_name " + server_name + ";\n"
        "    access_log off;\n"
        "    error_log /dev/null crit;\n"
        "    server_tokens off;\n"
        '    add_header Referrer-Policy "no-referrer" always;\n'
        '    add_header X-Content-Type-Options "nosniff" always;\n'
        "    ssl_certificate " + certificate + ";\n"
        "    ssl_certificate_key " + private_key + ";\n"
        "    ssl_protocols TLSv1.2 TLSv1.3;\n"
        + body + "\n"
        "}\n"
    )


def listen_ports(text):
    return {int(value) for value in LISTEN.findall(text or "")}


def hide_panel_subscribe(text):
    """Return 404 for subscribe on a legacy panel file. Listen ports stay as they are."""
    if SUBSCRIBE_HIDDEN.search(text) or not LEGACY_API.search(text):
        return text
    def insert(match):
        indent = match.group("indent")
        return indent + "location ^~ /api/auth/subscribe/ { return 404; }\n\n" + match.group(0)
    return LEGACY_API.sub(insert, text, count=1)


def _listen_port(value):
    text = str(value).strip()
    if text.startswith("["):
        text = text.split("]")[-1]
    return port(text.rsplit(":", 1)[-1])


def _server_ports(server):
    return {_listen_port(item) for item in server.get("listen") or []}


def _public_routes(server_name, web_root, upstream, knock, camouflage=True):
    def match(method, paths):
        item = {"path": paths}
        if method:
            item["method"] = [method]
        if server_name:
            item["host"] = [server_name]
        return item
    def proxy(method, paths):
        return {
            "match": [match(method, paths)],
            "handle": [{"handler": "reverse_proxy", "upstreams": [{"dial": upstream}]}],
            "terminal": True,
        }
    routes = [
        proxy("GET", ["/api/auth/health"]),
        proxy("POST", ["/api/auth/register"]),
        proxy("GET", ["/api/auth/setting"]),
        proxy("GET", ["/api/auth/subscribe/*"]),
        proxy("GET", ["/api/auth/generateCaptcha", "/api/auth/generateCaptcha/"]),
        proxy("GET", ["/api/image/logo"]),
        {
            "match": [match(None, ["/register", "/register/"])],
            "handle": [
                {"handler": "rewrite", "uri": "/register/index.html"},
                {"handler": "file_server", "root": web_root, "index_names": ["index.html"]},
            ],
            "terminal": True,
        },
    ]
    if knock:
        routes.append({
            "match": [match(None, ["/_knock"])],
            "handle": [{"handler": "reverse_proxy", "upstreams": [{"dial": "127.0.0.1:8099"}]}],
            "terminal": True,
        })
    routes.append({
        "match": [match(None, ["/api", "/api/*"])],
        "handle": [{"handler": "static_response", "status_code": 404}],
        "terminal": True,
    })
    # Host-only match, same shape as the existing camouflage site. Earlier terminal
    # routes already handled the allowlist, /register, and every other /api path.
    if camouflage:
        routes.append({
            "match": [{"host": [server_name]}] if server_name else [],
            "handle": [{"handler": "file_server", "root": web_root, "index_names": ["index.html", "index.htm"]}],
            "terminal": True,
        })
    return routes


def _disable_auto_https(server):
    updated = copy.deepcopy(server)
    updated["automatic_https"] = {"disable": True}
    return updated


def patch_caddy(config, server_name, web_root="/tpdata/web", upstream=PUBLIC_UPSTREAM, knock=False):
    """Add the 443 allowlist. Existing listen addresses and port-80 redirects stay put."""
    server_name = domain(server_name)
    upstream = loopback_upstream(upstream)
    web_root = str(web_root).rstrip("/") or "/tpdata/web"
    if not web_root.startswith("/"):
        raise ValueError("Caddy web root must be absolute")
    updated = copy.deepcopy(config)
    try:
        servers = updated["apps"]["http"]["servers"]
    except (KeyError, TypeError) as error:
        raise ValueError("Caddy config has no HTTP servers") from error
    if not isinstance(servers, dict) or not servers:
        raise ValueError("Caddy config has no HTTP servers")
    for server in servers.values():
        if 443 in _server_ports(server) and upstream in json.dumps(server.get("routes", [])):
            return updated
    owner = next((name for name, server in servers.items() if 443 in _server_ports(server)), None)
    routes = _public_routes(server_name, web_root, upstream, knock, camouflage=owner is None)
    if owner:
        current = servers[owner]
        # Keep the existing site at /. The allowlist and /register are inserted in front of it.
        current["routes"] = routes + list(current.get("routes") or [])
        current["automatic_https"] = {"disable": True}
        policies = current.setdefault("tls_connection_policies", [{"match": {"sni": [server_name]}}])
        for policy in policies:
            match = policy.setdefault("match", {})
            sni = match.setdefault("sni", [])
            if server_name not in sni:
                sni.append(server_name)
    else:
        servers["srv_public"] = {
            "listen": [":443"],
            "routes": routes,
            "tls_connection_policies": [{"match": {"sni": [server_name]}}],
            "automatic_https": {"disable": True},
        }
    for name, server in list(servers.items()):
        if 443 not in _server_ports(server):
            servers[name] = _disable_auto_https(server)
    return updated


def commit_fields(config, server_name, panel_port_value=None, panel_path=None):
    """Set the public origin. Existing panel port, path, and secrets are preserved."""
    origin = "https://" + domain(server_name)
    updated = dict(config)
    if panel_port_value is not None and "panel_port" not in updated:
        updated["panel_port"] = port(panel_port_value)
    if panel_path and "panel_path" not in updated:
        updated["panel_path"] = panel_path
    if int(updated.get("panel_port") or 0) == 443:
        raise ValueError("Panel port is 443; subscription_base was not written")
    updated["subscription_base"] = origin
    updated["subscription_port"] = 443
    if updated["subscription_base"] != origin or ":443" in origin or "/" in origin.split("://", 1)[-1]:
        raise ValueError("Public origin must be https://domain with no port and no path")
    return updated


def listener_ready(upstream=PUBLIC_UPSTREAM, timeout=3):
    """True when the loopback public API answers health. Does not open a host port."""
    upstream = loopback_upstream(upstream)
    if upstream.startswith("["):
        host, raw = "::1", upstream.rsplit(":", 1)[-1]
    else:
        host, _, raw = upstream.rpartition(":")
    connection = http.client.HTTPConnection(host, int(raw), timeout=timeout)
    try:
        connection.request("GET", "/api/auth/health")
        return connection.getresponse().status == 204
    except (OSError, http.client.HTTPException, socket.timeout):
        return False
    finally:
        connection.close()


def evaluate_probe(responses, panel_port_value=None):
    """True only when 443 served the allowlist, the register page, and not the admin UI."""
    required = {
        "GET /api/auth/health": 204,
        "GET /api/auth/setting": 200,
        "POST /api/auth/login": 404,
        "GET /api/auth/generateCaptcha": 200,
        "GET /register": 200,
        "GET /": 200,
    }
    for key, expected in required.items():
        status, _ = responses.get(key, (0, ""))
        if status != expected:
            return False
    setting = responses["GET /api/auth/setting"][1]
    register = responses["GET /register"][1]
    root = responses["GET /"][1]
    if "captchaEnable" not in setting:
        return False
    if REGISTER_PAGE_MARKER not in register or "__XWARP_BASE__" in register or "trojan-panel-ui" in register:
        return False
    if panel_port_value and ":" + str(port(panel_port_value)) in register:
        return False
    if "__XWARP_BASE__" in root or "trojan-panel-ui" in root:
        return False
    logo = responses.get("GET /api/image/logo", (404, ""))[0]
    if logo >= 500:
        return False
    return True


def probe_public(server_name, connect_host="127.0.0.1", public_port=443, timeout=5):
    server_name = domain(server_name)
    context = ssl._create_unverified_context()
    checks = [
        ("GET", "/api/auth/health", None),
        ("GET", "/api/auth/setting", None),
        ("POST", "/api/auth/login", b"{}"),
        ("GET", "/api/auth/generateCaptcha", None),
        ("GET", "/api/image/logo", None),
        ("GET", "/register", None),
        ("GET", "/", None),
    ]
    responses = {}
    for method, path, body in checks:
        connection = http.client.HTTPSConnection(server_name, public_port, timeout=timeout, context=context)
        raw = socket.create_connection((connect_host, public_port), timeout)
        try:
            connection.sock = context.wrap_socket(raw, server_hostname=server_name)
            headers = {"Host": server_name, "Accept": "*/*"}
            if body is not None:
                headers["Content-Type"] = "application/json"
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            payload = response.read(65536)
            responses[method + " " + path] = (response.status, payload.decode("utf-8", "replace"))
        finally:
            connection.close()
            raw.close()
    return responses


def _caddy_domain(config):
    found = []
    try:
        servers = config["apps"]["http"]["servers"].values()
    except (KeyError, TypeError, AttributeError):
        return None
    for server in servers:
        for route in server.get("routes") or []:
            for item in route.get("match") or []:
                for host in item.get("host") or []:
                    if host not in found:
                        found.append(host)
    if len(found) == 1:
        return found[0]
    return None


def _redirect_unchanged(before, after):
    """Listen addresses and redirect targets of every pre-existing server stay put."""
    old = before.get("apps", {}).get("http", {}).get("servers", {})
    new = after.get("apps", {}).get("http", {}).get("servers", {})
    for name, server in old.items():
        if name not in new:
            return False
        if server.get("listen") != new[name].get("listen"):
            return False
        if json.dumps(server.get("routes"), sort_keys=True) != json.dumps(new[name].get("routes"), sort_keys=True):
            # A server that already listened on 443 may gain routes in front.
            if 443 not in _server_ports(server):
                return False
    return True


def discover_domain(explicit, gateway_config, caddy_config, domain_file):
    if explicit:
        return domain(explicit)
    for key in ("subscription_domain", "panel_domain"):
        if gateway_config and gateway_config.get(key):
            return domain(gateway_config[key])
    found = _caddy_domain(caddy_config) if caddy_config else None
    if found:
        return domain(found)
    path = Path(domain_file)
    if path.is_file():
        line = path.read_text().strip().splitlines()
        if line and line[0] and line[0] != "custom_cert":
            return domain(line[0].strip())
    raise ValueError("Pass --domain; no domain is recorded in the gateway, Caddy, or domain file")


def discover_panel_port(gateway_config, nginx_text):
    if gateway_config and gateway_config.get("panel_port"):
        return port(gateway_config["panel_port"])
    candidates = listen_ports(nginx_text) - {80, 443}
    if len(candidates) == 1:
        return candidates.pop()
    return None


def _run(argv, stdout=None):
    import subprocess
    result = subprocess.run(argv, stdout=subprocess.PIPE if stdout is None else stdout, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(argv[0] + " failed; no public origin was written")
    return result.stdout


def _write_json(path, value):
    write_private(path, json.dumps(value, indent=2) + "\n")


def ensure_backend_env(execute=_run):
    """Recreate trojan-panel with the public listener flag. The image and published ports stay."""
    raw = execute(["docker", "inspect", "trojan-panel"])
    snapshot = json.loads(raw)[0]
    env = snapshot.get("Config", {}).get("Env") or []
    updated_env = env_with_public_listen(env)
    if updated_env == env:
        return False
    from snapshot import container_spec
    updated = copy.deepcopy(snapshot)
    updated["Config"]["Env"] = updated_env
    plan = container_spec(updated)
    if "--publish" in plan or "-p" in plan:
        raise RuntimeError("Refusing to publish container ports while enabling the public listener")
    previous = "trojan-panel-public-listen-previous"
    renamed = False
    try:
        execute(["docker", "rename", "trojan-panel", previous])
        renamed = True
        execute(plan)
        execute(["docker", "start", "trojan-panel"])
        from upgrade import backend_healthy
        bind = next((item.split("=", 1)[1] for item in updated_env if item.startswith("XWARP_API_BIND=")), "127.0.0.1")
        if not backend_healthy(bind):
            raise RuntimeError("Backend did not become healthy on its admin listener")
        execute(["docker", "rm", previous])
    except Exception:
        if renamed:
            import subprocess
            subprocess.run(["docker", "rm", "-f", "trojan-panel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["docker", "rename", previous, "trojan-panel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["docker", "start", "trojan-panel"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        raise
    return True


def _reload_caddy(path, original, execute):
    pending = Path(str(path) + ".pending")
    try:
        execute(["docker", "exec", "trojan-panel-caddy", "caddy", "validate", "--config", str(path)])
        execute(["docker", "restart", "trojan-panel-caddy"])
        running = execute(["docker", "inspect", "-f", "{{.State.Running}}", "trojan-panel-caddy"])
        if running.strip() != b"true":
            raise RuntimeError("Caddy did not stay running")
    except Exception:
        _write_json(path, original)
        execute(["docker", "restart", "trojan-panel-caddy"])
        if pending.exists():
            pending.unlink()
        raise


def _reload_nginx(path, original, execute):
    try:
        execute(["docker", "exec", "trojan-panel-ui", "nginx", "-t"])
        execute(["docker", "exec", "trojan-panel-ui", "nginx", "-s", "reload"])
    except Exception:
        write_private(path, original)
        execute(["docker", "exec", "trojan-panel-ui", "nginx", "-s", "reload"])
        raise


def apply_public_surface(caddy_path, nginx_path, state_path, server_name, web_root, register_page, execute=_run):
    """In-place proxy update. Does not change the panel listen port, firewall, or subscription_base."""
    caddy_path, nginx_path, state_path = Path(caddy_path), Path(nginx_path), Path(state_path)
    gateway_config = json.loads(state_path.read_text()) if state_path.is_file() else {}
    caddy_config = json.loads(caddy_path.read_text()) if caddy_path.is_file() and caddy_path.stat().st_size else None
    nginx_text = nginx_path.read_text() if nginx_path.is_file() else ""
    server_name = discover_domain(server_name, gateway_config, caddy_config, "/tpdata/domain.lock")
    panel_port_value = discover_panel_port(gateway_config, nginx_text)
    if panel_port_value == 443:
        raise ValueError("Panel port is 443; the panel listener was not moved and the public site was not enabled")
    install_register_page(register_page)
    knock = bool(gateway_config.get("knock_enabled"))
    nginx_owns_443 = 443 in listen_ports(nginx_text)
    if nginx_owns_443:
        if PUBLIC_UPSTREAM not in nginx_text:
            if not gateway_config.get("panel_domain"):
                raise ValueError("Nginx already listens on 443 and has no private gateway state; the panel port was not changed")
            from gateway import render
            rendered_config = dict(gateway_config)
            rendered_config["subscription_port"] = 443
            rendered_config["public_frontend"] = "nginx"
            rendered_config["subscription_base"] = ""
            rendered = render(rendered_config)
            if "listen " + str(panel_port_value) not in rendered:
                raise ValueError("Refusing to rewrite Nginx because the saved panel port would disappear")
            original = nginx_text
            write_private(nginx_path, rendered)
            _reload_nginx(nginx_path, original, execute)
    elif caddy_config is not None:
        patched = patch_caddy(caddy_config, server_name, web_root, knock=knock)
        if not _redirect_unchanged(caddy_config, patched):
            raise ValueError("Caddy patch would change an existing listener or redirect; nothing was reloaded")
        if patched != caddy_config:
            original = caddy_config
            _write_json(caddy_path, patched)
            _reload_caddy(caddy_path, original, execute)
    elif nginx_text:
        certs = re.findall(r"(?m)^\s*ssl_certificate\s+(\S+);", nginx_text)
        keys = re.findall(r"(?m)^\s*ssl_certificate_key\s+(\S+);", nginx_text)
        if not certs or not keys:
            raise ValueError("Nginx has no certificate for a new 443 site; the panel port was not changed")
        rendered = nginx_text if nginx_text.endswith("\n") else nginx_text + "\n"
        rendered += "\n" + nginx_public_server(server_name, certs[0], keys[0])
        if listen_ports(nginx_text) - listen_ports(rendered):
            raise ValueError("Refusing to remove an existing listen port")
        original = nginx_text
        write_private(nginx_path, rendered)
        _reload_nginx(nginx_path, original, execute)
    else:
        raise ValueError("No Caddy or Nginx configuration was found; nothing was changed")
    ensure_backend_env(execute)
    # Hide subscribe on the legacy panel only after the public listener answers,
    # so the current image does not lose subscription before 127.0.0.1:8083 is up.
    if nginx_path.is_file() and listener_ready():
        current = nginx_path.read_text()
        hidden = hide_panel_subscribe(current)
        if hidden != current:
            if listen_ports(hidden) != listen_ports(current):
                raise ValueError("Panel subscribe change would move a listen port")
            write_private(nginx_path, hidden)
            _reload_nginx(nginx_path, current, execute)
    return server_name, panel_port_value


def commit_origin_if_ready(state_path, server_name, panel_port_value=None, panel_path=None, connect_host="127.0.0.1"):
    state_path = Path(state_path)
    current = json.loads(state_path.read_text()) if state_path.is_file() else {}
    if not server_name:
        caddy_config = None
        caddy_file = Path("/tpdata/caddy/config.json")
        if caddy_file.is_file() and caddy_file.stat().st_size:
            try:
                caddy_config = json.loads(caddy_file.read_text())
            except json.JSONDecodeError:
                caddy_config = None
        server_name = discover_domain(None, current, caddy_config, "/tpdata/domain.lock")
    if "panel_port" in current:
        panel_port_value = current["panel_port"]
    try:
        responses = probe_public(server_name, connect_host=connect_host)
    except (OSError, ssl.SSLError, http.client.HTTPException, socket.timeout):
        return False
    if not evaluate_probe(responses, panel_port_value):
        return False
    updated = commit_fields(current, server_name, panel_port_value, panel_path)
    write_private(state_path, json.dumps(updated, indent=2) + "\n")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--domain")
    parser.add_argument("--web-root", default="/tpdata/web")
    parser.add_argument("--register-page", default="/tpdata/web/register/index.html")
    parser.add_argument("--state", default="/tpdata/trojan-panel/config/gateway.json")
    parser.add_argument("--nginx", default="/tpdata/trojan-panel-ui/nginx/default.conf")
    parser.add_argument("--caddy", default="/tpdata/caddy/config.json")
    parser.add_argument("--patch-caddy", help="Update this Caddy file in place and do not reload or write subscription_base")
    parser.add_argument("--commit-origin", action="store_true")
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--connect-host", default="127.0.0.1")
    parser.add_argument("--knock", action="store_true")
    args = parser.parse_args()
    try:
        if args.patch_caddy:
            path = Path(args.patch_caddy)
            current = json.loads(path.read_text()) if path.is_file() and path.stat().st_size else {"apps": {"http": {"servers": {}}}}
            server_name = discover_domain(args.domain, None, current, "/tpdata/domain.lock")
            patched = patch_caddy(current, server_name, args.web_root, knock=args.knock)
            if not _redirect_unchanged(current, patched):
                raise ValueError("Refusing to change an existing Caddy listener or redirect")
            install_register_page(args.register_page)
            _write_json(path, patched)
            print("Caddy 443 site written. subscription_base was not written.")
            return
        if args.apply:
            server_name, panel_port_value = apply_public_surface(
                args.caddy, args.nginx, args.state, args.domain, args.web_root, args.register_page)
            ready = commit_origin_if_ready(args.state, server_name, panel_port_value, connect_host=args.connect_host)
            if ready:
                print("443 answered the allowlist. subscription_base is https://" + server_name + " and subscription_port is 443.")
            else:
                print("443 did not answer the allowlist. subscription_base was not written.")
                print("The public listener requires a backend image that contains xwarp#6. The pinned image in release.json does not. Re-run this step after that image is running with XWARP_PUBLIC_LISTEN=1.")
            print("Panel listen port, firewall, accounts, quotas, expiry, node ports, and passwords were not changed.")
            return
        if args.commit_origin:
            gateway_config = json.loads(Path(args.state).read_text()) if Path(args.state).is_file() else {}
            server_name = discover_domain(args.domain, gateway_config, None, "/tpdata/domain.lock")
            panel_port_value = discover_panel_port(gateway_config, "")
            ready = commit_origin_if_ready(args.state, server_name, panel_port_value, connect_host=args.connect_host)
            if ready:
                print("subscription_base is https://" + server_name)
            else:
                print("443 did not answer the allowlist. subscription_base was not written.")
            return
        parser.error("Choose --patch-caddy, --apply, or --commit-origin")
    except (OSError, ValueError, RuntimeError, KeyError, json.JSONDecodeError, socket.error) as error:
        parser.exit(1, str(error) + "\n")


if __name__ == "__main__":
    main()
