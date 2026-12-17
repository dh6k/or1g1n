#!/usr/bin/env bash

set -euo pipefail

config_file=${1:-config.toml}
build_md=${2:-build.md}
build_dir=${3:-build}

err() {
	echo >&2 "[-] $1"
	if [ -n "${GITHUB_REPOSITORY-}" ]; then
		echo >&2 "::error::verify-build-outputs.sh [-] $1"
	fi
}

if [ ! -f "$config_file" ]; then
	err "Config file not found: $config_file"
	exit 1
fi

if [ ! -s "$build_md" ]; then
	err "Build manifest is missing or empty: $build_md"
	exit 1
fi

if [ ! -d "$build_dir" ]; then
	err "Build directory not found: $build_dir"
	exit 1
fi

arch=$(uname -m)
if [ "$arch" = aarch64 ]; then
	arch=arm64
elif [ "${arch:0:5}" = "armv7" ]; then
	arch=arm
fi
toml_bin="./bin/toml/tq-${arch}"

if [ "${config_file##*.}" = "toml" ]; then
	cfg_json=$("$toml_bin" --output json --file "$config_file" .)
elif [ "${config_file##*.}" = "json" ]; then
	cfg_json=$(cat "$config_file")
else
	err "Unsupported config file extension: $config_file"
	exit 1
fi

def_rv_brand=$(jq -r '."rv-brand" // "ReVanced"' <<<"$cfg_json")

find_built_version() {
	local target_table=$1 line version
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%$'\r'}
		if [[ $line == "${target_table}: "* ]]; then
			version=${line#"${target_table}: "}
			version=${version%%[[:space:]]*}
			printf '%s\n' "$version"
			return 0
		fi
	done <"$build_md"
	return 1
}

verify_variant() {
	local variant_table=$1 app_name=$2 rv_brand=$3 build_mode=$4 variant_arch=$5
	local version version_f app_name_l rv_brand_f arch_f expected_apk expected_module
	local ok=0

	if ! version=$(find_built_version "$variant_table") || [ -z "$version" ]; then
		err "Missing version entry for enabled channel '${variant_table}' in ${build_md}"
		return 1
	fi

	app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	rv_brand_f=${rv_brand,,}
	rv_brand_f=${rv_brand_f// /-}
	arch_f=${variant_arch// /}
	version_f=${version// /}
	version_f=${version_f#v}

	if [ "$build_mode" = "apk" ] || [ "$build_mode" = "both" ]; then
		expected_apk="${build_dir}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ ! -s "$expected_apk" ]; then
			err "Missing or empty APK for enabled channel '${variant_table}': ${expected_apk}"
			ok=1
		elif ! sig_op=$(java --enable-native-access=ALL-UNNAMED -jar ./bin/apksigner.jar verify "$expected_apk" 2>&1); then
			err "APK signature verification failed for '${variant_table}' (${expected_apk}): ${sig_op}"
			ok=1
		fi
	fi

	if [ "$build_mode" = "module" ] || [ "$build_mode" = "both" ]; then
		expected_module="${build_dir}/${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		if [ ! -s "$expected_module" ]; then
			err "Missing or empty module for enabled channel '${variant_table}': ${expected_module}"
			ok=1
		fi
	fi

	if [ "$ok" -eq 0 ]; then
		echo "[+] Verified '${variant_table}' (version ${version})"
	fi
	return "$ok"
}

mapfile -t table_names < <(jq -r 'to_entries[] | select(.value | type == "object") | .key' <<<"$cfg_json")

checked=0
failed=0

for table_name in "${table_names[@]}"; do
	[ -n "$table_name" ] || continue
	table_json=$(jq -c --arg key "$table_name" '.[$key]' <<<"$cfg_json")

	enabled=$(jq -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$table_json")
	if [ "$enabled" = "false" ]; then
		continue
	fi

	checked=$((checked + 1))
	app_name=$(jq -r --arg fallback "$table_name" '."app-name" // $fallback' <<<"$table_json")
	rv_brand=$(jq -r --arg fallback "$def_rv_brand" '."rv-brand" // $fallback' <<<"$table_json")
	build_mode=$(jq -r '."build-mode" // "apk"' <<<"$table_json")
	table_arch=$(jq -r '.arch // "all"' <<<"$table_json")

	if [ "$table_arch" = "both" ]; then
		verify_variant "${table_name} (arm64-v8a)" "$app_name" "$rv_brand" "$build_mode" "arm64-v8a" || failed=1
		verify_variant "${table_name} (arm-v7a)" "$app_name" "$rv_brand" "$build_mode" "arm-v7a" || failed=1
	else
		verify_variant "$table_name" "$app_name" "$rv_brand" "$build_mode" "$table_arch" || failed=1
	fi
done

if [ "$checked" -eq 0 ]; then
	err "No enabled channels found in ${config_file}"
	exit 1
fi

if [ "$failed" -ne 0 ]; then
	err "Build completeness check failed; aborting before release creation and update branch push."
	exit 1
fi

echo "[+] All ${checked} enabled channel(s) verified."
