#!/usr/bin/env bash
set -euo pipefail
# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154
# ============================================================================
# lib/doctor.sh — Health checks
# ============================================================================

cmd_doctor() {
	load_config
	local all_ok=1

	echo "=== ocprobe doctor ==="
	echo

	# 1. opencode binary
	if command -v opencode >/dev/null; then
		local oc_version
		oc_version=$(opencode --version 2>/dev/null || echo "unknown")
		log_info "opencode: OK ($oc_version)"
	else
		log_error "opencode: NOT FOUND in PATH"
		all_ok=0
	fi

	# 2. Python 3 (must be able to read ocprobe's own YAML config)
	local py
	py=$(oc_python) || true
	if [[ -n "$py" ]]; then
		local py_version
		py_version=$("$py" --version 2>&1)
		if "$py" -c 'import yaml, jsonschema' >/dev/null 2>&1; then
			log_info "python: OK ($py, PyYAML+jsonschema importable)"
		else
			log_error "python: $py is missing PyYAML/jsonschema (needed to read ocprobe's own config)"
			log_error "  fix: 'make setup' in a checkout, or: $py -m pip install PyYAML jsonschema"
			all_ok=0
		fi
	else
		log_error "python3: NOT FOUND"
		all_ok=0
	fi

	# 3. jq
	if command -v jq >/dev/null; then
		log_info "jq: OK"
	else
		log_error "jq: NOT FOUND"
		all_ok=0
	fi

	# 4. sqlite3
	if command -v sqlite3 >/dev/null; then
		log_info "sqlite3: OK"
	else
		log_error "sqlite3: NOT FOUND"
		all_ok=0
	fi

	# 5. Config file
	if [[ -f "$OCPROBE_CONFIG_FILE" ]]; then
		log_info "config: OK ($OCPROBE_CONFIG_FILE)"
		# Validate
		if validate_config "$OCPROBE_CONFIG_FILE" >/dev/null 2>&1; then
			log_info "config validation: OK"
		else
			log_error "config validation: FAILED"
			all_ok=0
		fi
	else
		log_warn "config: NOT FOUND (will create default at $OCPROBE_CONFIG_FILE)"
	fi

	# 6. opencode config
	if [[ -f "$OCPROBE_OPencode_CONFIG" ]]; then
		log_info "opencode config: OK ($OCPROBE_OPencode_CONFIG)"
	else
		log_error "opencode config: NOT FOUND ($OCPROBE_OPencode_CONFIG)"
		all_ok=0
	fi

	# 7. opencode DB
	if [[ -f "$OCPROBE_OPencode_DB" ]]; then
		log_info "opencode DB: OK ($OCPROBE_OPencode_DB)"
		# Check DB integrity
		if grep -q "ok" < <(sqlite3 -readonly "$OCPROBE_OPencode_DB" "PRAGMA integrity_check;" 2>/dev/null); then
			log_info "DB integrity: OK"
		else
			log_warn "DB integrity: CHECK FAILED"
		fi
	else
		log_error "opencode DB: NOT FOUND ($OCPROBE_OPencode_DB)"
		all_ok=0
	fi

	# 8. State directory
	if [[ -d "$OCPROBE_STATE_DIR" && -w "$OCPROBE_STATE_DIR" ]]; then
		log_info "state dir: OK ($OCPROBE_STATE_DIR)"
	else
		log_warn "state dir: NOT ACCESSIBLE ($OCPROBE_STATE_DIR)"
	fi

	# 9. Disk space
	local disk_avail
	disk_avail=$(df -h "$OCPROBE_STATE_DIR" | awk 'NR==2 {print $4}')
	log_info "disk space: $disk_avail available"

	# 10. opencode auth (try a simple models call)
	if opencode models >/dev/null 2>&1; then
		log_info "opencode auth: OK"
	else
		log_warn "opencode auth: MAY NEED REFRESH (opencode models failed)"
	fi

	# 11. Scheduler status
	echo
	echo "--- Scheduler ---"
	# OCPROBE_LIB_DIR is set by the binary bootstrap; fall back to relative path
	# when called directly (e.g., in tests) where bootstrap hasn't run.
	local lib_dir="${OCPROBE_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
	# shellcheck disable=SC1091  # dynamic path; scheduler.sh verified to exist at build time
	source "${lib_dir}/scheduler.sh"
	cmd_scheduler status

	# 12. State files
	echo
	echo "--- State ---"
	[[ -f "$OCPROBE_STATE_DIR/probe-history.jsonl" ]] && echo "probe-history: $(wc -l <"$OCPROBE_STATE_DIR/probe-history.jsonl") entries" || echo "probe-history: none"
	[[ -f "$OCPROBE_STATE_DIR/alerts.jsonl" ]] && echo "alerts: $(wc -l <"$OCPROBE_STATE_DIR/alerts.jsonl") entries" || echo "alerts: none"
	[[ -f "$OCPROBE_STATE_DIR/graveyard.jsonl" ]] && echo "graveyard: $(wc -l <"$OCPROBE_STATE_DIR/graveyard.jsonl") entries" || echo "graveyard: none"
	[[ -f "$OCPROBE_STATE_DIR/catalog-cache.json" ]] && echo "catalog-cache: $(jq '.models|length' "$OCPROBE_STATE_DIR/catalog-cache.json" 2>/dev/null || echo "corrupt") models" || echo "catalog-cache: none"

	# 13. Drift detection (version, tags, PATH) - fully soft, never fails
	echo
	echo "--- Drift Detection ---"
	# Run in a subshell that always succeeds
	(
		# VERSION vs installed binary
		#
		# $OCPROBE_VERSION_FILE, never a bare `cat VERSION`. The binary resolves
		# that variable to the file that actually belongs to the install --
		# <root>/VERSION in a dev checkout, <root>/share/ocprobe/VERSION once
		# installed -- and this used to ignore it and read a path relative to the
		# CURRENT DIRECTORY instead. Two consequences, both seen on a real
		# Homebrew install of v3.1.3:
		#
		#   - run from anywhere without a VERSION file: "VERSION file: unknown",
		#     followed by a spurious
		#       WARN  VERSION mismatch: file= binary=3.1.3
		#     on every single `doctor` run, because the empty file value never
		#     equals the binary's. Drift detection was reporting drift every time.
		#   - run from a directory that happens to contain an unrelated file
		#     named VERSION: that file's contents are compared against the
		#     binary, so the check reports a mismatch that is not about ocprobe,
		#     or -- if it happens to match -- silently passes a genuinely drifted
		#     install.
		#
		# The variable is read ONCE here, so the value printed, the value compared
		# and the value used for the local-tag lookup cannot disagree with each
		# other. They were three separate `cat`s, and they already did.
		local version_file_version
		version_file_version="$(cat "$OCPROBE_VERSION_FILE" 2>/dev/null || echo 'unknown')"
		echo "  VERSION file: $version_file_version"
		# Installed binary version
		if command -v ocprobe >/dev/null 2>&1; then
			local bin_version
			bin_version=$(ocprobe version 2>/dev/null | awk '{print $NF}')
			echo "  Installed ocprobe: $bin_version"
			# Compared against the same value printed above, and only when that
			# value is real. Comparing "unknown" against a real version was the
			# spurious WARN above; skipping the comparison when the file genuinely
			# is absent says so instead of inventing a finding.
			if [[ "$version_file_version" != 'unknown' && "$bin_version" != "$version_file_version" ]]; then
				log_warn "VERSION mismatch: file=$version_file_version binary=$bin_version"
			fi
		else
			echo "  Installed ocprobe: NOT IN PATH"
		fi
		# Local tag check - skip in shallow clones or non-git dirs
		if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
			ver="$version_file_version"
			if grep -qx "v${ver}" < <(git tag -l "v${ver}" 2>/dev/null || true); then
				echo "  Local tag v${ver}: FOUND"
			else
				echo "  Local tag v${ver}: MISSING"
			fi
		else
			echo "  Local tag: skipped (no git repo or shallow)"
		fi
		# PATH shadowing check
		local path_count
		path_count=$(type -a ocprobe 2>/dev/null | wc -l | tr -d ' ')
		if [[ $path_count -gt 1 ]]; then
			log_warn "Multiple ocprobe in PATH (shadowing risk): $(type -a ocprobe 2>/dev/null | tr '
' '; ')"
		else
			echo "  PATH: single ocprobe (OK)"
		fi
	) || true
	# Ensure drift detection never fails the script
	true

	echo
	if [[ $all_ok -eq 1 ]]; then
		log_info "All checks passed"
		exit 0
	else
		log_error "Some checks failed"
		exit 1
	fi
}
