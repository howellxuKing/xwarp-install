import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import upgrade


IMAGE_ID = "sha256:" + "c" * 64


def mariadb_snapshot(cmd=None, image="mariadb:10.7.3", mount="volume"):
    if cmd is None:
        cmd = ["--port", "9507", "--bind-address=127.0.0.1", "--character-set-server=utf8mb4", "--collation-server=utf8mb4_unicode_ci"]
    if mount == "volume":
        mounts = [dict(Type="volume", Name="db-volume", Source="/var/lib/docker/volumes/db-volume/_data", Destination="/var/lib/mysql", RW=True)]
    elif mount == "bind":
        mounts = [dict(Type="bind", Source="/tpdata/mariadb", Destination="/var/lib/mysql", RW=True)]
    else:
        mounts = []
    return dict(
        Name="/trojan-panel-mariadb",
        Image=IMAGE_ID,
        HostConfig=dict(NetworkMode="host", RestartPolicy=dict(Name="always")),
        Config=dict(
            Image=image,
            Env=["MYSQL_ROOT_PASSWORD=secret", "MYSQL_DATABASE=trojan_panel_db", "TZ=Asia/Shanghai"],
            Entrypoint=["docker-entrypoint.sh"],
            Cmd=list(cmd),
        ),
        Mounts=mounts,
    )


def flags(plan):
    image_at = plan.index("mariadb:10.7.3") if "mariadb:10.7.3" in plan else plan.index(IMAGE_ID)
    return plan[image_at + 1:]


class MariaDBMemoryTests(unittest.TestCase):
    def test_install_and_compose_use_the_same_flags(self):
        root = Path(__file__).resolve().parents[1]
        script = (root / "install_script.sh").read_text()
        compose = (root / "docker-compose.yml").read_text()
        for option, value in upgrade.MARIADB_MEMORY_OPTIONS:
            flag = "--%s=%s" % (option, value)
            self.assertIn(flag, script)
            self.assertIn(flag, compose)
        self.assertEqual(script.count('"${mariadb_memory_args[@]}"'), 2)
        self.assertIn("image: mariadb:10.7.3", compose)
        self.assertIn("mariadb:10.7.3", script)
        self.assertNotIn("innodb-log-file-size", script)
        self.assertNotIn("innodb_log_file_size", script)
        self.assertNotIn("innodb-log-file-size", compose)
        self.assertNotIn("innodb_log_file_size", compose)

    def test_plan_keeps_data_bind_port_image_and_password(self):
        before = mariadb_snapshot()
        original = list(before["Config"]["Cmd"])
        plan = upgrade.mariadb_memory_plan(before, "mariadb:10.7.3")
        self.assertEqual(before["Config"]["Cmd"], original)
        self.assertIn("mariadb:10.7.3", plan)
        self.assertNotIn("mariadb:10.11", plan)
        self.assertIn("type=volume,source=db-volume,target=/var/lib/mysql", plan)
        self.assertIn("MYSQL_ROOT_PASSWORD=secret", plan)
        self.assertIn("--bind-address=127.0.0.1", flags(plan))
        self.assertNotIn("0.0.0.0", plan)
        self.assertEqual(flags(plan)[flags(plan).index("--port") + 1], "9507")
        for option, value in upgrade.MARIADB_MEMORY_OPTIONS:
            self.assertIn("--%s=%s" % (option, value), flags(plan))
        self.assertNotIn("--innodb-log-file-size", " ".join(plan))
        self.assertNotIn("--innodb_log_file_size", " ".join(plan))
        self.assertIsNone(upgrade.mariadb_memory_plan(mariadb_snapshot(flags(plan)), "mariadb:10.7.3"))

    def test_custom_bind_port_and_pool_are_kept(self):
        cmd = ["--port=9508", "--bind-address", "10.0.0.10", "--innodb-buffer-pool-size=32M", "--innodb-log-file-size=48M"]
        plan = upgrade.mariadb_memory_plan(mariadb_snapshot(cmd), IMAGE_ID)
        tuned = flags(plan)
        self.assertIn("--bind-address", tuned)
        self.assertEqual(tuned[tuned.index("--bind-address") + 1], "10.0.0.10")
        self.assertIn("--port=9508", tuned)
        self.assertIn("--innodb-buffer-pool-size=32M", tuned)
        self.assertNotIn("--innodb-buffer-pool-size=64M", tuned)
        self.assertIn("--innodb-buffer-pool-chunk-size=32M", tuned)
        self.assertEqual(tuned.count("--innodb-log-file-size=48M"), 1)
        self.assertIn(IMAGE_ID, plan)
        self.assertNotIn("mariadb:latest", plan)

    def test_refuses_to_recreate_without_the_data_directory(self):
        with self.assertRaises(ValueError):
            upgrade.mariadb_memory_plan(mariadb_snapshot(mount=None), IMAGE_ID)
        bind = upgrade.mariadb_memory_plan(mariadb_snapshot(mount="bind"), IMAGE_ID)
        self.assertIn("type=bind,source=/tpdata/mariadb,target=/var/lib/mysql", bind)

    def test_apply_recreates_the_same_image_and_removes_only_the_old_container(self):
        before = mariadb_snapshot()
        after = mariadb_snapshot(upgrade.mariadb_memory_command(before["Config"]["Cmd"]))
        calls = []

        def fake_run(argv, stdout=None, stdin=None):
            calls.append(argv)
            if argv[:3] == ["docker", "ps", "-a"]:
                return b"trojan-panel-mariadb\n"
            if argv[:3] == ["docker", "image", "inspect"]:
                self.assertEqual(argv[3], IMAGE_ID)
                return json.dumps([{"Id": IMAGE_ID, "RepoTags": ["mariadb:10.7.3"], "Config": {"Labels": {"org.opencontainers.image.version": "10.7.3"}}}]).encode()
            if argv[:3] == ["docker", "inspect", "trojan-panel-mariadb"]:
                snapshot = before if sum(1 for call in calls if call[:3] == ["docker", "inspect", "trojan-panel-mariadb"]) == 1 else after
                return json.dumps([snapshot]).encode()
            if argv[:2] == ["docker", "exec"]:
                return b"\n".join([
                    b"innodb_buffer_pool_chunk_size\t67108864",
                    b"innodb_buffer_pool_size\t67108864",
                    b"performance_schema\tOFF",
                    b"key_buffer_size\t16777216",
                    b"aria_pagecache_buffer_size\t16777216",
                ]) + b"\n"
            return b""

        with patch("upgrade.run", fake_run):
            upgrade.apply_mariadb_memory_settings(attempts=2)
        create = next(call for call in calls if call[:2] == ["docker", "create"])
        self.assertIn("mariadb:10.7.3", create)
        self.assertNotIn("mariadb:10.11", create)
        self.assertIn("type=volume,source=db-volume,target=/var/lib/mysql", create)
        self.assertIn("--bind-address=127.0.0.1", create)
        self.assertIn("MYSQL_ROOT_PASSWORD=secret", create)
        self.assertEqual(calls[-1], ["docker", "rm", upgrade.PREVIOUS_MARIADB])
        self.assertFalse(any(call[:3] == ["docker", "rm", "-v"] or "-v" in call[1:4] for call in calls))
        self.assertNotIn(["docker", "pull", "mariadb:10.7.3"], calls)

    def test_failed_start_restores_the_previous_container_without_deleting_the_volume(self):
        before = mariadb_snapshot()
        calls = []
        starts = []

        def fake_run(argv, stdout=None, stdin=None):
            calls.append(list(argv))
            if argv[:3] == ["docker", "ps", "-a"]:
                return b"trojan-panel-mariadb\n"
            if argv[:3] == ["docker", "image", "inspect"]:
                return json.dumps([{"Id": IMAGE_ID, "RepoTags": ["mariadb:10.7.3"], "Config": {"Labels": {}}}]).encode()
            if argv[:3] == ["docker", "inspect", "trojan-panel-mariadb"]:
                return json.dumps([before]).encode()
            if argv[:2] == ["docker", "start"]:
                starts.append(argv[-1])
                if len(starts) == 1:
                    raise RuntimeError("Operation failed: docker; sensitive command output suppressed")
            return b""

        with patch("upgrade.run", fake_run), patch("upgrade.time.sleep"):
            with self.assertRaises(RuntimeError) as caught:
                upgrade.apply_mariadb_memory_settings(attempts=1)
        self.assertIn("previous container was restored", str(caught.exception))
        self.assertIn("volume was not removed", str(caught.exception))
        self.assertIn(["docker", "rm", "-f", "trojan-panel-mariadb"], calls)
        self.assertNotIn(["docker", "rm", "-f", "-v", "trojan-panel-mariadb"], calls)
        self.assertIn(["docker", "rename", upgrade.PREVIOUS_MARIADB, "trojan-panel-mariadb"], calls)
        self.assertEqual(starts, ["trojan-panel-mariadb", "trojan-panel-mariadb"])

    def test_refuses_a_different_image_and_an_unfinished_previous_container(self):
        calls = []

        def fake_run(argv, stdout=None, stdin=None):
            calls.append(argv)
            if argv[:3] == ["docker", "ps", "-a"]:
                return b"trojan-panel-mariadb\n"
            if argv[:3] == ["docker", "image", "inspect"]:
                return json.dumps([{"Id": IMAGE_ID, "RepoTags": ["mariadb:10.11.6"], "Config": {"Labels": {"org.opencontainers.image.version": "10.11.6"}}}]).encode()
            if argv[:3] == ["docker", "inspect", "trojan-panel-mariadb"]:
                return json.dumps([mariadb_snapshot(image="mariadb:10.11.6")]).encode()
            return b""

        with patch("upgrade.run", fake_run):
            with self.assertRaises(ValueError):
                upgrade.apply_mariadb_memory_settings()
        self.assertFalse(any(call[:2] == ["docker", "stop"] for call in calls))

        def unfinished(argv, stdout=None, stdin=None):
            if argv[:3] == ["docker", "ps", "-a"]:
                return b"trojan-panel-mariadb\n" + upgrade.PREVIOUS_MARIADB.encode() + b"\n"
            raise AssertionError(argv)

        with patch("upgrade.run", unfinished):
            with self.assertRaises(ValueError):
                upgrade.apply_mariadb_memory_settings()

    def test_moved_tag_keeps_the_running_image_id(self):
        def fake_run(argv, stdout=None, stdin=None):
            self.assertEqual(argv[:3], ["docker", "image", "inspect"])
            return json.dumps([{"Id": IMAGE_ID, "RepoTags": ["mariadb:10.11.6"], "Config": {"Labels": {"org.opencontainers.image.version": "10.7.3"}}}]).encode()

        with patch("upgrade.run", fake_run):
            self.assertEqual(upgrade.mariadb_image_reference(mariadb_snapshot()), IMAGE_ID)

    def test_upgrade_retunes_mariadb_after_backup_without_rolling_back_apps(self):
        backend = dict(Name="/trojan-panel", Image="sha256:" + "a" * 64,
                       HostConfig=dict(NetworkMode="host", RestartPolicy=dict(Name="always")),
                       Config=dict(Env=["XWARP_API_BIND=127.0.0.1"], Entrypoint=["/bin/app"], Cmd=["start"]), Mounts=[])
        events = []
        digest = "example/backend@sha256:" + "b" * 64

        def fake_run(argv, stdout=None, stdin=None):
            if argv[:2] == ["docker", "inspect"] and "trojan-panel-mariadb" in argv:
                raise RuntimeError("dry-run database inspect is optional")
            if argv[:2] == ["docker", "inspect"]:
                return json.dumps([backend]).encode()
            if argv[:3] == ["docker", "image", "inspect"]:
                return json.dumps([{"Config": {"Entrypoint": ["/bin/app"], "Cmd": ["start"]}}]).encode()
            if argv[:2] == ["docker", "stop"]:
                events.append("stop-app")
            return b""

        def backup(*_args, **_kwargs):
            events.append("backup")
            return Path("/tmp/xwarp-backup.tar.gz")

        def memory():
            events.append("mariadb")
            raise RuntimeError("database retune failed")

        with patch("upgrade.run", fake_run), patch("upgrade.create_backup", backup), patch("upgrade.apply_mariadb_memory_settings", memory), patch("upgrade.restore_backup") as restore:
            with patch("sys.argv", ["upgrade.py", "--backend-image", digest]):
                upgrade.main()
            self.assertEqual(events, [])
            with patch("sys.argv", ["upgrade.py", "--backend-image", digest, "--apply"]):
                with self.assertRaises(RuntimeError):
                    upgrade.main()
        self.assertEqual(events, ["backup", "mariadb"])
        restore.assert_not_called()

    def test_already_applied_settings_do_not_recreate(self):
        before = mariadb_snapshot(upgrade.mariadb_memory_command(["--port", "9507", "--bind-address=127.0.0.1"]))
        calls = []

        def fake_run(argv, stdout=None, stdin=None):
            calls.append(argv)
            if argv[:3] == ["docker", "ps", "-a"]:
                return b"trojan-panel-mariadb\n"
            if argv[:3] == ["docker", "inspect", "trojan-panel-mariadb"]:
                return json.dumps([before]).encode()
            raise AssertionError(argv)

        with patch("upgrade.run", fake_run):
            upgrade.apply_mariadb_memory_settings()
        self.assertFalse(any(call[:2] in (["docker", "stop"], ["docker", "rename"], ["docker", "create"]) for call in calls))


if __name__ == "__main__":
    unittest.main()
