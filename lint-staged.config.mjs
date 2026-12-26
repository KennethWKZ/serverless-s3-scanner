export default {
	'**/*.mjs': [() => 'pnpm lint'],
	'**/*.{js,mjs,cjs,json,yaml,yml,md}': [() => 'pnpm format'],
};
