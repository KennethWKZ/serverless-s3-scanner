"""Keeps the ClamAV definitions in S3 current, for the scanner image build.

Runs cvdupdate (the ClamAV project's own mirror tool) on a schedule. Each run restores cvdupdate's state (client uuid,
versions, cooldowns) and the current set from S3 into /tmp, lets cvdupdate check the ClamAV CDN (one DNS TXT lookup,
then downloads only what changed), uploads what changed and writes a manifest that pins each file's S3 version, so a
build always copies one consistent set even while a run is writing.

Layout under s3://<bucket>/<prefix>/ (prefix "clamav"):
    state.json                         cvdupdate's state; only this job reads it
    current/manifest.json              the set builds copy: per file the key, S3 version id, sha256 and size;
                                       per database the version, signature count and build time
    current/<db>.cvd                   main, daily, bytecode
    current/<db>-<version>.cvd.sign    ClamAV 1.5's detached signatures, checked against the CA cert in certs/
    current/status.json                when the job last asked ClamAV for its current versions, and when it first saw each
                                       one; builds and the prod promotion read it (scripts/lib/definitions-freshness.sh)

A new set is published only when every database has its .cvd and .sign and the .cvd's MD5 matches its header;
otherwise S3 keeps the last complete set and the run fails. Every run that learned ClamAV's current versions, failed or
not, emits two embedded metrics. ClamavDefinitionsHoursBehind is how long ClamAV has had a newer version than S3, 0 when
S3 is current; the prod stale alarm reads it. ClamavDefinitionsAgeHours is the age of daily.cvd's build; ClamAV sometimes
publishes none for days, so only the 7-day quiet alarm reads it and it never stops a build.
"""

import datetime
import hashlib
import json
import logging
import os
import shutil
import time
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

DATABASES = ("main", "daily", "bytecode")
CVD_HEADER_SIZE = 512
MANIFEST_SCHEMA = 1
STATUS_SCHEMA = 1
STATUS_VERSIONS_KEPT = 30
BEHIND_METRIC = "ClamavDefinitionsHoursBehind"
AGE_METRIC = "ClamavDefinitionsAgeHours"

logger = logging.getLogger("clamav-definitions")


class PublishError(RuntimeError):
    """The run must fail: S3 keeps the last complete set."""


def read_cvd_header(path: Path) -> dict:
    """Parses a CVD header: ClamAV-VDB:<time>:<version>:<sigs>:<flevel>:<md5>:<dsig>:<builder>:<stime>."""
    with path.open("rb") as cvd:
        header = cvd.read(CVD_HEADER_SIZE)
    fields = header.decode("latin-1").rstrip("\0 ").split(":")
    if len(header) < CVD_HEADER_SIZE or len(fields) < 9 or fields[0] != "ClamAV-VDB":
        raise PublishError(f"{path.name} has no valid CVD header")
    return {
        "version": int(fields[2]),
        "signatures": int(fields[3]),
        "md5": fields[5],
        "built_at": int(fields[8].strip()),
    }


def file_digests(path: Path, md5_from: int = 0) -> tuple:
    """Returns (sha256 of the whole file, md5 of the bytes after md5_from)."""
    sha, md5 = hashlib.sha256(), hashlib.md5(usedforsecurity=False)
    offset = 0
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            sha.update(chunk)
            if offset + len(chunk) > md5_from:
                md5.update(chunk[max(0, md5_from - offset) :])
            offset += len(chunk)
    return sha.hexdigest(), md5.hexdigest()


def get_json(s3, bucket: str, key: str):
    try:
        return json.loads(s3.get_object(Bucket=bucket, Key=key)["Body"].read())
    except ClientError as error:
        if error.response["Error"]["Code"] in ("NoSuchKey", "404"):
            return None
        raise


def restore(s3, bucket: str, manifest: dict, db_dir: Path) -> None:
    """Downloads the published set, by version id, so cvdupdate sees what it already has."""
    for name, entry in manifest["files"].items():
        path = db_dir / name
        s3.download_file(bucket, entry["key"], str(path), ExtraArgs={"VersionId": entry["version_id"]})
        if file_digests(path)[0] != entry["sha256"]:
            raise PublishError(f"{entry['key']} version {entry['version_id']} does not match the manifest's sha256")


def reconcile_state(state_path: Path, db_dir: Path) -> None:
    """Sets cvdupdate's local versions to the files actually restored, so S3 stays the source of truth.

    Without this, a run that saved its state but failed to publish would leave cvdupdate believing it is up to date
    while S3 still holds the older set.
    """
    if not state_path.exists():
        return
    state = json.loads(state_path.read_text())
    for db in DATABASES:
        entry = state.get("dbs", {}).get(f"{db}.cvd")
        if entry is None:
            continue
        cvd = db_dir / f"{db}.cvd"
        entry["local version"] = read_cvd_header(cvd)["version"] if cvd.exists() else 0
    state_path.write_text(json.dumps(state, indent=4))


def run_cvdupdate(work: Path, db_dir: Path, state_path: Path, updater_factory) -> tuple:
    """Returns (cvdupdate's error count, the raw fields of ClamAV's version TXT record; empty when DNS failed)."""
    config_path = work / "config.json"
    config_path.write_text(
        json.dumps(
            {
                "nameserver": "",
                "max retry": 3,
                "log directory": str(work / "logs"),
                "rotate logs": True,
                "# logs to keep": 1,
                "db directory": str(db_dir),
                "rotate cdiffs": True,
                "# cdiffs to keep": 30,
                "state file": str(state_path),
            }
        )
    )
    updater = updater_factory(str(config_path))
    errors = updater.db_update()
    return errors, updater.dns_version_tokens


def advertised_versions(dns_fields: list, state: dict) -> dict:
    if not dns_fields:
        raise PublishError("could not look up ClamAV's current versions in DNS; S3 keeps the last complete set")
    return {db: int(dns_fields[state["dbs"][f"{db}.cvd"]["DNS field"]]) for db in DATABASES}


def utc_text(timestamp: float) -> str:
    return datetime.datetime.fromtimestamp(timestamp, datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def record_check(s3, bucket: str, prefix: str, advertised: dict, now: float) -> dict:
    """Writes status.json: this check's time, and each version ClamAV advertised with the time the job first saw it."""
    key = f"{prefix}/current/status.json"
    seen = (get_json(s3, bucket, key) or {}).get("seen", {})
    for db, version in advertised.items():
        versions = seen.setdefault(db, [])
        # A resolver can still answer with an older cached record; only a higher version is news.
        if not versions or version > versions[-1]["version"]:
            versions.append({"version": version, "first_seen": utc_text(now)})
        seen[db] = versions[-STATUS_VERSIONS_KEPT:]
    status = {"schema": STATUS_SCHEMA, "checked_at": utc_text(now), "seen": seen}
    s3.put_object(
        Bucket=bucket,
        Key=key,
        Body=json.dumps(status, indent=2).encode(),
        ContentType="application/json",
        CacheControl="no-cache",
    )
    return status


def hours_behind(status: dict, databases: dict, now: float) -> float:
    """Hours since the job first saw a version newer than the one held, for the database furthest behind; 0 if none."""
    newer_since = [
        datetime.datetime.fromisoformat(entry["first_seen"]).timestamp()
        for db, held in databases.items()
        for entry in status["seen"][db]
        if entry["version"] > held["version"]
    ]
    return round(max(0.0, now - min(newer_since, default=now)) / 3600, 2)


def build_set(db_dir: Path, state: dict) -> dict:
    """Checks the downloaded set is complete and intact; returns the manifest's databases and files (without S3 ids)."""
    databases, files = {}, {}
    for db in DATABASES:
        cvd = db_dir / f"{db}.cvd"
        if not cvd.exists():
            raise PublishError(f"{cvd.name} is missing after cvdupdate")
        header = read_cvd_header(cvd)
        expected = state["dbs"][f"{db}.cvd"]["local version"]
        if header["version"] != expected:
            raise PublishError(f"{cvd.name} is version {header['version']}, cvdupdate's state says {expected}")
        sha, body_md5 = file_digests(cvd, md5_from=CVD_HEADER_SIZE)
        if body_md5 != header["md5"]:
            raise PublishError(f"{cvd.name} is corrupt: its body's MD5 does not match its header")
        sign = db_dir / f"{db}-{header['version']}.cvd.sign"
        if not sign.exists():
            raise PublishError(f"{sign.name} is missing; ClamAV may not have published it yet")
        databases[db] = {
            "version": header["version"],
            "signatures": header["signatures"],
            "built_at": datetime.datetime.fromtimestamp(header["built_at"], datetime.UTC).isoformat(),
            "file": cvd.name,
            "sign": sign.name,
        }
        files[cvd.name] = {"sha256": sha, "size": cvd.stat().st_size}
        files[sign.name] = {"sha256": file_digests(sign)[0], "size": sign.stat().st_size}
    return {"databases": databases, "files": files}


def publish(s3, bucket: str, prefix: str, db_dir: Path, new_set: dict, previous: dict, cvdupdate_version: str) -> dict:
    """Uploads changed files, then the manifest, then removes .sign files no longer listed."""
    current = f"{prefix}/current"
    previous_files = (previous or {}).get("files", {})
    files = {}
    uploaded = []
    for name, entry in new_set["files"].items():
        before = previous_files.get(name)
        if before and before["sha256"] == entry["sha256"]:
            files[name] = before
            continue
        key = f"{current}/{name}"
        with (db_dir / name).open("rb") as body:
            response = s3.put_object(
                Bucket=bucket,
                Key=key,
                Body=body,
                ChecksumAlgorithm="SHA256",
                ContentType="application/octet-stream",
            )
        files[name] = {**entry, "key": key, "version_id": response["VersionId"]}
        uploaded.append(name)

    manifest = {
        "schema": MANIFEST_SCHEMA,
        "updated_at": datetime.datetime.now(datetime.UTC).isoformat(),
        "cvdupdate": cvdupdate_version,
        "databases": new_set["databases"],
        "files": files,
    }
    if uploaded or not previous:
        s3.put_object(
            Bucket=bucket,
            Key=f"{current}/manifest.json",
            Body=json.dumps(manifest, indent=2).encode(),
            ContentType="application/json",
            CacheControl="no-cache",
        )
        listed = {entry["key"] for entry in files.values()}
        paginator = s3.get_paginator("list_objects_v2")
        for page in paginator.paginate(Bucket=bucket, Prefix=f"{current}/"):
            for item in page.get("Contents", []):
                if item["Key"].endswith(".sign") and item["Key"] not in listed:
                    s3.delete_object(Bucket=bucket, Key=item["Key"])
    else:
        manifest = previous
    return {"manifest": manifest, "uploaded": uploaded}


def emit_metrics(namespace: str, service: str, databases: dict, status: dict, now: float) -> dict:
    daily = databases["daily"]
    built_at = datetime.datetime.fromisoformat(daily["built_at"]).timestamp()
    values = {
        "daily_age_hours": round((now - built_at) / 3600, 2),
        "hours_behind": hours_behind(status, databases, now),
    }
    # CloudWatch embedded metric format: one log line becomes the datapoint, so the role needs no PutMetricData.
    print(
        json.dumps(
            {
                "_aws": {
                    "Timestamp": int(now * 1000),
                    "CloudWatchMetrics": [
                        {
                            "Namespace": namespace,
                            "Dimensions": [["Service"]],
                            "Metrics": [{"Name": name, "Unit": "None"} for name in (BEHIND_METRIC, AGE_METRIC)],
                        }
                    ],
                },
                "Service": service,
                BEHIND_METRIC: values["hours_behind"],
                AGE_METRIC: values["daily_age_hours"],
                "dailyVersion": daily["version"],
            }
        )
    )
    return values


def run(
    s3, bucket: str, prefix: str, work: Path, updater_factory, cvdupdate_version: str, namespace: str, service: str
):
    shutil.rmtree(work, ignore_errors=True)
    db_dir = work / "database"
    db_dir.mkdir(parents=True)
    state_path = work / "state.json"
    state_key = f"{prefix}/state.json"

    state = get_json(s3, bucket, state_key)
    if state is not None:
        state_path.write_text(json.dumps(state))
    manifest = get_json(s3, bucket, f"{prefix}/current/manifest.json")
    if manifest is not None:
        restore(s3, bucket, manifest, db_dir)
    reconcile_state(state_path, db_dir)
    restored = {db: d["version"] for db, d in manifest["databases"].items()} if manifest else None
    logger.info("restored set %s, %s state", restored, "saved" if state else "new")

    errors, dns_fields = run_cvdupdate(work, db_dir, state_path, updater_factory)
    new_state = json.loads(state_path.read_text())
    # Saved even when the run fails: it carries the client uuid and any cooldown the CDN asked for (HTTP 429).
    s3.put_object(
        Bucket=bucket, Key=state_key, Body=json.dumps(new_state, indent=2).encode(), ContentType="application/json"
    )
    now = time.time()
    status = record_check(s3, bucket, prefix, advertised_versions(dns_fields, new_state), now)

    published = manifest
    try:
        if errors:
            raise PublishError(f"cvdupdate reported {errors} error(s); S3 keeps the last complete set")
        result = publish(s3, bucket, prefix, db_dir, build_set(db_dir, new_state), manifest, cvdupdate_version)
        published = result["manifest"]
    finally:
        if published:
            freshness = emit_metrics(namespace, service, published["databases"], status, now)
    summary = {
        "versions": {db: d["version"] for db, d in published["databases"].items()},
        "uploaded": result["uploaded"],
        **freshness,
    }
    logger.info("published %s", json.dumps(summary))
    return summary


def handler(event, context):
    # serverless-plugin-warmup only wraps Node handlers; never let a warmer ping start a CDN check.
    if isinstance(event, dict) and event.get("source") == "serverless-plugin-warmup":
        return {"skipped": "warmup"}

    from importlib.metadata import version

    from cvdupdate.cvdupdate import CVDUpdate

    return run(
        s3=boto3.client("s3"),
        bucket=os.environ["DEFINITIONS_BUCKET"],
        prefix=os.environ.get("DEFINITIONS_PREFIX", "clamav").strip("/"),
        work=Path(os.environ.get("WORK_DIR", "/tmp/cvdupdate")),
        updater_factory=lambda config: CVDUpdate(config=config),
        cvdupdate_version=version("cvdupdate"),
        namespace=os.environ.get("METRIC_NAMESPACE", "S3Scanner"),
        service=os.environ.get("SERVICE_NAME", "s3-scanner"),
    )
