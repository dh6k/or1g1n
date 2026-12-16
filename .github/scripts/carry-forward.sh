#!/usr/bin/env bash

set -euo pipefail
shopt -s nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# shellcheck source=../../utils.sh
source "${REPO_ROOT}/utils.sh"
BIN_DIR="${REPO_ROOT}/bin"
set_prebuilts

usage() {
	echo >&2 "Usage:"
	echo >&2 "  $0 prepare <full_config> <partial_config> <prev_manifest> <prev_tag> <carry_dir>"
	echo >&2 "  $0 finalize <full_config> <new_manifest> <build_dir> [prev_manifest] [carry_dir]"
	exit 1
}

manifest_get_version() {
	local manifest=$1 entry_key=$2 line version
	[ -f "$manifest" ] || return 1
	while IFS= read -r line; do
		line=${line%$'\r'}
		if [ -z "$line" ] || [[ "$line" == "Or1g1n Brave build"* ]] || [[ "$line" == "Patches and tools:"* ]]; then
			break
		fi
		if [[ "$line" == "${entry_key}: "* ]]; then
			version=${line#"${entry_key}: "}
			version=${version%%[[:space:]]*}
			if [ -n "$version" ]; then
				printf '%s\n' "$version"
				return 0
			fi
		fi
	done <"$manifest"
	return 1
}

manifest_extract_footer() {
	local manifest=$1
	awk '
		!found && ($0 ~ /^[[:space:]]*$/ || $0 ~ /^Or1g1n Brave build/ || $0 ~ /^Patches and tools:/) {
			found = 1
		}
		found { print }
	' "$manifest"
}

table_entry_specs() {
	local table_name=$1 t=$2 def_rv_brand=$3
	local app_name rv_brand arch build_mode
	app_name=$(toml_get "$t" app-name) || app_name=$table_name
	rv_brand=$(toml_get "$t" rv-brand) || rv_brand=$def_rv_brand
	arch=$(toml_get "$t" arch) || arch="all"
	build_mode=$(toml_get "$t" build-mode) || build_mode="apk"

	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local rv_brand_f=${rv_brand,,}
	rv_brand_f=${rv_brand_f// /-}

	if [ "$arch" = "both" ]; then
		printf '%s\t%s\t%s\t%s\t%s\n' "${table_name} (arm64-v8a)" "$app_name_l" "$rv_brand_f" "arm64-v8a" "$build_mode"
		printf '%s\t%s\t%s\t%s\t%s\n' "${table_name} (arm-v7a)" "$app_name_l" "$rv_brand_f" "arm-v7a" "$build_mode"
	else
		local arch_f=${arch// /}
		printf '%s\t%s\t%s\t%s\t%s\n' "$table_name" "$app_name_l" "$rv_brand_f" "$arch_f" "$build_mode"
	fi
}

entry_asset_names() {
	local app_name_l=$1 rv_brand_f=$2 version=$3 arch_f=$4 build_mode=$5
	local version_f=${version// /}
	version_f=${version_f#v}
	if [ "$build_mode" = "apk" ] || [ "$build_mode" = "both" ]; then
		printf '%s\n' "${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
	fi
	if [ "$build_mode" = "module" ] || [ "$build_mode" = "both" ]; then
		printf '%s\n' "${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
	fi
}

entry_asset_globs() {
	local app_name_l=$1 rv_brand_f=$2 arch_f=$3 build_mode=$4
	if [ "$build_mode" = "apk" ] || [ "$build_mode" = "both" ]; then
		printf '%s\n' "${app_name_l}-${rv_brand_f}-v*-${arch_f}.apk"
	fi
	if [ "$build_mode" = "module" ] || [ "$build_mode" = "both" ]; then
		printf '%s\n' "${app_name_l}-${rv_brand_f}-module-v*-${arch_f}.zip"
	fi
}

cmd_prepare() {
	[ $# -eq 5 ] || usage
	local full_config=$1 partial_config=$2 prev_manifest=$3 prev_tag=$4 carry_dir=$5

	toml_prep "$full_config" || abort "could not load config '${full_config}'"
	local full_json=$__TOML__
	local main_config_t def_rv_brand
	main_config_t=$(toml_get_table_main)
	def_rv_brand=$(toml_get "$main_config_t" rv-brand) || def_rv_brand="ReVanced"

	[ -f "$partial_config" ] || abort "partial config '${partial_config}' not found"
	local partial_json
	partial_json=$(cat "$partial_config")

	rm -rf "$carry_dir"
	mkdir -p "$carry_dir"
	local carried_list="${carry_dir}/carried_channels.txt"
	: >"$carried_list"

	local release_assets_json="[]"
	if [ -n "$prev_tag" ]; then
		if ! release_assets_json=$(gh release view "$prev_tag" --json assets -q '[.assets[].name]' 2>/dev/null); then
			wpr "Could not inspect assets for previous release '${prev_tag}'; unchanged channels will be rebuilt."
			release_assets_json="[]"
		fi
	else
		wpr "No previous release tag found; unchanged channels will be rebuilt."
	fi

	local fallback_tables=()
	local table_name t enabled
	for table_name in $(toml_get_table_names); do
		[ -z "$table_name" ] && continue
		t=$(toml_get_table "$table_name")
		enabled=$(toml_get "$t" enabled) || enabled=true
		[ "$enabled" = "false" ] && continue

		if jq -e --arg k "$table_name" 'has($k)' <<<"$partial_json" >/dev/null; then
			continue
		fi

		local can_carry=true
		local channel_assets=()
		local entry_key app_name_l rv_brand_f arch_f build_mode version asset_name
		while IFS=$'\t' read -r entry_key app_name_l rv_brand_f arch_f build_mode; do
			if ! version=$(manifest_get_version "$prev_manifest" "$entry_key"); then
				wpr "Previous manifest '${prev_manifest}' is missing version for '${entry_key}'; falling back to building '${table_name}'."
				can_carry=false
				break
			fi
			while IFS= read -r asset_name; do
				[ -z "$asset_name" ] && continue
				if ! jq -e --arg name "$asset_name" 'index($name) != null' <<<"$release_assets_json" >/dev/null; then
					wpr "Asset '${asset_name}' not found in release '${prev_tag:-<none>}'; falling back to building '${table_name}'."
					can_carry=false
					break 2
				fi
				channel_assets+=("$asset_name")
			done < <(entry_asset_names "$app_name_l" "$rv_brand_f" "$version" "$arch_f" "$build_mode")
		done < <(table_entry_specs "$table_name" "$t" "$def_rv_brand")

		if [ "$can_carry" = true ] && [ "${#channel_assets[@]}" -gt 0 ]; then
			for asset_name in "${channel_assets[@]}"; do
				pr "Carrying forward '${asset_name}' from release '${prev_tag}'"
				if ! gh release download "$prev_tag" --pattern "$asset_name" --dir "$carry_dir" --clobber || [ ! -s "${carry_dir}/${asset_name}" ]; then
					wpr "Failed to download '${asset_name}' from release '${prev_tag}'; falling back to building '${table_name}'."
					can_carry=false
					break
				fi
			done
		fi

		if [ "$can_carry" = true ]; then
			printf '%s\n' "$table_name" >>"$carried_list"
		else
			for asset_name in "${channel_assets[@]+"${channel_assets[@]}"}"; do
				rm -f "${carry_dir}/${asset_name}"
			done
			fallback_tables+=("$table_name")
		fi
	done

	if [ "${#fallback_tables[@]}" -gt 0 ]; then
		local fb_json
		fb_json=$(printf '%s\n' "${fallback_tables[@]}" | jq -R . | jq -s .)
		jq --argjson partial "$partial_json" --argjson fb "$fb_json" '
			to_entries
			| map(select(
				.key as $k
				| (.value | type != "object")
				or ($partial | has($k))
				or ($fb | index($k) != null)
			))
			| from_entries
		' <<<"$full_json" >"${partial_config}.tmp"
		mv -f "${partial_config}.tmp" "$partial_config"
		pr "Added fallback channels to '${partial_config}': ${fallback_tables[*]}"
	fi
}

cmd_finalize() {
	[ $# -ge 3 ] && [ $# -le 5 ] || usage
	local full_config=$1 new_manifest=$2 build_dir=$3 prev_manifest=${4-} carry_dir=${5-}

	[ -f "$new_manifest" ] || abort "new manifest '${new_manifest}' not found"
	[ -d "$build_dir" ] || abort "build directory '${build_dir}' not found"

	toml_prep "$full_config" || abort "could not load config '${full_config}'"
	local main_config_t def_rv_brand
	main_config_t=$(toml_get_table_main)
	def_rv_brand=$(toml_get "$main_config_t" rv-brand) || def_rv_brand="ReVanced"

	declare -A carried_map=()
	if [ -n "$carry_dir" ] && [ -f "${carry_dir}/carried_channels.txt" ]; then
		local ch
		while IFS= read -r ch; do
			[ -n "$ch" ] && carried_map["$ch"]=1
		done <"${carry_dir}/carried_channels.txt"
	fi

	local merged_lines=""
	local table_name t enabled
	for table_name in $(toml_get_table_names); do
		[ -z "$table_name" ] && continue
		t=$(toml_get_table "$table_name")
		enabled=$(toml_get "$t" enabled) || enabled=true
		[ "$enabled" = "false" ] && continue

		local entry_key app_name_l rv_brand_f arch_f build_mode version asset_name glob_pat
		while IFS=$'\t' read -r entry_key app_name_l rv_brand_f arch_f build_mode; do
			if version=$(manifest_get_version "$new_manifest" "$entry_key"); then
				while IFS= read -r asset_name; do
					[ -z "$asset_name" ] && continue
					if [ ! -s "${build_dir}/${asset_name}" ]; then
						epr "Expected rebuilt asset '${build_dir}/${asset_name}' for '${entry_key}' is missing."
						exit 1
					fi
				done < <(entry_asset_names "$app_name_l" "$rv_brand_f" "$version" "$arch_f" "$build_mode")
				merged_lines+="${entry_key}: ${version}  "$'\n'
			elif [[ -v carried_map["$table_name"] ]] && [ -n "$prev_manifest" ] && version=$(manifest_get_version "$prev_manifest" "$entry_key"); then
				while IFS= read -r asset_name; do
					[ -z "$asset_name" ] && continue
					if [ ! -s "${carry_dir}/${asset_name}" ]; then
						epr "Expected carried-forward asset '${carry_dir}/${asset_name}' for '${entry_key}' is missing."
						exit 1
					fi
					cp -f "${carry_dir}/${asset_name}" "${build_dir}/${asset_name}"
				done < <(entry_asset_names "$app_name_l" "$rv_brand_f" "$version" "$arch_f" "$build_mode")
				merged_lines+="${entry_key}: ${version}  "$'\n'
			else
				epr "Channel '${entry_key}' is missing from both the current build and carried-forward assets; aborting before publishing an incomplete release."
				exit 1
			fi

			while IFS= read -r glob_pat; do
				[ -z "$glob_pat" ] && continue
				local matches=( "${build_dir}"/${glob_pat} )
				if [ "${#matches[@]}" -ne 1 ]; then
					epr "Expected exactly 1 asset matching '${glob_pat}' in '${build_dir}', found ${#matches[@]}: ${matches[*]}"
					exit 1
				fi
			done < <(entry_asset_globs "$app_name_l" "$rv_brand_f" "$arch_f" "$build_mode")
		done < <(table_entry_specs "$table_name" "$t" "$def_rv_brand")
	done

	local footer
	footer=$(manifest_extract_footer "$new_manifest")

	local merged_tmp="${new_manifest}.merged.tmp"
	{
		printf '%s' "$merged_lines"
		if [ -n "$footer" ]; then
			printf '%s\n' "$footer"
		fi
	} >"$merged_tmp"
	mv -f "$merged_tmp" "$new_manifest"
	pr "Merged manifest and verified all enabled channel assets in '${build_dir}'"
}

case "${1-}" in
	prepare)
		shift
		cmd_prepare "$@"
		;;
	finalize)
		shift
		cmd_finalize "$@"
		;;
	*)
		usage
		;;
esac
