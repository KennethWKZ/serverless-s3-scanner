// Set SCANNER_IMAGE_URI to the digest scripts/promote-image.sh promoted (.image-ref), so prod gets that exact image
// even if a later build moves the version tag. Without it, the version tag, which the
// framework resolves to a digest at deploy time.
const scannerImageUri = (() => {
	const pinned = process.env.SCANNER_IMAGE_URI;
	if (!pinned) {
		return '${aws:accountId}.dkr.ecr.${aws:region}.amazonaws.com/${env:ECR_REPOSITORY, "s3-scanner"}:aarch64-nodejs${file(./.node-version)}-${self:custom.version}';
	}
	if (!/^\d{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com\/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$/.test(pinned)) {
		throw new Error(`SCANNER_IMAGE_URI must be <account>.dkr.ecr.<region>.amazonaws.com/<repository>@sha256:<digest>, got "${pinned}"`);
	}
	return pinned;
})();

const serverlessConfiguration = {
	service: '${env:SERVICE_NAME}',
	useDotenv: true,
	plugins: [
		'./env.config.mjs',
		'serverless-plugin-ifelse',
		'serverless-iam-roles-per-function',
		'serverless-plugin-warmup',
		'serverless-deployment-bucket',
		'serverless-certificate-creator-v3',
		'serverless-prune-plugin',
	],
	custom: {
		stage: '${opt:stage, "stg"}',
		region: '${env:REGION, "ap-southeast-1"}',
		deploymentBucket: {
			blockPublicAccess: true,
		},
		domain: '${env:DOMAIN}',
		envDomainPrefix: {
			prod: '',
			stg: 'stg-',
		},
		subdomainPrefix: '${self:custom.envDomainPrefix.${self:provider.stage}}${env:SUBDOMAIN_PREFIX}',
		webDomain: '${self:custom.subdomainPrefix}.${self:custom.domain}',
		version: '${file(./package.json):version}',
		// ClamAV definitions for the image build, kept current by the clamavDefinitions job (prod stack only; staging
		// builds read the same bucket). Layout: clamav-definitions/handler.py.
		clamavDefinitions: {
			bucket: '${self:service}-clamav-definitions-${aws:accountId}',
			prefix: 'clamav',
			jobRole: '${self:service}-prod-clamav-definitions',
		},
		// Roles granted access by the bucket policies. Matched by name, so they can be created after this stack.
		uploadApiRole: '${env:UPLOAD_API_ROLE, "${self:service}-${self:custom.stage}-upload-api"}',
		imageBuildRole: '${env:IMAGE_BUILD_ROLE, "${self:service}-image-build"}',
		alarmTopic: 'arn:aws:sns:${aws:region}:${aws:accountId}:${env:ALARM_TOPIC_NAME, "Default_CloudWatch_Alarms_Topic"}',
		webAclArn: '${env:WEB_ACL_ARN, ""}',
		warmup: {
			default: {
				enabled: 'prod',
				architecture: 'arm64',
				memorySize: 256,
				prewarm: true,
				// The warmer waits for each call (RequestResponse), and a cold start runs clamd's signature load: 10-15 s,
				// about 35 s on the first start after a deploy while Lambda fetches the new image.
				timeout: 60,
				tracing: false,
				concurrency: 5,
				verbose: false,
				logRetentionInDays: 5,
			},
		},
		serverlessIfElse: [
			{
				If: '"${env:ENABLE_XRAY}" === "true"',
				Set: {
					'functions.eventLambda.tracing': 'Active',
					'custom.warmup.default.tracing': 'Active',
				},
			},
			{
				// One writer for both stages' builds: the definitions job, its bucket and its alarms exist in prod only.
				If: '"${self:provider.stage}" !== "prod"',
				Exclude: [
					'functions.clamavDefinitions',
					'resources.Resources.ClamavDefinitionsBucket',
					'resources.Resources.ClamavDefinitionsBucketPolicy',
					'resources.Resources.ClamavDefinitionsStaleAlarm',
					'resources.Resources.ClamavDefinitionsQuietAlarm',
					'resources.Resources.ClamavDefinitionsJobAlarm',
					'resources.Outputs.ClamavDefinitionsBucketName',
				],
			},
		],
		prune: {
			automatic: true,
			number: 5,
		},
		tagging: {
			prod: 'prod',
			stg: 'dev',
		},
		customCertificate: {
			certificateName: '${self:custom.webDomain}',
			hostedZoneNames: '${self:custom.domain}.',
			rewriteRecords: false,
		},
	},
	provider: {
		name: 'aws',
		profile: '${env:AWS_PROFILE, "default"}',
		runtime: 'nodejs${file(./.node-version)}.x',
		architecture: 'arm64',
		stackName: '${self:service}-${self:custom.stage}-serverless',
		stage: '${self:custom.stage}',
		region: '${self:custom.region}',
		deploymentMethod: 'direct',
		deploymentBucket: {
			name: '${self:service}.${self:custom.region}.deploys',
			blockPublicAccess: true,
			serverSideEncryption: 'AES256',
		},
		deploymentPrefix: 'serverless',
		s3: {
			scanner: {
				name: '${self:custom.webDomain}',
				accessControl: 'Private',
				bucketEncryption: {
					ServerSideEncryptionConfiguration: [
						{
							ServerSideEncryptionByDefault: { SSEAlgorithm: 'AES256' },
						},
					],
				},
				versioningConfiguration: {
					Status: 'Enabled',
				},
				corsConfiguration: {
					CorsRules: [
						{
							AllowedHeaders: ['Authorization'],
							AllowedMethods: ['GET', 'POST', 'PUT'],
							AllowedOrigins: ['*'],
							ExposedHeaders: ['Date', 'ETag', 'x-amz-checksum-sha256'],
							MaxAge: 3000,
						},
					],
				},
				publicAccessBlockConfiguration: {
					BlockPublicAcls: true,
					BlockPublicPolicy: true,
					IgnorePublicAcls: true,
					RestrictPublicBuckets: true,
				},
				// lifecycleConfiguration lives in resources/s3/extensions.yml: osls's schema rejects the noncurrent-version rules.
			},
		},
		iam: {
			// The scanner's own role per stage, not a shared one: ClamAV parses untrusted uploads, so the function may only
			// read and tag files in its bucket's quarantine/. The framework adds the log group permissions itself.
			role: {
				name: '${self:service}-${self:custom.stage}-scanner',
				statements: [
					{
						Effect: 'Allow',
						Action: ['s3:GetObject', 's3:PutObjectTagging'],
						Resource: 'arn:aws:s3:::${self:custom.webDomain}/quarantine/*',
					},
				],
			},
			deploymentRole: '${env:CFN_ROLE}',
		},
		environment: {
			NODE_OPTIONS: '--enable-source-maps',
			POWERTOOLS_LOGGER_LOG_EVENT: true,
			// POWERTOOLS_LOGGER_SAMPLE_RATE: 1,
			// POWERTOOLS_TRACER_CAPTURE_RESPONSE: 'false',
			// POWERTOOLS_TRACE_ENABLED: '${env:ENABLE_XRAY, false}',
		},
		tags: {
			app: '${self:service}',
			env: '${self:custom.tagging.${self:provider.stage}}',
			region: 'global',
			team: 'engineering',
		},
		logRetentionInDays: 1827,
		logs: {
			httpApi: false,
			restApi: false,
			frameworkLambda: true,
		},
	},
	package: {
		individually: true,
		// patterns: ['!config/**', '!package.json'],
	},
	functions: {
		eventLambda: {
			image: {
				uri: scannerImageUri,
			},
			name: '${self:service}-${self:provider.stage}-event',
			description: '${self:service} Event - ${self:provider.stage}',
			// package: {
			// 	patterns: ['config/**', 'package.json'],
			// },
			memorySize: 4096,
			timeout: 300,
			events: [
				{
					s3: {
						bucket: 'scanner',
						event: 's3:ObjectCreated:*',
						rules: [{ prefix: 'quarantine/' }],
					},
				},
			],
		},
		// Every 4 hours, cvdupdate (ClamAV's own mirror tool) checks the ClamAV CDN and the set in S3 is updated when
		// something changed. ClamAV asks mirrors to check at most hourly and to keep their client uuid (in state.json).
		clamavDefinitions: {
			name: '${self:service}-${self:provider.stage}-clamav-definitions',
			description: '${self:service} ClamAV definitions to S3 - ${self:provider.stage}',
			runtime: 'python3.13',
			handler: 'handler.handler',
			// Built by clamav-definitions/build.sh (run it before a prod deploy).
			package: { artifact: '.build-definitions/clamav-definitions.zip' },
			memorySize: 1024,
			ephemeralStorageSize: 2048,
			timeout: 600,
			// One run at a time, and no automatic retry of a failed run: the next schedule retries, so CDN traffic stays at
			// one check per 4 hours even while something fails.
			reservedConcurrency: 1,
			maximumRetryAttempts: 0,
			warmup: { default: { enabled: false } },
			// Private subnets behind a NAT with one Elastic IP, so ClamAV's CDN sees your own address, not shared Lambda
			// ones. Values: the VPC_* variables. "null" keeps staging (which
			// excludes this function after variables resolve) deployable and makes a prod deploy without them fail.
			// serverless-iam-roles-per-function adds AWSLambdaVPCAccessExecutionRole to the job's role for the ENIs.
			vpc: {
				securityGroupIds: ['${env:VPC_SECURITY_GROUP, "null"}'],
				subnetIds: ['${env:VPC_SUBNET_1, "null"}', '${env:VPC_SUBNET_2, "null"}'],
			},
			environment: {
				DEFINITIONS_BUCKET: '${self:custom.clamavDefinitions.bucket}',
				DEFINITIONS_PREFIX: '${self:custom.clamavDefinitions.prefix}',
				METRIC_NAMESPACE: 'S3Scanner',
			},
			// Its own role (the bucket policy lets only this role write): read and write the job's prefix, list the bucket
			// (so a missing state.json reads as 404, not 403). The metrics go out as a log line, so no PutMetricData.
			iamRoleStatementsName: '${self:custom.clamavDefinitions.jobRole}',
			iamRoleStatements: [
				{
					Effect: 'Allow',
					Action: ['s3:GetObject', 's3:GetObjectVersion', 's3:PutObject', 's3:DeleteObject'],
					Resource: 'arn:aws:s3:::${self:custom.clamavDefinitions.bucket}/${self:custom.clamavDefinitions.prefix}/*',
				},
				{
					Effect: 'Allow',
					Action: 's3:ListBucket',
					Resource: 'arn:aws:s3:::${self:custom.clamavDefinitions.bucket}',
				},
			],
			events: [{ schedule: { rate: 'rate(4 hours)', description: 'ClamAV definitions check' } }],
		},
	},
	resources: [
		'${file(resources/cloudfront/resources.yml)}',
		'${file(resources/s3/extensions.yml)}',
		'${file(resources/clamav-definitions/resources.yml)}',
	],
};

export default serverlessConfiguration;
