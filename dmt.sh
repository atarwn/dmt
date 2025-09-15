#!/bin/bash
# DMT - Dumb Minimalist Tool (Enhanced with New AUR RPC API)
# Suckless AUR helper & pacman wrapper
# DWTFYW Public License
# Made by atarwn, enhanced with robustness improvements and new AUR RPC API

set -euo pipefail

readonly AUR_URL="https://aur.archlinux.org"
readonly RPC_URL="$AUR_URL/rpc"
readonly CACHE_DIR="$HOME/.cache/dmt"
readonly QUERY_CACHE_DIR="$CACHE_DIR/queries"
readonly QUERY_CACHE_TTL=300  # 5 minutes
readonly RELEASE="0"

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

declare -a TEMP_DIRS=()

cleanup() {
	local exit_code=$?
	if [[ ${#TEMP_DIRS[@]} -gt 0 ]]; then
		warn "Cleaning up temporary directories..."
		for dir in "${TEMP_DIRS[@]}"; do
			[[ -d "$dir" ]] && rm -rf "$dir"
		done
	fi
	exit $exit_code
}

trap cleanup ERR EXIT

die() {
	echo -e "${RED}error:${NC} $1" >&2
	exit 1
}

msg() {
	echo -e "${GREEN}==>${NC} ${BOLD}$1${NC}"
}

warn() {
	echo -e "${YELLOW}warning:${NC} $1" >&2
}

info() {
	echo -e "${BLUE}::${NC} $1"
}

usage() {
	cat <<EOF
DMT - Dumb Minimalist Tool for AUR $RELEASE
Usage: ${0##*/} <operation> [options] [packages]

Operations:
  -S[isucy] [packages]  Install packages (repos first, then AUR)
    -i                  Show package information
    -s                  Search packages  
    -u                  System upgrade (including AUR)
    -c                  Clean caches (pacman + DMT)
    -y                  Refresh package databases
  
  -G[d] [packages]      Clone AUR packages to current directory
    -d                  Include dependencies

Pacman operations (passed directly):
  -D, -F, -Q, -R, -T, -U [options] [packages]

EOF
}

check_root() {
	if [[ $EUID -eq 0 ]]; then
		die "Do not run as root"
	fi
}

check_base_devel() {
	if ! pacman -Qg base-devel &>/dev/null; then
		warn "base-devel group not fully installed"
		echo -e "${YELLOW}Install base-devel for AUR package building? [Y/n]${NC}"
		read -r response
		if [[ ! "$response" =~ ^[Nn]$ ]]; then
			sudo pacman -S --needed base-devel
		fi
	fi
}

get_cache_file() {
	local key="$1"
	echo "$QUERY_CACHE_DIR/$(echo -n "$key" | md5sum | cut -d' ' -f1)"
}

is_cache_valid() {
	local cache_file="$1"
	[[ -f "$cache_file" ]] && [[ $(($(date +%s) - $(stat -c %Y "$cache_file"))) -lt $QUERY_CACHE_TTL ]]
}

cached_curl() {
	local url="$1"
	local cache_file
	cache_file=$(get_cache_file "$url")
	
	if is_cache_valid "$cache_file"; then
		cat "$cache_file"
		return
	fi
	
	mkdir -p "$QUERY_CACHE_DIR"
	if curl -s "$url" | tee "$cache_file"; then
		return 0
	else
		[[ -f "$cache_file" ]] && rm "$cache_file"
		return 1
	fi
}

in_repos() {
	local pkg="$1"
	pacman -Si "$pkg" &>/dev/null
}

in_aur() {
	local pkg="$1"
	local response
	response=$(cached_curl "$RPC_URL/v5/info/$pkg")
	[[ $(echo "$response" | jq -r '.resultcount') -gt 0 ]]
}

aur_info() {
	local pkg="$1"
	cached_curl "$RPC_URL/v5/info/$pkg"
}

aur_info_multi() {
	local packages=("$@")
	local url="$RPC_URL/v5/info?"
	
	for pkg in "${packages[@]}"; do
		url="${url}arg[]=$(printf '%s' "$pkg" | jq -sRr @uri)&"
	done
	url="${url%&}"  # Remove trailing &
	
	cached_curl "$url"
}

aur_search() {
	local query="$1"
	local by="${2:-name-desc}"
	cached_curl "$RPC_URL/v5/search/$(printf '%s' "$query" | jq -sRr @uri)?by=$by"
}

aur_suggest() {
	local query="$1"
	cached_curl "$RPC_URL/v5/suggest/$(printf '%s' "$query" | jq -sRr @uri)"
}

aur_suggest_pkgbase() {
	local query="$1"
	cached_curl "$RPC_URL/v5/suggest-pkgbase/$(printf '%s' "$query" | jq -sRr @uri)"
}

get_aur_packages() {
	pacman -Qm | cut -d' ' -f1
}

search_packages() {
	local query="$1"

	msg "Searching repositories..."
	pacman -Ss "$query" 2>/dev/null || true

	echo
	msg "Searching AUR..."
	local response
	response=$(aur_search "$query")
	local count
	count=$(echo "$response" | jq -r '.resultcount')

	if [[ "$count" -gt 0 ]]; then
		echo "$response" | jq -r '.results[] | "aur/\(.Name) \(.Version)\n    \(.Description // "No description")"'
		
		if [[ ${#query} -le 3 ]]; then
			echo
			info "Suggestions:"
			local suggestions
			suggestions=$(aur_suggest "$query" 2>/dev/null || echo "[]")
			echo "$suggestions" | jq -r '.[]' | head -10 | sed 's/^/  /'
		fi
	else
		info "No AUR packages found"
		
		info "Suggestions:"
		local suggestions
		suggestions=$(aur_suggest "$query" 2>/dev/null || echo "[]")
		if [[ $(echo "$suggestions" | jq -r 'length') -gt 0 ]]; then
			echo "$suggestions" | jq -r '.[]' | head -10 | sed 's/^/  /'
		else
			echo "  No suggestions available"
		fi
	fi
}

show_info() {
	local pkg="$1"

	if in_repos "$pkg"; then
		pacman -Si "$pkg"
	elif in_aur "$pkg"; then
		local info_json
		info_json=$(aur_info "$pkg" | jq -r '.results[0]')

		echo -e "${BOLD}Repository      :${NC} aur"
		echo -e "${BOLD}Name            :${NC} $(echo "$info_json" | jq -r '.Name // "Unknown"')"
		echo -e "${BOLD}Version         :${NC} $(echo "$info_json" | jq -r '.Version // "Unknown"')"
		echo -e "${BOLD}Description     :${NC} $(echo "$info_json" | jq -r '.Description // "No description"')"
		echo -e "${BOLD}URL             :${NC} $(echo "$info_json" | jq -r '.URL // "None"')"
		echo -e "${BOLD}Package Base    :${NC} $(echo "$info_json" | jq -r '.PackageBase // "Unknown"')"
		echo -e "${BOLD}Maintainer      :${NC} $(echo "$info_json" | jq -r '.Maintainer // "Orphaned"')"
		
		local comaintainers
		comaintainers=$(echo "$info_json" | jq -r '.CoMaintainers[]?' 2>/dev/null | tr '\n' ' ' || true)
		[[ -n "$comaintainers" ]] && echo -e "${BOLD}Co-Maintainers  :${NC} $comaintainers"
		
		local first_submitted last_modified out_of_date
		first_submitted=$(echo "$info_json" | jq -r '.FirstSubmitted // empty')
		last_modified=$(echo "$info_json" | jq -r '.LastModified // empty')
		out_of_date=$(echo "$info_json" | jq -r '.OutOfDate // empty')
		
		[[ -n "$first_submitted" ]] && echo -e "${BOLD}First Submitted :${NC} $(date -d @"$first_submitted" 2>/dev/null || echo "Unknown")"
		[[ -n "$last_modified" ]] && echo -e "${BOLD}Last Modified   :${NC} $(date -d @"$last_modified" 2>/dev/null || echo "Unknown")"
		[[ -n "$out_of_date" && "$out_of_date" != "null" ]] && echo -e "${BOLD}Out of Date     :${NC} $(date -d @"$out_of_date" 2>/dev/null || echo "Yes")"
		
		echo -e "${BOLD}Votes           :${NC} $(echo "$info_json" | jq -r '.NumVotes // 0')"
		echo -e "${BOLD}Popularity      :${NC} $(printf "%.2f" $(echo "$info_json" | jq -r '.Popularity // 0'))"

		local deps makedeps optdeps checkdeps provides conflicts replaces groups keywords license
		deps=$(echo "$info_json" | jq -r '.Depends[]?' 2>/dev/null | tr '\n' ' ' || true)
		makedeps=$(echo "$info_json" | jq -r '.MakeDepends[]?' 2>/dev/null | tr '\n' ' ' || true)
		optdeps=$(echo "$info_json" | jq -r '.OptDepends[]?' 2>/dev/null | tr '\n' ' ' || true)
		checkdeps=$(echo "$info_json" | jq -r '.CheckDepends[]?' 2>/dev/null | tr '\n' ' ' || true)
		provides=$(echo "$info_json" | jq -r '.Provides[]?' 2>/dev/null | tr '\n' ' ' || true)
		conflicts=$(echo "$info_json" | jq -r '.Conflicts[]?' 2>/dev/null | tr '\n' ' ' || true)
		replaces=$(echo "$info_json" | jq -r '.Replaces[]?' 2>/dev/null | tr '\n' ' ' || true)
		groups=$(echo "$info_json" | jq -r '.Groups[]?' 2>/dev/null | tr '\n' ' ' || true)
		keywords=$(echo "$info_json" | jq -r '.Keywords[]?' 2>/dev/null | tr '\n' ' ' || true)
		license=$(echo "$info_json" | jq -r '.License[]?' 2>/dev/null | tr '\n' ' ' || true)
		
		[[ -n "$license" ]] && echo -e "${BOLD}Licenses        :${NC} $license"
		[[ -n "$groups" ]] && echo -e "${BOLD}Groups          :${NC} $groups"
		[[ -n "$provides" ]] && echo -e "${BOLD}Provides        :${NC} $provides"
		[[ -n "$deps" ]] && echo -e "${BOLD}Depends On      :${NC} $deps"
		[[ -n "$makedeps" ]] && echo -e "${BOLD}Make Depends    :${NC} $makedeps"
		[[ -n "$checkdeps" ]] && echo -e "${BOLD}Check Depends   :${NC} $checkdeps"
		[[ -n "$optdeps" ]] && echo -e "${BOLD}Optional Deps   :${NC} $optdeps"
		[[ -n "$conflicts" ]] && echo -e "${BOLD}Conflicts With  :${NC} $conflicts"
		[[ -n "$replaces" ]] && echo -e "${BOLD}Replaces        :${NC} $replaces"
		[[ -n "$keywords" ]] && echo -e "${BOLD}Keywords        :${NC} $keywords"
		
		local submitter
		submitter=$(echo "$info_json" | jq -r '.Submitter // empty')
		[[ -n "$submitter" ]] && echo -e "${BOLD}Submitter       :${NC} $submitter"
		
	else
		die "Package '$pkg' not found"
	fi
}

build_aur_package() {
	local pkg="$1"
	local build_dir="$CACHE_DIR/build-$pkg-$$"
	
	check_base_devel

	msg "Building $pkg..."

	mkdir -p "$build_dir"
	TEMP_DIRS+=("$build_dir")
	cd "$build_dir"

	if ! curl -L "$AUR_URL/cgit/aur.git/snapshot/$pkg.tar.gz" -o "$pkg.tar.gz"; then
		die "Failed to download $pkg"
	fi
	
	tar -xf "$pkg.tar.gz"
	cd "$pkg"

	echo -e "\n${YELLOW}Review PKGBUILD? [Y/n]${NC}"
	read -r response
	if [[ ! "$response" =~ ^[Nn]$ ]]; then
		${EDITOR:-less} PKGBUILD
	fi

	makepkg -si

	cd "$CACHE_DIR"
	rm -rf "$build_dir"
	TEMP_DIRS=("${TEMP_DIRS[@]/$build_dir}")
}

update_aur_packages() {
	local aur_pkgs
	mapfile -t aur_pkgs < <(get_aur_packages)

	if [[ ${#aur_pkgs[@]} -eq 0 ]]; then
		info "No AUR packages to update"
		return
	fi

	msg "Checking for AUR updates..."
	
	local info_json updates=()
	if [[ ${#aur_pkgs[@]} -le 250 ]]; then
		info_json=$(aur_info_multi "${aur_pkgs[@]}")
	else
		info_json='{"results":[]}'
		local batch_size=200
		for ((i = 0; i < ${#aur_pkgs[@]}; i += batch_size)); do
			local batch=("${aur_pkgs[@]:i:batch_size}")
			local batch_result
			batch_result=$(aur_info_multi "${batch[@]}")
			info_json=$(echo "$info_json $batch_result" | jq -s '.[0].results + .[1].results | {results: .}')
		done
	fi

	for pkg in "${aur_pkgs[@]}"; do
		local local_ver repo_ver_raw repo_ver=""
		local_ver=$(pacman -Q "$pkg" | cut -d' ' -f2)

		repo_ver_raw=$(echo "$info_json" | jq -r --arg pkg "$pkg" '.results[] | select(.Name == $pkg) | .Version // empty')

		if [[ -n "$repo_ver_raw" ]]; then
			if ! vercmp "$local_ver" "$repo_ver_raw" >/dev/null 2>&1; then
				[[ "$local_ver" != "$repo_ver_raw" ]] && repo_ver="$repo_ver_raw"
			elif [[ $(vercmp "$local_ver" "$repo_ver_raw") -lt 0 ]]; then
				repo_ver="$repo_ver_raw"
			fi
			
			if [[ -n "$repo_ver" ]]; then
				updates+=("$pkg")
				info "Update available: $pkg $local_ver -> $repo_ver"
			fi
		fi
	done

	if [[ ${#updates[@]} -gt 0 ]]; then
		echo -e "\n${YELLOW}Proceed with AUR updates? [Y/n]${NC}"
		read -r response
		if [[ ! "$response" =~ ^[Nn]$ ]]; then
			for pkg in "${updates[@]}"; do
				build_aur_package "$pkg"
			done
		fi
	else
		info "All AUR packages are up to date"
	fi
}

install_packages() {
	local packages=("$@")
	local repo_pkgs=()
	local aur_pkgs=()

	for pkg in "${packages[@]}"; do
		if in_repos "$pkg"; then
			repo_pkgs+=("$pkg")
		elif in_aur "$pkg"; then
			aur_pkgs+=("$pkg")
		else
			warn "Package '$pkg' not found in repos or AUR"
		fi
	done

	if [[ ${#repo_pkgs[@]} -gt 0 ]]; then
		msg "Installing repository packages: ${repo_pkgs[*]}"
		sudo pacman -S "${repo_pkgs[@]}"
	fi

	for pkg in "${aur_pkgs[@]}"; do
		build_aur_package "$pkg"
	done
}

clone_aur() {
	local pkg="$1"
	local with_deps="$2"

	if ! in_aur "$pkg"; then
		warn "AUR package '$pkg' not found"
		return 1
	fi

	msg "Cloning $pkg..."
	git clone "$AUR_URL/$pkg.git"

	if [[ "$with_deps" == "true" ]]; then
		cd "$pkg"
		info "Installing dependencies for $pkg..."
		makepkg -s
		cd ..
	fi
}

clean_caches() {
	msg "Cleaning pacman cache..."
	sudo pacman -Sc

	if [[ -d "$CACHE_DIR" ]]; then
		msg "Cleaning DMT cache..."
		rm -rf "$CACHE_DIR"/*
	fi
}

parse_operation() {
	local op="$1"
	local main_op="${op:0:2}"
	local flags="${op:2}"

	case "$main_op" in
	-S)
		local do_install=true do_info=false do_search=false do_upgrade=false do_clean=false do_refresh=false
		local packages=()
		shift

		for ((i = 0; i < ${#flags}; i++)); do
			case "${flags:$i:1}" in
			i)
				do_info=true
				do_install=false
				;;
			s)
				do_search=true
				do_install=false
				;;
			u) do_upgrade=true ;;
			c) do_clean=true ;;
			y) do_refresh=true ;;
			esac
		done

		while [[ $# -gt 0 ]]; do
			packages+=("$1")
			shift
		done

		[[ "$do_refresh" == true ]] && sudo pacman -Sy
		[[ "$do_clean" == true ]] && clean_caches
		[[ "$do_upgrade" == true ]] && {
			sudo pacman -Su
			update_aur_packages
		}

		if [[ "$do_search" == true ]]; then
			[[ ${#packages[@]} -eq 0 ]] && die "Search query required"
			search_packages "${packages[0]}"
		elif [[ "$do_info" == true ]]; then
			[[ ${#packages[@]} -eq 0 ]] && die "Package name required"
			for pkg in "${packages[@]}"; do
				show_info "$pkg"
			done
		elif [[ "$do_install" == true && ${#packages[@]} -gt 0 ]]; then
			install_packages "${packages[@]}"
		fi
		;;
	-G)
		local with_deps=false
		local packages=()
		shift

		for ((i = 0; i < ${#flags}; i++)); do
			case "${flags:$i:1}" in
			d) with_deps=true ;;
			esac
		done

		while [[ $# -gt 0 ]]; do
			packages+=("$1")
			shift
		done

		[[ ${#packages[@]} -eq 0 ]] && die "Package name required"
		for pkg in "${packages[@]}"; do
			clone_aur "$pkg" "$with_deps"
		done
		;;
	-D* | -F* | -Q* | -R* | -T* | -U*)
		sudo pacman "$@"
		;;
	*)
		die "Unknown operation: $main_op"
		;;
	esac
}

main() {
	[[ $# -eq 0 ]] && {
		usage
		exit 0
	}

	for cmd in curl jq git vercmp; do
		command -v "$cmd" >/dev/null || die "$cmd is required"
	done

	mkdir -p "$CACHE_DIR" "$QUERY_CACHE_DIR"

	case "$1" in
	--help | -h)
		usage
		;;
	*)
		check_root
		parse_operation "$@"
		;;
	esac
}

main "$@"