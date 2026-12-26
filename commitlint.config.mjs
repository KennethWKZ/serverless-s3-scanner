/** Commitlint config: conventional commits, plus local `body-*` rules for the commit body. */

/** Footer tokens end the body — `BREAKING CHANGE: …`, `Refs: …`, `Closes #12`. */
const FOOTER_LINE = /^(BREAKING[ -]CHANGE|[\w-]+)(: | #)/;

/** Leading token allowed to be uppercase despite the lowercase-bullet rule: acronyms and backticked code. */
const BULLET_EXEMPT_LEAD = /^(?:`|[A-Z0-9]{2,}\b)/;

const META_PHRASES = ['this commit', 'this change', 'this pr', 'this update', 'this patch'];

const IDENTIFIER_PATTERNS = [
	{ label: 'file path', re: /\b[\w./-]+\.(?:ts|tsx|js|mjs|cjs|json|ya?ml|md|sh)\b/g },
	{ label: 'function call', re: /\b\w+\(\)/g },
	{ label: 'dotted config path', re: /\b[a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*){2,}\b/g },
	{ label: 'camelCase identifier', re: /\b[a-z]+[A-Z]\w*\b/g },
];

/**
 * Body lines only: everything after the first blank line, minus git comments, minus the footer block.
 * Read off `raw` rather than `parsed.body` so footer/trailer parsing quirks can't hide a prose line.
 */
const bodyLines = ({ raw = '' }) => {
	const lines = raw.replace(/\r\n/g, '\n').split('\n');
	const blank = lines.indexOf('');
	if (blank === -1) return [];

	const rest = lines.slice(blank + 1).filter((line) => !line.startsWith('#'));
	const footerAt = rest.findIndex((line) => FOOTER_LINE.test(line));
	const body = footerAt === -1 ? rest : rest.slice(0, footerAt);

	return body.filter((line) => line.trim() !== '');
};

const plugin = {
	rules: {
		/** Every body line is a `- ` bullet — no prose paragraphs, no soft-wrapped continuation lines. */
		'body-dash-bullets': (parsed) => {
			const offenders = bodyLines(parsed).filter((line) => !line.startsWith('- '));
			return [
				offenders.length === 0,
				`body must be dash bullets only — every line after the blank separator starts with "- ". Offending line(s):\n${offenders
					.map((line) => `  ${line}`)
					.join('\n')}\nWrap a long bullet by continuing on the next "- " bullet, never by soft-wrapping prose.`,
			];
		},

		/** Bullets start lowercase — acronyms (`API`, `TTL`) and backticked code are exempt. */
		'body-bullet-lowercase': (parsed) => {
			const offenders = bodyLines(parsed)
				.filter((line) => line.startsWith('- '))
				.map((line) => line.slice(2))
				.filter((text) => /^[A-Z]/.test(text) && !BULLET_EXEMPT_LEAD.test(text));
			return [
				offenders.length === 0,
				`each bullet starts with a lowercase letter. Offending bullet(s):\n${offenders.map((t) => `  - ${t}`).join('\n')}`,
			];
		},

		/** Ban self-referential filler — the commit is the change, saying so adds nothing. */
		'body-no-meta-phrases': (parsed) => {
			const haystack = bodyLines(parsed).join('\n').toLowerCase();
			const found = META_PHRASES.filter((phrase) => haystack.includes(phrase));
			return [found.length === 0, `drop self-referential phrasing: ${found.map((p) => `"${p}"`).join(', ')}`];
		},

		/** Warn on code identifiers — the body says what changed and why, the diff says where. */
		'body-no-code-identifiers': (parsed) => {
			const haystack = bodyLines(parsed).join('\n');
			const found = IDENTIFIER_PATTERNS.flatMap(({ label, re }) => (haystack.match(re) ?? []).map((hit) => `${hit} (${label})`));
			const unique = [...new Set(found)];
			return [
				unique.length === 0,
				`body should not name files, functions, or variables — describe the behaviour instead. Found: ${unique.join(', ')}`,
			];
		},
	},
};

export default {
	extends: ['@commitlint/config-conventional'],
	plugins: [plugin],

	/** Machine-generated commits have no authored body to lint. */
	ignores: [(message) => /^(Merge|Revert|fixup!|squash!|chore\(release\):)/.test(message)],

	rules: {
		// --- subject line ---
		'header-max-length': [2, 'always', 72],
		'subject-case': [
			0,
			'never',
			['lower-case', 'upper-case', 'camel-case', 'kebab-case', 'pascal-case', 'sentence-case', 'snake-case', 'start-case'],
		],
		'type-enum': [2, 'always', ['build', 'chore', 'ci', 'docs', 'feat', 'fix', 'perf', 'refactor', 'revert', 'style', 'test', 'wip']],

		// --- body ---
		'body-leading-blank': [2, 'always'],
		'body-max-line-length': [2, 'always', 100],
		'body-dash-bullets': [2, 'always'],
		'body-bullet-lowercase': [2, 'always'],
		'body-no-meta-phrases': [2, 'always'],
		'body-no-code-identifiers': [1, 'always'],
	},
};
