import * as esbuild from 'esbuild';

await esbuild.build({
	entryPoints: ['src/eventLambda.mjs'],
	platform: 'node',
	target: 'esnext',
	format: 'esm',
	bundle: true,
	minify: true,
	sourcemap: true,
	keepNames: true,
	banner: {
		js: 'import {createRequire} from "node:module";const require = createRequire(import.meta.url);',
	},
	external: ['@aws-sdk/*'],
	outfile: '.build/eventLambda.js',
});
