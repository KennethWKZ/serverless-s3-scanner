# shellcheck shell=bash
# Sourced by fetch-definitions.sh and promote-image.sh; tested by their tests (pnpm run test:fetch-definitions, test:promote).
#
# definitions_freshness <bucket> <prefix> <db>=<version>...
# Prints one line saying how current the given versions are. Returns 1 when ClamAV has had a newer version for more than
# CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS (default 24), when the definitions job hasn't asked ClamAV for that long, or when its status.json can't be read.
# The age of daily.cvd is not the test: ClamAV sometimes publishes none for days.
definitions_freshness() {
	local bucket=$1 prefix=$2 max=${CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS:-24} file held error result
	shift 2
	[[ "$max" =~ ^[0-9]+$ ]] || { echo "CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS is not a whole number"; return 1; }
	held=$(printf '%s\n' "$@" | jq -Rn '[inputs | split("=") | {key: .[0], value: (.[1] | tonumber)}] | from_entries') || {
		echo "a definitions version is not a number"
		return 1
	}
	file=$(mktemp)
	if ! error=$(aws s3api get-object --bucket "$bucket" --key "$prefix/current/status.json" "$file" 2>&1 >/dev/null); then
		rm -f "$file"
		echo "s3://$bucket/$prefix/current/status.json could not be read: $(sed '/^$/d' <<<"$error" | tail -1)"
		return 1
	fi
	result=$(jq -r --argjson held "$held" --argjson max "$max" '
		def hours_since: (now - fromdate) / 3600;
		if .schema != 1 then error("unknown schema") else . end
		| .seen as $seen
		| (.checked_at | hours_since) as $checked
		| [ $held | to_entries[] | . as $h
			| ($seen[$h.key] // error("no versions for " + $h.key))
			| map(select(.version > $h.value)) | select(length > 0)
			| {db: $h.key, held: $h.value, latest: (max_by(.version).version), hours: (map(.first_seen | hours_since) | max)}
		] | max_by(.hours) as $behind
		| if $checked > $max then
			"stale\tthe definitions job last checked ClamAV \($checked | floor) hours ago (limit \($max)), so newer versions may be missing"
		elif $behind == null then "ok\tcurrent: ClamAV had nothing newer \($checked | floor) hours ago"
		else (if $behind.hours > $max then "stale" else "ok" end)
			+ "\t\($behind.db) \($behind.held) is behind ClamAV\u0027s \($behind.latest); a newer version has been out for \($behind.hours | floor) hours (limit \($max))"
		end' "$file" 2>/dev/null) || result=$'stale\tstatus.json is not in the format this script reads'
	rm -f "$file"
	echo "${result#*$'\t'}"
	[ "${result%%$'\t'*}" = ok ]
}
