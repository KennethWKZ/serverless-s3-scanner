# serverless-s3-scanner

Antivirus scanning for files uploaded to Amazon S3. ClamAV runs as a daemon (`clamd`) inside an arm64 AWS Lambda container image: every object created under `quarantine/` is streamed to `clamd`, and
the result is written back as tags on the object. Deployed with the Serverless Framework (the [osls](https://github.com/oss-serverless/serverless) fork).

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.png">
  <img src="docs/architecture.png" alt="Architecture: your application uploads to quarantine/ in S3, an S3 event starts the scanner Lambda, the ClamAV daemon (clamd) scans the file and the Lambda writes the avStatus tag. A scheduled job copies ClamAV definitions from the ClamAV CDN to S3 for the image build.">
</picture>

1. A file lands in `s3://<bucket>/quarantine/...`. The bucket policy only accepts the folders and extensions listed in `resources/s3/extensions.yml`.
2. S3 invokes the scanner Lambda, which streams the object to `clamd` over a Unix socket.
3. The Lambda sets two tags on the object: `avStatus` and `avScannedAt`.
4. Your application reads the tag, then copies clean files out of `quarantine/`. Whatever is left there expires after 7 days.

| `avStatus`          | Meaning                                                     |
| ------------------- | ----------------------------------------------------------- |
| `CLEAN`             | Nothing found                                               |
| `INFECTED`          | ClamAV matched a signature                                  |
| `SKIPPED`           | Not fully scanned: over 100 MB, or over a ClamAV scan limit |
| `PROCCESSING_ERROR` | The scan failed (the spelling is part of the tag's value)   |

Treat anything other than `CLEAN` as unsafe, a missing tag included.

### Why the ClamAV daemon

The Lambda runs `clamd`, ClamAV's daemon, not the one-shot `clamscan` command. `clamscan` loads the full signature set every time it runs, which takes far longer than scanning a typical file. `clamd`
loads it once, when a Lambda environment starts, and stays in memory, so later files handled by that environment skip the load.

The first scan in a new environment still waits for that load, about 10 to 15 seconds. In production, `serverless-plugin-warmup` keeps a few environments warm to avoid it.

The stack also creates a CloudFront distribution and a Route 53 record in front of the bucket, and, in production only, a scheduled job that keeps the ClamAV definitions current in S3.

## Requirements

- Node.js 24 (`.node-version`) and pnpm 12 (`packageManager` in `package.json` pins the version)
- Docker on an arm64 machine, to build the scanner image
- AWS CLI v2, `jq`, and Python 3 to package the definitions job
- In your AWS account:
  - an ECR repository named `s3-scanner` (or set `ECR_REPOSITORY`)
  - a Route 53 hosted zone for `DOMAIN`
  - a role CloudFormation can assume (`CFN_ROLE`)
  - an SNS topic for the alarms (`ALARM_TOPIC_NAME`)
  - for production, two private subnets with a route to the internet through a NAT, and a security group (`VPC_*`)

## Configuration

Copy `.env.example` to `.env.stg` and `.env.prod` and fill them in.

| Variable                                             | Purpose                                                                                                                      |
| ---------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `SERVICE_NAME`                                       | Prefix of the stack, function and bucket names. The scripts default to `s3-scanner`                                          |
| `DOMAIN`, `SUBDOMAIN_PREFIX`                         | The upload bucket and its domain: `<prefix>.<domain>`, or `stg-<prefix>.<domain>` on staging                                 |
| `CFN_ROLE`                                           | Role CloudFormation assumes to deploy                                                                                        |
| `ECR_REPOSITORY`                                     | ECR repository of the scanner image (default `s3-scanner`). The build scripts read it from the shell, so export it there too |
| `UPLOAD_API_ROLE`                                    | Name of the IAM role that signs uploads and reads the results (default `<service>-<stage>-upload-api`)                       |
| `IMAGE_BUILD_ROLE`                                   | Name of the IAM role CI builds the image with; it may read the current definitions (default `<service>-image-build`)         |
| `ALARM_TOPIC_NAME`                                   | SNS topic the alarms notify (default `Default_CloudWatch_Alarms_Topic`)                                                      |
| `WEB_ACL_ARN`                                        | Optional AWS WAF web ACL for the CloudFront distribution                                                                     |
| `VPC_SUBNET_1`, `VPC_SUBNET_2`, `VPC_SECURITY_GROUP` | Network of the definitions job. A production deploy without them fails                                                       |

`UPLOAD_API_ROLE` gets read, write, tag and delete access to the upload bucket. Before you deploy, check that no unrelated role in your account has that name.

## Deploy

```sh
pnpm install
pnpm create-cert:stg        # once per stage: the ACM certificate
pnpm build                  # bundle the Lambda
./clamav-definitions/build.sh
./build.pipeline.sh         # build the image and push it to ECR
pnpm deploy:stg
```

The Lambda runs the image tagged `aarch64-nodejs<.node-version>-<package version>`, so push that image before deploying.

**First deploy.** The image build reads the ClamAV definitions from a bucket the production stack creates, and that stack also needs an image. To break the circle, build the first image with
definitions you fetched yourself: run [cvdupdate](https://github.com/Cisco-Talos/cvdupdate), then put the `.cvd` and `.cvd.sign` files in `.definitions/` and build `src/Dockerfile.nodejs24` with
`docker build`. Push it under the tag above and deploy production. Then run the definitions job once instead of waiting 4 hours:

```sh
aws lambda invoke --function-name s3-scanner-prod-clamav-definitions /dev/stdout
```

### Promote staging's image to production

`scripts/promote-image.sh` gives production the exact image staging runs, without a rebuild. It adds the release's version tag to staging's image digest and writes `<repo>@<digest>` to `.image-ref`:

```sh
./scripts/promote-image.sh --dry-run
./scripts/promote-image.sh
SCANNER_IMAGE_URI="$(cat .image-ref)" pnpm deploy:prod
```

It refuses when staging's image was built from different code than the commit being released, when the tag already points at another image, or when the image's ClamAV definitions are out of date.
`--help` lists its settings.

## ClamAV definitions

The production stack runs `clamav-definitions/handler.py` every 4 hours. It uses cvdupdate to check the ClamAV CDN and keeps the current set in `s3://s3-scanner-clamav-definitions-<account>/clamav/`.
Staging and production builds in the same account read that bucket.

- `clamav/current/manifest.json` pins each file's S3 version, sha256 and size. A set is published only when every database is complete and intact; otherwise the last complete set stays.
- `clamav/current/status.json` records when the job last asked ClamAV for its versions, so a build can tell "ClamAV published nothing" from "we fell behind".
- Only the job's role can write to the bucket, admins included. Replaced versions expire after 30 days.
- `scripts/fetch-definitions.sh` copies the set into `.definitions/` for an image build and fails when it is missing, damaged or more than 24 hours behind (`CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS`).
- The Dockerfile fails unless every signature verifies and the set detects the EICAR test string.

The definitions are baked into the image, so rebuild and redeploy on a schedule (daily, for example) to keep the scanner current.

Three alarms cover the job: `-stale` (ClamAV has had a newer version than S3 for over 14 hours), `-job` (no successful run for about 20 hours) and `-quiet` (ClamAV has published no new `daily.cvd` for
7 days).

## Tests

| Command                       | What it tests                                                                            |
| ----------------------------- | ---------------------------------------------------------------------------------------- |
| `pnpm test:upload`            | The whole scan on your machine: local S3 emulator, scanner image, EICAR and a clean file |
| `pnpm test:definitions`       | The definitions job, against a mocked S3 (needs [uv](https://docs.astral.sh/uv/))        |
| `pnpm test:fetch-definitions` | `scripts/fetch-definitions.sh`, against a stub AWS CLI                                   |
| `pnpm test:promote`           | `scripts/promote-image.sh`, against a stub AWS CLI                                       |

`pnpm test:upload` builds the image first, which needs an AWS sign-in that can read the definitions bucket. `--no-build` reuses the last image. To scan your own files:
`pnpm test:upload <file>... [--expect CLEAN|INFECTED]`. `pnpm aws:down` stops the emulator; set `LOCAL_AWS_PORT` if port 8000 is taken.

## License

Copyright 2024-2026 Kenneth Wong. Licensed under the [Apache License 2.0](LICENSE); keep the [NOTICE](NOTICE) file when you redistribute it.

ClamAV is a separate project under the GPL-2.0; the image build installs it from Amazon Linux's package repository.
