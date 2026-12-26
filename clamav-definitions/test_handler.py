"""Tests the definitions job against an in-memory versioned S3 (moto) and a stand-in for cvdupdate.

Run: pnpm run test:definitions
"""

import contextlib
import hashlib
import io
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import boto3
from moto import mock_aws

import handler

BUCKET = "test-clamav-definitions"
PREFIX = "clamav"
NOW = time.time()


def make_cvd(path: Path, version: int, built_at: float, corrupt: bool = False) -> None:
    """Writes a CVD with a real header layout: the header's MD5 covers the body after the 512-byte header."""
    body = os.urandom(4096) + str(version).encode()
    md5 = hashlib.md5(body).hexdigest()
    header = f"ClamAV-VDB:01 Jan 2026 00-00 +0000:{version}:{version * 10}:90:{md5}:dsig:builder:{int(built_at)}"
    path.write_bytes(header.encode().ljust(handler.CVD_HEADER_SIZE, b" ") + (bytes([body[0] ^ 0xFF]) + body[1:] if corrupt else body))


class FakeUpdater:
    """Stands in for cvdupdate.CVDUpdate: brings each database up to `available`, like db_update() does."""

    available = {"main": 63, "daily": 28187, "bytecode": 339}
    errors = 0
    skip_sign = ()
    corrupt = ()
    seen_local_versions = None
    dns_works = True
    dns_fields = {"main": 1, "daily": 2, "bytecode": 7}

    def __init__(self, config: str):
        self.config = json.loads(Path(config).read_text())
        self.dns_version_tokens = []

    def db_update(self) -> int:
        db_dir = Path(self.config["db directory"])
        state_path = Path(self.config["state file"])
        state = (
            json.loads(state_path.read_text())
            if state_path.exists()
            else {
                "uuid": "00000000-0000-4000-8000-000000000000",
                "dbs": {f"{db}.cvd": {"local version": 0, "DNS field": self.dns_fields[db]} for db in handler.DATABASES},
            }
        )
        FakeUpdater.seen_local_versions = {db: state["dbs"][f"{db}.cvd"]["local version"] for db in handler.DATABASES}
        if self.dns_works:
            v = self.available
            self.dns_version_tokens = f"1.4.7:{v['main']}:{v['daily']}:1798275600:1:90:49192:{v['bytecode']}".split(":")
        if not self.errors:
            for db, version in self.available.items():
                entry = state["dbs"][f"{db}.cvd"]
                if entry["local version"] < version:
                    make_cvd(db_dir / f"{db}.cvd", version, NOW - 3600, corrupt=db in self.corrupt)
                    if db not in self.skip_sign:
                        (db_dir / f"{db}-{version}.cvd.sign").write_text(f"#clamsign-1.0\n{db}-{version}\n")
                    entry["local version"] = version
        state_path.write_text(json.dumps(state))
        return self.errors


@mock_aws
class JobTest(unittest.TestCase):
    def setUp(self):
        FakeUpdater.available = {"main": 63, "daily": 28187, "bytecode": 339}
        FakeUpdater.errors = 0
        FakeUpdater.skip_sign = ()
        FakeUpdater.corrupt = ()
        FakeUpdater.dns_works = True
        self.s3 = boto3.client("s3", region_name="ap-southeast-1")
        self.s3.create_bucket(Bucket=BUCKET, CreateBucketConfiguration={"LocationConstraint": "ap-southeast-1"})
        self.s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
        self.tmp = tempfile.TemporaryDirectory()
        self.output = io.StringIO()

    def tearDown(self):
        self.tmp.cleanup()

    def run_job(self):
        with contextlib.redirect_stdout(self.output):
            return handler.run(
                s3=self.s3,
                bucket=BUCKET,
                prefix=PREFIX,
                work=Path(self.tmp.name) / "work",
                updater_factory=FakeUpdater,
                cvdupdate_version="1.2.0",
                namespace="S3Scanner",
                service="s3-scanner",
            )

    def manifest(self):
        return json.loads(self.s3.get_object(Bucket=BUCKET, Key=f"{PREFIX}/current/manifest.json")["Body"].read())

    def keys(self):
        return sorted(o["Key"] for o in self.s3.list_objects_v2(Bucket=BUCKET).get("Contents", []))

    def test_first_run_publishes_the_full_set(self):
        summary = self.run_job()
        self.assertEqual(summary["versions"], {"main": 63, "daily": 28187, "bytecode": 339})
        self.assertEqual(
            self.keys(),
            [
                "clamav/current/bytecode-339.cvd.sign",
                "clamav/current/bytecode.cvd",
                "clamav/current/daily-28187.cvd.sign",
                "clamav/current/daily.cvd",
                "clamav/current/main-63.cvd.sign",
                "clamav/current/main.cvd",
                "clamav/current/manifest.json",
                "clamav/current/status.json",
                "clamav/state.json",
            ],
        )
        manifest = self.manifest()
        self.assertEqual(manifest["databases"]["daily"]["sign"], "daily-28187.cvd.sign")
        for name, entry in manifest["files"].items():
            body = self.s3.get_object(Bucket=BUCKET, Key=entry["key"], VersionId=entry["version_id"])["Body"].read()
            self.assertEqual(hashlib.sha256(body).hexdigest(), entry["sha256"], name)
        state = json.loads(self.s3.get_object(Bucket=BUCKET, Key="clamav/state.json")["Body"].read())
        self.assertEqual(state["uuid"], "00000000-0000-4000-8000-000000000000")

    def run_job_at(self, hours):
        with mock.patch.object(handler.time, "time", return_value=NOW + hours * 3600):
            return self.run_job()

    def metric_lines(self):
        return [json.loads(text) for text in self.output.getvalue().splitlines() if text.startswith("{")]

    def status(self):
        return json.loads(self.s3.get_object(Bucket=BUCKET, Key=f"{PREFIX}/current/status.json")["Body"].read())

    def test_emits_both_metrics(self):
        self.run_job()
        (line,) = self.metric_lines()
        directive = line["_aws"]["CloudWatchMetrics"][0]
        self.assertEqual(directive["Namespace"], "S3Scanner")
        self.assertEqual([m["Name"] for m in directive["Metrics"]], [handler.BEHIND_METRIC, handler.AGE_METRIC])
        self.assertEqual(line["Service"], "s3-scanner")
        self.assertAlmostEqual(line[handler.AGE_METRIC], 1.0, delta=0.1)
        self.assertEqual(line[handler.BEHIND_METRIC], 0)

    def test_a_quiet_clamav_spell_ages_the_file_but_is_never_behind(self):
        self.run_job_at(0)
        self.run_job_at(72)
        line = self.metric_lines()[-1]
        self.assertAlmostEqual(line[handler.AGE_METRIC], 73, delta=0.1)
        self.assertEqual(line[handler.BEHIND_METRIC], 0)
        self.assertEqual(self.status()["checked_at"], handler.utc_text(NOW + 72 * 3600))

    def test_failed_downloads_count_hours_behind_from_the_first_missed_version(self):
        self.run_job_at(0)
        FakeUpdater.errors = 1
        for hours, daily in ((4, 28188), (8, 28188), (28, 28189)):
            FakeUpdater.available["daily"] = daily
            with self.assertRaises(handler.PublishError):
                self.run_job_at(hours)
        self.assertEqual([line[handler.BEHIND_METRIC] for line in self.metric_lines()], [0, 0, 4, 24])

        FakeUpdater.errors = 0
        self.run_job_at(32)
        self.assertEqual(self.metric_lines()[-1][handler.BEHIND_METRIC], 0)

    def test_a_failed_dns_lookup_emits_nothing_and_leaves_the_last_check_time(self):
        self.run_job_at(0)
        FakeUpdater.dns_works = False
        FakeUpdater.errors = 1
        with self.assertRaisesRegex(handler.PublishError, "DNS"):
            self.run_job_at(4)
        self.assertEqual(len(self.metric_lines()), 1)
        self.assertEqual(self.status()["checked_at"], handler.utc_text(NOW))

    def test_an_older_cached_dns_answer_is_not_a_new_version(self):
        self.run_job_at(0)
        FakeUpdater.available["daily"] = 28186
        self.run_job_at(4)
        self.assertEqual([entry["version"] for entry in self.status()["seen"]["daily"]], [28187])

    def test_unchanged_run_uploads_nothing_and_keeps_the_manifest(self):
        self.run_job()
        before = self.manifest()
        summary = self.run_job()
        self.assertEqual(summary["uploaded"], [])
        self.assertEqual(self.manifest(), before)
        self.assertEqual(FakeUpdater.seen_local_versions, {"main": 63, "daily": 28187, "bytecode": 339})

    def test_daily_update_uploads_only_daily_and_drops_its_old_sign(self):
        self.run_job()
        old = self.manifest()
        FakeUpdater.available["daily"] = 28188
        summary = self.run_job()
        self.assertEqual(sorted(summary["uploaded"]), ["daily-28188.cvd.sign", "daily.cvd"])
        new = self.manifest()
        self.assertEqual(new["files"]["main.cvd"], old["files"]["main.cvd"])
        self.assertNotIn("daily-28187.cvd.sign", new["files"])
        self.assertNotIn("clamav/current/daily-28187.cvd.sign", self.keys())
        # A build still holding the old manifest can read its exact versions.
        entry = old["files"]["daily-28187.cvd.sign"]
        self.s3.get_object(Bucket=BUCKET, Key=entry["key"], VersionId=entry["version_id"])
        entry = old["files"]["daily.cvd"]
        self.s3.get_object(Bucket=BUCKET, Key=entry["key"], VersionId=entry["version_id"])

    def test_cvdupdate_errors_keep_the_last_set_but_save_state(self):
        self.run_job()
        before = self.manifest()
        FakeUpdater.available["daily"] = 28188
        FakeUpdater.errors = 1
        with self.assertRaises(handler.PublishError):
            self.run_job()
        self.assertEqual(self.manifest(), before)
        self.assertIn("clamav/state.json", self.keys())

    def test_missing_sign_keeps_the_last_set(self):
        self.run_job()
        before = self.manifest()
        FakeUpdater.available["daily"] = 28188
        FakeUpdater.skip_sign = ("daily",)
        with self.assertRaisesRegex(handler.PublishError, "daily-28188.cvd.sign is missing"):
            self.run_job()
        self.assertEqual(self.manifest(), before)

    def test_corrupt_cvd_is_not_published(self):
        FakeUpdater.corrupt = ("daily",)
        with self.assertRaisesRegex(handler.PublishError, "corrupt"):
            self.run_job()
        self.assertNotIn("clamav/current/manifest.json", self.keys())

    def test_failed_publish_does_not_strand_s3_on_an_old_set(self):
        self.run_job()
        FakeUpdater.available["daily"] = 28188
        FakeUpdater.skip_sign = ("daily",)
        with self.assertRaises(handler.PublishError):
            self.run_job()
        # state.json now says 28188, but S3's set is 28187: the next run must see 28187 and fetch 28188 again.
        FakeUpdater.skip_sign = ()
        summary = self.run_job()
        self.assertEqual(FakeUpdater.seen_local_versions["daily"], 28187)
        self.assertEqual(summary["versions"]["daily"], 28188)

    def test_restore_refuses_a_file_that_does_not_match_the_manifest(self):
        self.run_job()
        manifest = self.manifest()
        manifest["files"]["main.cvd"]["sha256"] = "0" * 64
        self.s3.put_object(Bucket=BUCKET, Key="clamav/current/manifest.json", Body=json.dumps(manifest).encode())
        with self.assertRaisesRegex(handler.PublishError, "does not match"):
            self.run_job()

    def test_warmer_ping_does_nothing(self):
        self.assertEqual(handler.handler({"source": "serverless-plugin-warmup"}, None), {"skipped": "warmup"})


class HeaderTest(unittest.TestCase):
    def test_reads_a_real_header_layout(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "daily.cvd"
            make_cvd(path, 28187, 1794983319)
            header = handler.read_cvd_header(path)
            self.assertEqual((header["version"], header["built_at"]), (28187, 1794983319))
            self.assertEqual(handler.file_digests(path, handler.CVD_HEADER_SIZE)[1], header["md5"])

    def test_rejects_a_file_without_a_header(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "daily.cvd"
            path.write_bytes(b"not a cvd")
            with self.assertRaises(handler.PublishError):
                handler.read_cvd_header(path)


if __name__ == "__main__":
    unittest.main()
