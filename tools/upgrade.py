#!/usr/bin/env python3
"""Upgrade selected application containers to reviewed image digests after a consistent backup."""
import argparse
import copy
import json
import re
import subprocess
import time
import configparser
import ipaddress
import urllib.request
from pathlib import Path

from snapshot import run, create_backup, container_spec, restore_backup


def validate_image(image):
    if not re.fullmatch(r"[a-z0-9./_:-]+@sha256:[0-9a-f]{64}", image):
        raise ValueError("Upgrade images must be immutable repository@sha256 digests")
    return image


def current_backend_bind(snapshot, proc_root="/proc"):
    """Preserve the live listener when upgrading legacy images without an explicit bind."""
    env = dict(item.split("=", 1) for item in snapshot["Config"].get("Env", []) if "=" in item)
    if env.get("XWARP_API_BIND"):
        return env["XWARP_API_BIND"]
    if snapshot.get("HostConfig", {}).get("NetworkMode") != "host":
        raise ValueError("Legacy backend network is unsupported; configure XWARP_API_BIND explicitly before upgrading")
    ini = configparser.ConfigParser()
    ini.read("/tpdata/trojan-panel/config/config.ini")
    api_port = int(env.get("server_port") or ini.getint("server", "port", fallback=8081))
    pid = int(snapshot.get("State", {}).get("Pid", 0))
    if pid <= 0:
        raise ValueError("Backend must be running to preserve its API listener")
    addresses = set()
    for table, ipv6 in [("tcp", False), ("tcp6", True)]:
        file = Path(proc_root) / str(pid) / "net" / table
        if not file.exists():
            continue
        for line in file.read_text().splitlines()[1:]:
            fields = line.split()
            if len(fields) < 4 or fields[3] != "0A":
                continue
            encoded, encoded_port = fields[1].split(":")
            if int(encoded_port, 16) != api_port:
                continue
            raw = bytes.fromhex(encoded)
            raw = b"".join(raw[i:i+4][::-1] for i in range(0, 16, 4)) if ipv6 else raw[::-1]
            address = str(ipaddress.ip_address(raw))
            addresses.add("[" + address + "]" if ipv6 else address)
    if len(addresses) != 1:
        raise ValueError("Cannot determine the current API listener safely; set XWARP_API_BIND explicitly before upgrading")
    return addresses.pop()


def upgrade_spec(snapshot, image, image_config, backend_bind=None):
    updated = copy.deepcopy(snapshot)
    # Use the new release's executable wrapper; retain runtime env and host mounts.
    updated["Config"]["Entrypoint"] = image_config.get("Entrypoint") or []
    updated["Config"]["Cmd"] = image_config.get("Cmd") or []
    if updated["Name"].lstrip("/") == "trojan-panel":
        from public_surface import env_with_public_listen
        env = env_with_public_listen(updated["Config"].get("Env") or [])
        if backend_bind is not None:
            env = [item for item in env if not item.startswith("XWARP_API_BIND=")] + ["XWARP_API_BIND=" + backend_bind]
        updated["Config"]["Env"] = env
    if updated["Name"].lstrip("/") == "trojan-panel-ui":
        for mount in updated.get("Mounts", []):
            if mount["Destination"] == "/etc/nginx/conf.d/default.conf":
                if mount["Type"] != "bind" or Path(mount["Source"]).name != "default.conf":
                    raise ValueError("Unsupported old UI configuration mount")
                if not Path(mount["Source"]).is_file():
                    raise ValueError("Old UI configuration file is missing")
                mount["Source"] = str(Path(mount["Source"]).parent)
                mount["Destination"] = "/etc/nginx/conf.d"
        if Path("/tpdata/web").is_dir() and not any(m["Destination"] == "/tpdata/web" for m in updated.get("Mounts", [])):
            updated.setdefault("Mounts", []).append(dict(Type="bind", Source="/tpdata/web", Destination="/tpdata/web", RW=False))

    return container_spec(updated, image)


# MariaDB 10.7.3 compiled defaults, left in place by that version's packaged
# config, reserve 128MiB each for the InnoDB buffer pool, the MyISAM key
# buffer, and the Aria page cache. This panel database is small and InnoDB.
# 10.7.3 would shrink a larger buffer-pool chunk to the requested pool; the
# chunk size is set as well so 64MiB is exact and is not aligned upward.
# performance_schema is already OFF. None of these resize redo logs.
MARIADB_MEMORY_OPTIONS = (
    ("innodb-buffer-pool-chunk-size", "64M"),
    ("innodb-buffer-pool-size", "64M"),
    ("performance-schema", "OFF"),
    ("key-buffer-size", "16M"),
    ("aria-pagecache-buffer-size", "16M"),
)
MARIADB_MEMORY_VARIABLES = {
    "innodb-buffer-pool-chunk-size": "innodb_buffer_pool_chunk_size",
    "innodb-buffer-pool-size": "innodb_buffer_pool_size",
    "performance-schema": "performance_schema",
    "key-buffer-size": "key_buffer_size",
    "aria-pagecache-buffer-size": "aria_pagecache_buffer_size",
}
PREVIOUS_MARIADB = "trojan-panel-mariadb-memory-previous"


def memory_size(value):
    match = re.fullmatch(r"(\d+)([KMG]B?)?", str(value).strip(), re.IGNORECASE)
    if not match:
        return None
    number = int(match.group(1))
    unit = (match.group(2) or "").upper()
    return number * {"": 1, "K": 1024, "KB": 1024, "M": 1024 ** 2, "MB": 1024 ** 2, "G": 1024 ** 3, "GB": 1024 ** 3}[unit]


def iter_command_options(cmd):
    index = 0
    while index < len(cmd):
        token = cmd[index]
        if not isinstance(token, str) or not token.startswith("--") or len(token) <= 2:
            index += 1
            continue
        body = token[2:]
        if "=" in body:
            name, value = body.split("=", 1)
            yield name.replace("_", "-"), value
            index += 1
            continue
        name = body.replace("_", "-")
        if index + 1 < len(cmd) and isinstance(cmd[index + 1], str) and not cmd[index + 1].startswith("-"):
            yield name, cmd[index + 1]
            index += 2
            continue
        yield name, None
        index += 1


def command_options(cmd):
    found = {}
    for name, value in iter_command_options(cmd):
        found.setdefault(name, value)
    if "skip-performance-schema" in found and "performance-schema" not in found:
        found["performance-schema"] = "OFF"
    return found


def mariadb_memory_command(cmd):
    """Append missing cache options. Existing values, including bind-address, stay put."""
    cmd = list(cmd or [])
    found = command_options(cmd)
    updated = list(cmd)
    for name, value in MARIADB_MEMORY_OPTIONS:
        if name in found:
            continue
        # A custom pool must keep a matching chunk or 10.7.3 will shrink the chunk
        # and the startup check would see a different value than the command.
        if name == "innodb-buffer-pool-chunk-size" and found.get("innodb-buffer-pool-size"):
            value = found["innodb-buffer-pool-size"]
        updated.append("--%s=%s" % (name, value))
    return updated


def mariadb_memory_expected(cmd):
    found = command_options(cmd)
    expected = {}
    for option, variable in MARIADB_MEMORY_VARIABLES.items():
        if option not in found or found[option] is None:
            continue
        if option == "performance-schema":
            expected[variable] = "OFF" if str(found[option]).upper() in {"OFF", "0"} else "ON"
        else:
            size = memory_size(found[option])
            if size is not None:
                expected[variable] = str(size)
    return expected


def mariadb_data_mount(snapshot):
    for mount in snapshot.get("Mounts") or []:
        if mount.get("Destination") != "/var/lib/mysql" or mount.get("Type") not in ("bind", "volume"):
            continue
        source = mount.get("Name") if mount.get("Type") == "volume" else mount.get("Source")
        if source:
            return mount.get("Type"), source
    return None


def mariadb_memory_plan(snapshot, image):
    if snapshot.get("Name", "").lstrip("/") != "trojan-panel-mariadb":
        raise ValueError("Only the local MariaDB container can receive these memory settings")
    if mariadb_data_mount(snapshot) is None:
        raise ValueError("Refusing to recreate MariaDB without its existing data directory mount")
    updated = copy.deepcopy(snapshot)
    command = list(updated.get("Config", {}).get("Cmd") or [])
    retuned = mariadb_memory_command(command)
    if retuned == command:
        return None
    for name, _value in iter_command_options(retuned):
        if name == "innodb-log-file-size" and name not in command_options(command):
            raise ValueError("Refusing to change innodb_log_file_size")
    updated["Config"]["Cmd"] = retuned
    return container_spec(updated, image)


def mariadb_image_reference(snapshot):
    """Use the running 10.7.3 image. Never pull, and never follow a moved tag."""
    image_id = snapshot["Image"]
    info = json.loads(run(["docker", "image", "inspect", image_id]))[0]
    if info.get("Id") != image_id:
        raise ValueError("Refusing to recreate MariaDB because its image id does not match the running container")
    tags = info.get("RepoTags") or []
    version = str(((info.get("Config") or {}).get("Labels") or {}).get("org.opencontainers.image.version") or "")
    configured = (snapshot.get("Config") or {}).get("Image") or ""
    if configured != "mariadb:10.7.3" and "mariadb:10.7.3" not in tags and not version.startswith("10.7.3"):
        raise ValueError("Refusing to recreate MariaDB because the running image is not mariadb:10.7.3")
    if "mariadb:10.7.3" in tags:
        return "mariadb:10.7.3"
    return image_id


def reported_memory_matches(expected, output):
    found = {}
    for line in output.splitlines():
        parts = line.split("\t")
        if len(parts) >= 2:
            found[parts[0].strip()] = parts[1].strip()
    for name, want in expected.items():
        got = found.get(name)
        if got is None:
            return False
        if name == "performance_schema":
            off = got.upper() in {"OFF", "0"}
            if off != (want == "OFF"):
                return False
        elif memory_size(got) != memory_size(want):
            return False
    return True


def wait_for_mariadb_memory(cmd, attempts=30):
    expected = mariadb_memory_expected(cmd)
    query = "SHOW VARIABLES WHERE Variable_name IN (%s)" % ",".join("'%s'" % name for name in expected)
    last = "database not ready"
    for _ in range(attempts):
        try:
            output = run(["docker", "exec", "trojan-panel-mariadb", "sh", "-c",
                          'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb -uroot -N -e "$1"', "check", query]).decode()
            if reported_memory_matches(expected, output):
                return
            last = "reported settings did not match"
        except RuntimeError:
            last = "database not ready"
        time.sleep(1)
    raise RuntimeError("MariaDB did not report the memory settings (" + last + ")")


def option_value(cmd, name):
    return command_options(cmd).get(name)


def env_value(snapshot, name):
    for item in snapshot.get("Config", {}).get("Env") or []:
        if item.startswith(name + "="):
            return item.split("=", 1)[1]
    return None


def assert_mariadb_identity(before, after):
    before_cmd = before.get("Config", {}).get("Cmd") or []
    after_cmd = after.get("Config", {}).get("Cmd") or []
    for name, value in command_options(before_cmd).items():
        if option_value(after_cmd, name) != value:
            raise RuntimeError("MariaDB option " + name + " changed while applying memory settings")
    if mariadb_data_mount(before) != mariadb_data_mount(after):
        raise RuntimeError("MariaDB data directory changed while applying memory settings")
    if env_value(before, "MYSQL_ROOT_PASSWORD") != env_value(after, "MYSQL_ROOT_PASSWORD"):
        raise RuntimeError("MariaDB credentials changed while applying memory settings")
    if before.get("Image") != after.get("Image"):
        raise RuntimeError("MariaDB image changed while applying memory settings")


def public_error(error):
    text = str(error)
    if any(word in text.lower() for word in ("password", "mysql_pwd", "secret")):
        return "sensitive command output suppressed"
    return text


def restore_previous_mariadb(created):
    try:
        if created:
            run(["docker", "rm", "-f", "trojan-panel-mariadb"])
        run(["docker", "rename", PREVIOUS_MARIADB, "trojan-panel-mariadb"])
        run(["docker", "start", "trojan-panel-mariadb"], stdout=subprocess.DEVNULL)
    except Exception:
        return False
    return True


def apply_mariadb_memory_settings(attempts=30):
    """Recreate the local MariaDB container so cache options persist. Data volume stays mounted."""
    names = set(run(["docker", "ps", "-a", "--format", "{{.Names}}"]).decode().split())
    if "trojan-panel-mariadb" not in names:
        raise ValueError("Local MariaDB container is required; remote databases are not retuned")
    if PREVIOUS_MARIADB in names:
        raise ValueError("A previous MariaDB memory change is unfinished. The stopped container " + PREVIOUS_MARIADB + " is still present; do not delete its volume")
    before = json.loads(run(["docker", "inspect", "trojan-panel-mariadb"]))[0]
    command = list(before.get("Config", {}).get("Cmd") or [])
    retuned = mariadb_memory_command(command)
    if retuned == command:
        print("MariaDB cache settings already applied.")
        return
    if mariadb_data_mount(before) is None:
        raise ValueError("Refusing to recreate MariaDB without its existing data directory mount")
    image = mariadb_image_reference(before)
    plan = mariadb_memory_plan(before, image)
    if plan is None:
        print("MariaDB cache settings already applied.")
        return
    added = " ".join(retuned[len(command):])
    print("Restarting MariaDB to apply: " + added + ". The data volume, port, bind-address, and credentials stay as they are.")
    run(["docker", "stop", "trojan-panel-mariadb"])
    try:
        run(["docker", "rename", "trojan-panel-mariadb", PREVIOUS_MARIADB])
    except Exception as error:
        try:
            run(["docker", "start", "trojan-panel-mariadb"], stdout=subprocess.DEVNULL)
        except Exception:
            raise RuntimeError("MariaDB was stopped and could not be renamed or started again. Do not delete its volume. " + public_error(error))
        raise RuntimeError("MariaDB was not recreated. The existing container was started again. " + public_error(error))
    created = False
    try:
        run(plan, stdout=subprocess.DEVNULL)
        created = True
        run(["docker", "start", "trojan-panel-mariadb"], stdout=subprocess.DEVNULL)
        wait_for_mariadb_memory(retuned, attempts=attempts)
        after = json.loads(run(["docker", "inspect", "trojan-panel-mariadb"]))[0]
        assert_mariadb_identity(before, after)
        for name in MARIADB_MEMORY_VARIABLES:
            if option_value(after.get("Config", {}).get("Cmd") or [], name) != option_value(retuned, name):
                raise RuntimeError("MariaDB did not keep the requested setting " + name)
    except Exception as error:
        if restore_previous_mariadb(created):
            raise RuntimeError("MariaDB memory change failed. The previous container was restored and its data volume was not removed. " + public_error(error))
        raise RuntimeError("MariaDB memory change failed and the previous container could not be restored. Do not delete Docker volumes until the data directory is confirmed. " + public_error(error))
    try:
        run(["docker", "rm", PREVIOUS_MARIADB])
    except Exception as error:
        raise RuntimeError("MariaDB is using the smaller caches, but the stopped container " + PREVIOUS_MARIADB + " is still present. Remove that container without deleting volumes, then retry. " + public_error(error))


def backend_healthy(bind="127.0.0.1"):
    ini = configparser.ConfigParser()
    ini.read("/tpdata/trojan-panel/config/config.ini")
    port = ini.getint("server", "port", fallback=8081)
    try:
        host = {"0.0.0.0": "127.0.0.1", "[::]": "[::1]"}.get(bind, bind)
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open("http://%s:%d/api/auth/health" % (host, port), timeout=5) as response:
            return response.status == 204
    except Exception:
        return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--backend-image")
    parser.add_argument("--ui-image")
    parser.add_argument("--core-image")
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    images = {name: validate_image(value) for name, value in [("trojan-panel", args.backend_image), ("trojan-panel-ui", args.ui_image), ("trojan-panel-core", args.core_image)] if value}
    if not images:
        parser.error("Specify at least one reviewed image digest")
    snapshots = json.loads(run(["docker", "inspect"] + list(images)))
    backend_bind = next((current_backend_bind(s) for s in snapshots if s["Name"].lstrip("/") == "trojan-panel"), "127.0.0.1")
    plans = {s["Name"].lstrip("/"): container_spec(s, images[s["Name"].lstrip("/")]) for s in snapshots}
    if not args.apply:
        message = "Validated upgrade plan (no changes): " + ", ".join(images)
        try:
            before = json.loads(run(["docker", "inspect", "trojan-panel-mariadb"]))[0]
            command = list(before.get("Config", {}).get("Cmd") or [])
            if mariadb_memory_command(command) != command:
                message += ". MariaDB will restart briefly during --apply so the smaller caches are saved"
            else:
                message += ". MariaDB cache settings already applied"
        except Exception:
            pass
        print(message)
        return
    for image in images.values():
        run(["docker", "pull", image], stdout=subprocess.DEVNULL)
    for s in snapshots:
        name = s["Name"].lstrip("/")
        image_config = json.loads(run(["docker", "image", "inspect", images[name]]))[0]["Config"]
        plans[name] = upgrade_spec(s, images[name], image_config, backend_bind=backend_bind)
    archive = create_backup("/root/xwarp-backups", quiesce=True, include_images=True)
    print("Pre-upgrade backup: " + str(archive))
    # The backup quiesces nodes, then starts them again. Cache settings are
    # applied after that, with a short MariaDB restart. A failed recreate
    # restores the previous database container and leaves the applications alone.
    apply_mariadb_memory_settings()
    try:
        for name, plan in plans.items():
            run(["docker", "stop", name])
            run(["docker", "rm", name])
            run(plan, stdout=subprocess.DEVNULL)
            run(["docker", "start", name], stdout=subprocess.DEVNULL)
        for _ in range(30):
            current = json.loads(run(["docker", "inspect"] + list(plans)))
            if all(s["State"]["Running"] and s["RestartCount"] == 0 for s in current):
                time.sleep(5)
                current = json.loads(run(["docker", "inspect"] + list(plans)))
                if all(s["State"]["Running"] and s["RestartCount"] == 0 for s in current) and ("trojan-panel" not in plans or backend_healthy(backend_bind)):
                    print("Containers remain running. Node and subscription acceptance still require explicit functional tests.")
                    if "trojan-panel" in plans:
                        try:
                            from public_surface import commit_origin_if_ready
                            if commit_origin_if_ready("/tpdata/trojan-panel/config/gateway.json", ""):
                                print("443 answered the allowlist. subscription_base now uses https on port 443.")
                            else:
                                print("subscription_base was not written. Port 443 did not answer the public allowlist.")
                        except Exception as error:
                            print("subscription_base was not written: " + str(error))
                    return
            time.sleep(2)
        raise RuntimeError("New containers failed the startup check")
    except Exception:
        print("Startup failed; restoring the pre-upgrade snapshot.")
        restore_backup(archive, archive.name)
        raise RuntimeError("Upgrade failed and rollback was attempted; inspect diagnostics before retrying")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        raise SystemExit(str(error))
