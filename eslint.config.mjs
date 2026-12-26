import { join } from 'node:path';

import eslint from '@eslint/js';
import stylistic from '@stylistic/eslint-plugin';
import { defineConfig, includeIgnoreFile } from 'eslint/config';
import eslintImportX from 'eslint-plugin-import-x';
import eslintPluginPrettierRecommended from 'eslint-plugin-prettier/recommended';
import simpleImportSort from 'eslint-plugin-simple-import-sort';
import unusedImports from 'eslint-plugin-unused-imports';
import globals from 'globals';

export default defineConfig([
	{
		ignores: [
			'.esbuild/**',
			'.build/**',
			'node_modules',
			'dist',
			'*.svg',
			'*.ico',
			'*.json',
			'.gitignore',
			'*.md',
			'*.log',
			'*.locks',
			'.worktrees/**',
		],
	},

	includeIgnoreFile(join(import.meta.dirname, '.gitignore')),

	{
		files: ['**/*.mjs'],
		extends: [eslint.configs.recommended, eslintImportX.flatConfigs.recommended, eslintPluginPrettierRecommended],

		plugins: {
			'@stylistic': stylistic,
			'unused-imports': unusedImports,
			'simple-import-sort': simpleImportSort,
		},

		languageOptions: {
			globals: {
				...globals.node,
			},

			ecmaVersion: 'latest',
			sourceType: 'module',
		},

		settings: {
			'import-x/resolver': {
				node: true,
			},
		},

		rules: {
			'@stylistic/quotes': ['error', 'single', { avoidEscape: true }],
			'@stylistic/brace-style': ['error'],
			'array-bracket-newline': ['error', 'consistent'],
			'array-callback-return': 'off',
			'array-element-newline': ['error', 'consistent'],
			'arrow-parens': ['off', 'always'],
			'brace-style': 'off',
			complexity: 'off',
			'constructor-super': 'error',
			curly: 'off',
			'eol-last': 'off',
			eqeqeq: ['error', 'smart'],
			'guard-for-in': 'error',
			'id-blacklist': 'off',
			'id-match': 'off',
			'max-classes-per-file': 'off',

			'max-len': [
				'warn',
				{
					code: 200,
				},
			],

			'new-parens': 'error',
			'no-bitwise': 'error',
			'no-caller': 'error',
			'no-cond-assign': 'error',
			'no-console': 'warn',
			'no-debugger': 'error',
			'no-empty': 'off',
			'no-eval': 'error',
			'no-fallthrough': 'off',
			'no-invalid-this': 'off',
			'no-new-wrappers': 'error',
			'no-return-await': 'error',
			'no-throw-literal': 'error',
			'no-trailing-spaces': 'error',
			'no-undef-init': 'error',
			'no-underscore-dangle': 'off',
			'no-unsafe-finally': 'error',
			'no-unused-labels': 'error',
			'no-unused-vars': 'off',
			'no-useless-catch': 'off',
			'no-useless-escape': 'off',
			'no-var': 'error',
			'object-shorthand': 'error',
			'one-var': ['off', 'never'],
			'prefer-const': 'error',

			'prettier/prettier': ['warn'],

			'quote-props': ['error', 'as-needed'],
			radix: 'error',
			'import-x/default': 'off',
			'import-x/no-named-as-default': 'off',
			'import-x/no-named-as-default-member': 'off',
			'import-x/no-unresolved': 'off',
			'simple-import-sort/exports': 'error',
			'simple-import-sort/imports': [
				'error',
				{
					groups: [
						['^\\u0000'],
						['^node:'],
						['^@?\\w'],
						[
							'^utils(/.*|$)',
							'^aws(/.*|$)',
							'^(@config|@logger|controllers|services|repos|apis|models|errors|common)(/.*|$)',
							'^routers(/.*|$)',
							'^app(/.*|$)',
						],
						['^\\.\\.(?!/?$)', '^\\.\\./?$'],
						['^\\./(?=.*/)(?!/?$)', '^\\.(?!/?$)', '^\\./?$'],
					],
				},
			],

			'spaced-comment': [
				'error',
				'always',
				{
					markers: ['/'],
				},
			],

			'unused-imports/no-unused-imports': 'error',

			'unused-imports/no-unused-vars': [
				'off',
				{
					args: 'after-used',
					argsIgnorePattern: '^_',
					vars: 'all',
					varsIgnorePattern: '^_',
				},
			],

			'use-isnan': 'error',
			'valid-typeof': 'off',
		},
	},
]);
