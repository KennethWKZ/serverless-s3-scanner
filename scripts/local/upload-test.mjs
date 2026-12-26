// Local upload test: the same path as production, on this machine.
// It uploads files to a throwaway bucket in the local AWS emulator (MiniStack, docker-compose.yml), sends the scanner
// image the S3 event under the Lambda runtime emulator, and reads back the avStatus tag the scanner wrote.
//
//   pnpm test:upload                          EICAR test string (expects INFECTED) and README.md (expects CLEAN)
//   pnpm test:upload <file>... [--expect S]   your own files; with --expect, a different status fails the run
//   --no-build                                reuse the last image (the build needs your AWS login for the signatures)
//   --keep                                    leave the scanner container running afterwards (docker logs s3-scanner-local)
//   --event-size <bytes>                      put this size in the S3 event instead of the real one (tests clamd's own limit)
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { createReadStream, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { setTimeout } from 'node:timers/promises';
import { parseArgs } from 'node:util';

import {
	CreateBucketCommand,
	DeleteBucketCommand,
	DeleteObjectCommand,
	GetObjectTaggingCommand,
	PutObjectCommand,
	S3Client,
} from '@aws-sdk/client-s3';

const ROOT = path.resolve(import.meta.dirname, '../..');
const NODE_VERSION = readFileSync(path.join(ROOT, '.node-version'), 'utf8').trim();
const IMAGE = `s3-scanner:local-nodejs${NODE_VERSION}`;
const CONTAINER = 's3-scanner-local';
const AWS_PORT = process.env.LOCAL_AWS_PORT ?? '8000';
const SCANNER_PORT = process.env.LOCAL_SCANNER_PORT ?? '9077';
const REGION = 'ap-southeast-1';
// MiniStack takes any credentials; fixed dummies keep the SDK off the developer's real AWS profile.
const CREDENTIALS = { accessKeyId: '000000000000', secretAccessKey: 'local' };
const STATUSES = ['CLEAN', 'INFECTED', 'PROCCESSING_ERROR', 'SKIPPED'];

// In two halves, joined only in memory: antivirus on a laptop deletes any file that holds the whole string.
const EICAR = Buffer.from(['X5O!P%@AP[4\\PZX54(P^)7CC)7}', '$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'].join(''));

const print = (line = '') => process.stdout.write(`${line}\n`);
const run = (cmd, args, opts = {}) => execFileSync(cmd, args, { cwd: ROOT, stdio: 'inherit', ...opts });

const { values, positionals } = parseArgs({
	allowPositionals: true,
	allowNegative: true,
	options: {
		expect: { type: 'string' },
		'event-size': { type: 'string' },
		build: { type: 'boolean', default: true },
		keep: { type: 'boolean', default: false },
	},
});

if (values.expect && !STATUSES.includes(values.expect)) {
	throw new Error(`--expect takes one of ${STATUSES.join(', ')}`);
}

const cases = positionals.length
	? // pnpm runs scripts from the repo root; INIT_CWD is where the command was typed, so relative paths resolve from there.
		positionals.map((file) => ({ file: path.resolve(process.env.INIT_CWD ?? process.cwd(), file), expect: values.expect }))
	: [
			{ file: 'eicar.txt', content: EICAR, expect: 'INFECTED' },
			{ file: path.join(ROOT, 'README.md'), expect: 'CLEAN' },
		];

// S3 events carry the key form-encoded per path segment: spaces as +, the rest percent-encoded.
const eventKey = (key) =>
	key
		.split('/')
		.map((part) => encodeURIComponent(part).replace(/%20/g, '+'))
		.join('/');

const s3Event = (bucket, key, size) => ({
	Records: [
		{
			eventVersion: '2.1',
			eventSource: 'aws:s3',
			awsRegion: REGION,
			eventTime: new Date().toISOString(),
			eventName: 'ObjectCreated:Put',
			s3: { s3SchemaVersion: '1.0', bucket: { name: bucket, arn: `arn:aws:s3:::${bucket}` }, object: { key: eventKey(key), size } },
		},
	],
});

const invoke = async (event) => {
	const url = `http://127.0.0.1:${SCANNER_PORT}/2015-03-31/functions/function/invocations`;
	// The runtime emulator needs a moment after the container starts.
	for (let attempt = 1; ; attempt++) {
		try {
			const response = await fetch(url, { method: 'POST', body: JSON.stringify(event) });
			return await response.text();
		} catch (error) {
			if (attempt >= 20) {
				throw error;
			}
			await setTimeout(500);
		}
	}
};

const startScanner = () => {
	run('docker', ['rm', '-f', CONTAINER], { stdio: 'ignore' });
	// Lambda-like limits: non-root, read-only filesystem except /tmp, 4 GB like the deployed function.
	run(
		'docker',
		[
			'run',
			'-d',
			'--name',
			CONTAINER,
			'--platform',
			'linux/arm64',
			'--read-only',
			'--tmpfs',
			'/tmp:rw,exec,size=512m',
			'--user',
			'993:990',
			'--memory',
			'4g',
			'--add-host',
			'host.docker.internal:host-gateway',
			'-p',
			`127.0.0.1:${SCANNER_PORT}:8080`,
			'-e',
			`AWS_ENDPOINT_URL_S3=http://host.docker.internal:${AWS_PORT}`,
			'-e',
			`AWS_ACCESS_KEY_ID=${CREDENTIALS.accessKeyId}`,
			'-e',
			`AWS_SECRET_ACCESS_KEY=${CREDENTIALS.secretAccessKey}`,
			'-e',
			`AWS_REGION=${REGION}`,
			'-e',
			'LOG_LEVEL=DEBUG',
			IMAGE,
		],
		{ stdio: ['ignore', 'ignore', 'inherit'] },
	);
};

const main = async () => {
	run('docker', ['compose', 'up', '-d', '--wait', 'aws']);
	if (values.build) {
		run('./build.local.sh');
	}
	startScanner();

	const s3 = new S3Client({ region: REGION, endpoint: `http://127.0.0.1:${AWS_PORT}`, forcePathStyle: true, credentials: CREDENTIALS });
	const bucket = `local-scanner-${randomUUID().slice(0, 8)}`;
	await s3.send(new CreateBucketCommand({ Bucket: bucket }));

	let failed = false;
	try {
		for (const { file, content, expect } of cases) {
			const size = content ? content.length : statSync(file).size;
			const key = `quarantine/local-test/${randomUUID()}/${path.basename(file)}`;
			await s3.send(new PutObjectCommand({ Bucket: bucket, Key: key, Body: content ?? createReadStream(file), ContentLength: size }));

			const started = Date.now();
			const reply = await invoke(s3Event(bucket, key, values['event-size'] ? Number(values['event-size']) : size));
			const seconds = ((Date.now() - started) / 1000).toFixed(1);

			const { TagSet = [] } = await s3.send(new GetObjectTaggingCommand({ Bucket: bucket, Key: key }));
			const status = TagSet.find(({ Key }) => Key === 'avStatus')?.Value ?? '(no tag)';
			const ok = !expect || status === expect;
			failed ||= !ok;

			const shown = file.startsWith(`${ROOT}${path.sep}`) ? path.relative(ROOT, file) : file;
			print(`${ok ? 'ok  ' : 'FAIL'} ${shown}: ${status}${expect ? ` (expected ${expect})` : ''}, ${seconds}s`);
			if (reply !== 'null') {
				print(`     handler replied: ${reply}`);
			}
			await s3.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }));
		}
	} finally {
		await s3.send(new DeleteBucketCommand({ Bucket: bucket }));
		if (failed) {
			print('\nScanner log (last 40 lines):');
			run('docker', ['logs', '--tail', '40', CONTAINER]);
		}
		if (values.keep) {
			print(`\nScanner still running: docker logs ${CONTAINER}; stop it with docker rm -f ${CONTAINER}`);
		} else {
			run('docker', ['rm', '-f', CONTAINER], { stdio: 'ignore' });
		}
	}

	process.exitCode = failed ? 1 : 0;
};

await main();
