import { execSync } from 'node:child_process';
import { createConnection } from 'node:net';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { setTimeout } from 'node:timers/promises';

import { Logger } from '@aws-lambda-powertools/logger';
import { injectLambdaContext } from '@aws-lambda-powertools/logger/middleware';
import { GetObjectCommand, HeadObjectCommand, PutObjectTaggingCommand, S3Client } from '@aws-sdk/client-s3';
import middy from '@middy/core';
import config from 'config';

const FILE_STATUS_CLEAN = 'CLEAN';
const FILE_STATUS_INFECTED = 'INFECTED';
const FILE_STATUS_PROCESSING_ERROR = 'PROCCESSING_ERROR';
const FILE_STATUS_SKIPPED = 'SKIPPED';

const FILE_STATUS_NAME_KEY = 'avStatus';
const FILE_STATUS_TIMESTAMP_KEY = 'avScannedAt';
// Matches MaxFileSize and MaxScanSize in src/clamd.conf.
const MAX_FILE_SIZE = 100 * 1024 * 1024;

const logger = new Logger({ serviceName: config.get('service'), logLevel: config.get('logLevel') });

const s3 = new S3Client({
	region: config.get('awsRegion'),
	// Only pnpm test:upload sets AWS_ENDPOINT_URL_S3 (a local emulator); bucket.host names don't resolve there.
	forcePathStyle: Boolean(process.env.AWS_ENDPOINT_URL_S3),
});

// clamd loads the libraries bundled in lib/ (see src/Dockerfile.nodejs24): the runtime's own libcrypto lacks ciphers libclamav needs.
const CLAMAV_ENV = { ...process.env, LD_LIBRARY_PATH: `${process.env.LAMBDA_TASK_ROOT ?? '.'}/lib` };

// LocalSocket in src/clamd.conf.
const CLAMD_SOCKET = '/tmp/clamd.sock';
// Well inside the function's 300 s timeout, so a stuck scan still gets tagged.
const CLAMD_TIMEOUT_MS = 120_000;

let daemonState = false;
let retryDaemon = 0;

const startDaemon = async () => {
	if (daemonState) {
		return;
	}

	retryDaemon++;

	execSync('rm -rf /tmp/*');

	logger.debug('Starting clamd...');

	try {
		execSync('./bin/clamd -c ./clamd.conf', { env: CLAMAV_ENV });
	} catch (err) {
		if (retryDaemon > 3) {
			retryDaemon = 0;
			throw err;
		}

		await startDaemon();
	}

	logger.debug('Successfully started clamd.');

	daemonState = true;
};

const getFileInfo = async (bucket, key) => {
	try {
		const params = new HeadObjectCommand({ Bucket: bucket, Key: key });
		return s3.send(params);
	} catch (error) {
		throw error;
	}
};

const tagFile = (bucket, key, status) => {
	try {
		const params = new PutObjectTaggingCommand({
			Bucket: bucket,
			Key: key,
			Tagging: {
				TagSet: [
					{
						Key: FILE_STATUS_NAME_KEY,
						Value: status,
					},
					{
						Key: FILE_STATUS_TIMESTAMP_KEY,
						Value: new Date().toISOString(),
					},
				],
			},
		});

		return s3.send(params);
	} catch (error) {
		throw error;
	}
};

// clamd's INSTREAM command: "zINSTREAM\0", then every chunk as a 4-byte big-endian length followed by its bytes,
// then a zero-length chunk to end the stream.
async function* instreamFrames(body) {
	yield Buffer.from('zINSTREAM\0');
	for await (const chunk of body) {
		const length = Buffer.alloc(4);
		length.writeUInt32BE(chunk.length);
		yield length;
		yield chunk;
	}
	yield Buffer.alloc(4);
}

// Streams the S3 object straight into clamd and returns its one-line answer: "stream: OK", "stream: <name> FOUND"
// or "<reason> ERROR". clamd closes the connection early when it refuses a stream (over StreamMaxLength), so a failed
// send still returns the answer that came back before it.
const scanStream = async (body) => {
	const socket = createConnection(CLAMD_SOCKET);
	socket.setTimeout(CLAMD_TIMEOUT_MS, () => socket.destroy(new Error(`clamd gave no answer within ${CLAMD_TIMEOUT_MS} ms`)));
	socket.setEncoding('utf8');

	let answer = '';
	socket.on('data', (data) => (answer += data));
	const closed = new Promise((resolve) => socket.once('close', resolve));

	let sendError;
	try {
		// pipeline waits whenever clamd reads slower than S3 sends, and tears both ends down on an error.
		await pipeline(instreamFrames(body), socket);
	} catch (error) {
		sendError = error;
	}
	await closed;

	answer = answer.replace(/\0/g, '').trim();
	if (!answer) {
		throw sendError ?? new Error('clamd closed the connection without an answer');
	}
	return answer;
};

// A file that only hit a scan limit (Heuristics.Limits.Exceeded.*, from AlertExceedsMax in src/clamd.conf) was too big
// to scan whole: SKIPPED, like files over MAX_FILE_SIZE. Any other match, alone or next to a limit, is INFECTED.
const foundStatus = (answer) => {
	const matches = answer.split('\n').filter((line) => line.endsWith(' FOUND'));
	const limitsOnly = matches.length > 0 && matches.every((line) => line.includes('Heuristics.Limits.Exceeded'));
	return limitsOnly ? FILE_STATUS_SKIPPED : FILE_STATUS_INFECTED;
};

const scanFile = async (bucket, key, size) => {
	try {
		let fileSize = size;
		if (!size) {
			const fileInfo = await getFileInfo(bucket, key);
			fileSize = fileInfo.ContentLength;
		}

		// Larger files are not downloaded or scanned, only tagged.
		if (fileSize > MAX_FILE_SIZE) {
			await tagFile(bucket, key, FILE_STATUS_SKIPPED);
			logger.info(`Scan status: ${path.basename(key)} - ${FILE_STATUS_SKIPPED} (${fileSize} bytes)`);
			return FILE_STATUS_SKIPPED;
		}

		const fileName = path.basename(key);

		let status;

		logger.debug(`Start scanning - ${fileName}`);

		const { Body } = await s3.send(new GetObjectCommand({ Bucket: bucket, Key: key }));

		try {
			const answer = await scanStream(Body);
			if (answer.endsWith(' OK')) {
				status = FILE_STATUS_CLEAN;
			} else if (answer.endsWith(' FOUND')) {
				status = foundStatus(answer);
			} else if (answer.startsWith('INSTREAM size limit exceeded')) {
				// Only when the event's size was wrong: larger files are tagged SKIPPED above, before any download.
				status = FILE_STATUS_SKIPPED;
			} else {
				throw new Error(answer);
			}
			if (status !== FILE_STATUS_CLEAN) {
				logger.warn(`Scan found - ${fileName}: ${answer}`);
			}
		} catch (error) {
			logger.error(`Scanned error - ${fileName}`, error);
			status = FILE_STATUS_PROCESSING_ERROR;
		}

		logger.debug(`Finish scanned - ${fileName}`);

		await tagFile(bucket, key, status);

		logger.info(`Scan status: ${fileName} - ${status}`);

		return status;
	} catch (error) {
		throw error;
	}
};

const lambdaHandler = async (event, context) => {
	try {
		await startDaemon();

		/** Immediate response for WarmUp plugin */
		if (event.source === 'serverless-plugin-warmup') {
			await setTimeout(25);
			return 'Lambda is warm!';
		}

		if (!event.Records) {
			logger.info('Not an S3 event invocation!');
			return;
		}

		await Promise.all(
			event.Records.map(async (record) => {
				if (!record.s3) {
					logger.info('Not an S3 Record!');
					return;
				}

				const bucket = record.s3.bucket.name;
				const { key, size } = record.s3.object;

				const decodeKey = decodeURIComponent(key.replace(/\+/g, ' '));
				await scanFile(bucket, decodeKey, size);
			}),
		);

		logger.info('Event processing completed');
	} catch (error) {
		logger.error('Event processing failed', error);
		return Promise.reject(error);
	}
};

export const handler = middy(lambdaHandler).use(injectLambdaContext(logger, { clearState: true }));
