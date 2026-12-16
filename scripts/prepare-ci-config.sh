#!/usr/bin/env bash

set -euo pipefail

config_toml=${1:-config.toml}
output_json=${2:-config.json}
brave_version=${BRAVE_VERSION-}
brave_beta_version=${BRAVE_BETA_VERSION-}

if [ ! -f "$config_toml" ]; then
	echo >&2 "Config file not found: $config_toml"
	exit 1
fi

if [ -z "$brave_version" ] && [ -z "$brave_beta_version" ]; then
	rm -f "$output_json"
	exit 0
fi

arch=$(uname -m)
if [ "$arch" = aarch64 ]; then
	arch=arm64
elif [ "${arch:0:5}" = "armv7" ]; then
	arch=arm
fi
toml_bin="./bin/toml/tq-${arch}"

ci_cfg=$("$toml_bin" --output json --file "$config_toml" .)

if [ -n "$brave_version" ]; then
	ci_cfg=$(jq --arg version "$brave_version" '
		if has("Brave") and (.Brave | type == "object") and ((.Brave.enabled // true) != false) then
			.Brave.version = $version
		else
			.
		end
	' <<<"$ci_cfg")
fi

if [ -n "$brave_beta_version" ]; then
	ci_cfg=$(jq --arg version "$brave_beta_version" '
		if has("Brave-Beta") and (."Brave-Beta" | type == "object") and ((."Brave-Beta".enabled // true) != false) then
			."Brave-Beta".version = $version
		else
			.
		end
	' <<<"$ci_cfg")
fi

printf '%s\n' "$ci_cfg" >"$output_json"
