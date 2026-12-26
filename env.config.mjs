import { basename } from 'node:path';

import config from 'config';

export default class GenerateAppEnvs {
	constructor(serverless, options, { log, progress }) {
		this.serverless = serverless;
		this.options = options;
		this.log = log;
		this.generateAppEnvProgress = progress.create({ message: 'Start to generating lambda environment variables' });
		this.hooks = {
			initialize: () => this.init(),
			'before:package:createDeploymentArtifacts': () => this.beforePackage(),
		};
	}

	init() {
		// By name, not position: the source order shifts with NODE_ENV, local.json, NODE_CONFIG and instance files.
		const envMap = config.util.getConfigSources().find(({ name }) => basename(name) === 'custom-environment-variables.json');
		if (!envMap) {
			throw new this.serverless.classes.Error(
				'node-config loaded no custom-environment-variables.json, so no Lambda environment variable can be mapped',
			);
		}
		const envs = JSON.parse(envMap.original);
		const envJson = {};

		const transformEnvKeys = (obj, envObject) =>
			Object.values(obj).forEach((value) => {
				if (typeof value === 'string') {
					if (envObject[value]) {
						envJson[value] = envObject[value];
					}
				} else {
					if (value['__name']) {
						if (envObject[value['__name']]) {
							envJson[value['__name']] = envObject[value['__name']];
						}
					} else {
						transformEnvKeys(value, envObject);
					}
				}
			});

		transformEnvKeys(envs, process.env);

		// Without a NODE_ENV matching the stage the Lambda loads config/default.json instead of the stage's file.
		const [command] = this.serverless.processedInput?.commands ?? [];
		const stage = this.options.stage ?? this.serverless.service?.provider?.stage;
		const stageEnv = /^prod(-|$)/.test(stage) ? 'production' : /^stg(-|$)/.test(stage) ? 'staging' : undefined;
		if (['deploy', 'package'].includes(command) && (!stageEnv || process.env.NODE_ENV !== stageEnv)) {
			throw new this.serverless.classes.Error(
				`NODE_ENV=${process.env.NODE_ENV || '(unset)'} cannot deploy stage ${stage}; it needs ${stageEnv ?? 'a stg or prod stage'}`,
			);
		}

		this.serverless.configurationInput.provider.environment = { ...this.serverless.configurationInput.provider.environment, ...envJson };

		this.generateAppEnvProgress.remove();

		// Names only: the values can be secrets and this output lands in the CI log.
		this.log.info('Lambda environment variables: ', Object.keys(this.serverless.configurationInput.provider.environment ?? {}).join(', '));
		this.log.notice('Lambda environment variables generated success.');
	}

	beforePackage() {
		if (this.serverless.configurationInput.functions.warmUpPluginDefault) {
			this.serverless.configurationInput.functions.warmUpPluginDefault.skipEsbuild = true;
		}
	}
}
