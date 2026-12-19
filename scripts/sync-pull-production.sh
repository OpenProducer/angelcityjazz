#!/usr/bin/env bash
set -euo pipefail

# One-way PULL: production database + uploads -> local WordPress Studio site.
#
# This script is READ-ONLY with respect to production, with exactly one
# exception: it deletes the temporary .sql dump it creates in /tmp on the
# production server after downloading it (step 7 below). It never writes,
# modifies, or deletes anything else on production. There is no push/upload
# path in this script and none should be added to it.
#
# Discovery notes baked into this script (see README.md in this directory
# for more, or re-derive with --dry-run):
#   - The local Studio site at STUDIO_ROOT runs on SQLite (via the
#     "SQLite integration" drop-in), not MySQL. There is no mysql/mysqldump
#     binary available to WP-CLI locally, so `wp db import` silently fails
#     (exit 255, no output). `studio import <file.sql>` is the command that
#     actually works — it stops the local WP server, loads the dump through
#     Studio's own import pipeline (which is SQLite-aware), reconfigures the
#     SQLite integration, and restarts the server. That's what this script
#     uses instead of `wp db import`.
#   - Production's wp_users/wp_usermeta tables are excluded from the export
#     by default, so the pull never brings real customer/staff accounts or
#     password hashes into the local database, and the local Studio admin
#     account keeps working after the pull. Use --include-users to disable
#     this and pull user tables too.
#   - rsync over SSH works on Pressable; this script uses scp (database
#     dump) and lftp/sftp (uploads) by choice, not because rsync is blocked.
#     Uploads are transferred with
#     `lftp mirror --delete` when lftp is installed — a true mirror that
#     removes local-only files not present on production, confirmed
#     separately since it's destructive to local files. Falls back to plain
#     sftp recursive get (merge only, no deletion) if lftp isn't installed.
#
# Usage:
#   ./scripts/sync-pull-production.sh [options]
#
# Options:
#   --dry-run         Show discovered prefix/URL/sizes and planned steps.
#                      Makes no changes locally or remotely.
#   --skip-uploads     Pull the database only; skip wp-content/uploads.
#   --include-users     Also pull wp_users/wp_usermeta from production
#                      (real accounts + password hashes end up locally).
#   --yes              Skip confirmation prompts (non-interactive).
#   --studio-root PATH  Override the local Studio site path
#                      (default: /Users/gusaustin/Dev/local/wordpress/studio/angelcityjazz,
#                      or $STUDIO_ROOT if set)
#   --help, -h          Show this message

SCRIPT_NAME="$(basename "$0")"

SSH_KEY="${HOME}/.ssh/id_ed25519_pressable"
SSH_HOST="ssh.pressable.com"
SSH_USER="c8687c7647eef5486"
REMOTE_WP_ROOT="/srv/htdocs"
EXPECTED_PROD_URL="https://angelcityjazz.com"
EXPECTED_PREFIX="_MTG_"
UPLOADS_WARN_BYTES=$((2 * 1024 * 1024 * 1024)) # 2 GiB — ask before pulling uploads past this size

STUDIO_ROOT="${STUDIO_ROOT:-/Users/gusaustin/Dev/local/wordpress/studio/angelcityjazz}"

DRY_RUN=0
SKIP_UPLOADS=0
INCLUDE_USERS=0
ASSUME_YES=0

LOCAL_TMP_DIR=""
REMOTE_DUMP=""
REMOTE_DUMP_DOWNLOADED=0
BACKUP_DIR=""
RESTORE_CMD=""

# ── Helpers ──────────────────────────────────────────────────────────────────

die() {
	printf 'Error: %s\n' "$*" >&2
	exit 1
}

warn() {
	printf 'Warning: %s\n' "$*"
}

log_step() {
	printf '\n[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*"
}

confirm() {
	local prompt="$1"
	local reply
	if [[ "$ASSUME_YES" -eq 1 ]]; then
		printf '\n%s [y/N] y (--yes)\n' "$prompt"
		return 0
	fi
	printf '\n%s [y/N] ' "$prompt"
	read -r reply
	[[ "$reply" =~ ^[Yy]$ ]]
}

command_exists() {
	command -v "$1" >/dev/null 2>&1
}

ssh_remote() {
	ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=15 \
		"${SSH_USER}@${SSH_HOST}" -- "$@"
}

cleanup() {
	local exit_code=$?
	if [[ -n "$LOCAL_TMP_DIR" && -d "$LOCAL_TMP_DIR" ]]; then
		rm -rf "$LOCAL_TMP_DIR"
	fi
	if [[ "$exit_code" -ne 0 && -n "$REMOTE_DUMP" && "$REMOTE_DUMP_DOWNLOADED" -eq 0 ]]; then
		printf '\nNote: script exited early. If it got past the export step, a dump file\n'
		printf 'may still be sitting in /tmp on production: %s\n' "$REMOTE_DUMP"
		printf 'Check with: ssh -i %s %s@%s -- ls -la %s\n' "$SSH_KEY" "$SSH_USER" "$SSH_HOST" "$REMOTE_DUMP"
	fi
	if [[ "$exit_code" -ne 0 && -n "$BACKUP_DIR" ]]; then
		printf '\nScript exited with an error AFTER the local backup was taken.\n'
		printf 'To restore the local site to its pre-import state, run:\n'
		printf '  %s\n' "$RESTORE_CMD"
	fi
}
trap cleanup EXIT

usage() {
	cat <<EOF
Usage:
  $SCRIPT_NAME [options]

Pull production database + uploads into the local WordPress Studio site.
PULL ONLY — never writes to production except deleting its own temp dump.

Options:
  --dry-run            Show discovered prefix/URL/sizes and planned steps.
                        Makes no changes locally or remotely.
  --skip-uploads        Pull the database only; skip wp-content/uploads.
  --include-users        Also pull wp_users/wp_usermeta from production.
                        Default excludes them so local admin login and any
                        local-only accounts keep working after the pull.
  --yes                  Skip confirmation prompts (non-interactive).
  --studio-root PATH      Override the local Studio site path.
                        Default: ${STUDIO_ROOT}
  --help, -h              Show this message
EOF
}

# ── Flag parsing ──────────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
	case "$1" in
		--dry-run) DRY_RUN=1; shift ;;
		--skip-uploads) SKIP_UPLOADS=1; shift ;;
		--include-users) INCLUDE_USERS=1; shift ;;
		--yes) ASSUME_YES=1; shift ;;
		--studio-root) STUDIO_ROOT="${2:-}"; shift 2 ;;
		--studio-root=*) STUDIO_ROOT="${1#*=}"; shift ;;
		--help|-h) usage; exit 0 ;;
		*)
			usage >&2
			die "Unknown argument: $1"
			;;
	esac
done

# ── Preflight ─────────────────────────────────────────────────────────────────

log_step "Preflight checks"

for bin in ssh scp sftp studio jq curl sqlite3; do
	command_exists "$bin" || die "'$bin' is required but not found in PATH"
done

[[ -f "$SSH_KEY" ]] || die "SSH key not found: $SSH_KEY"
[[ -d "$STUDIO_ROOT" ]] || die "Studio root does not exist: $STUDIO_ROOT"
[[ -f "${STUDIO_ROOT}/wp-config.php" ]] || die "No wp-config.php at Studio root: $STUDIO_ROOT (wrong path?)"

printf 'SSH host:      %s@%s\n' "$SSH_USER" "$SSH_HOST"
printf 'Remote WP root: %s\n' "$REMOTE_WP_ROOT"
printf 'Studio root:   %s\n' "$STUDIO_ROOT"
printf 'Dry run:       %s\n' "$([[ "$DRY_RUN" -eq 1 ]] && printf 'yes' || printf 'no')"

printf '\nTesting SSH connection to %s@%s...\n' "$SSH_USER" "$SSH_HOST"
ssh_remote true || die "SSH connection to ${SSH_USER}@${SSH_HOST} failed. Check your key and credentials."
printf 'SSH: OK\n'

STUDIO_STATUS_JSON="$(studio status --format=json --path="$STUDIO_ROOT" 2>/dev/null)" \
	|| die "'studio status --path=$STUDIO_ROOT' failed. Is this a registered Studio site?"
LOCAL_URL="$(printf '%s' "$STUDIO_STATUS_JSON" | jq -r '.siteUrl' | sed 's:/*$::')"
[[ -n "$LOCAL_URL" && "$LOCAL_URL" != "null" ]] || die "Could not determine local site URL from 'studio status'."
printf 'Local site URL: %s (discovered via studio status)\n' "$LOCAL_URL"

# ── Step 1: confirm production table prefix and URL ──────────────────────────

log_step "Step 1/9: Confirming production table prefix and site URL"

REMOTE_PREFIX="$(ssh_remote "cd '$REMOTE_WP_ROOT' && wp db prefix")" \
	|| die "Could not read table prefix from production (cd $REMOTE_WP_ROOT && wp db prefix failed)."
printf 'Production table prefix: %s\n' "$REMOTE_PREFIX"
if [[ "$REMOTE_PREFIX" != "$EXPECTED_PREFIX" ]]; then
	warn "Production prefix ('$REMOTE_PREFIX') differs from the expected '$EXPECTED_PREFIX'. Using the discovered value."
else
	printf '(matches expected prefix %s)\n' "$EXPECTED_PREFIX"
fi

REMOTE_SITEURL="$(ssh_remote "cd '$REMOTE_WP_ROOT' && wp option get siteurl")" \
	|| die "Could not read siteurl from production."
printf 'Production site URL: %s\n' "$REMOTE_SITEURL"
if [[ "$REMOTE_SITEURL" != "$EXPECTED_PROD_URL" ]]; then
	warn "Production siteurl ('$REMOTE_SITEURL') differs from the expected '$EXPECTED_PROD_URL'. Using the discovered value for search-replace."
fi

# ── Uploads size (needed for the preview, fetched now) ────────────────────────

UPLOADS_BYTES=0
UPLOADS_HUMAN="n/a"
if [[ "$SKIP_UPLOADS" -eq 0 ]]; then
	log_step "Checking size of production wp-content/uploads"
	UPLOADS_BYTES="$(ssh_remote "du -sb '${REMOTE_WP_ROOT}/wp-content/uploads' 2>/dev/null | cut -f1" || echo 0)"
	[[ "$UPLOADS_BYTES" =~ ^[0-9]+$ ]] || UPLOADS_BYTES=0
	UPLOADS_HUMAN="$(ssh_remote "du -sh '${REMOTE_WP_ROOT}/wp-content/uploads' 2>/dev/null | cut -f1" || echo '?')"
	printf 'Remote uploads size: %s (%s bytes)\n' "$UPLOADS_HUMAN" "$UPLOADS_BYTES"
fi

# ── Preview / main confirmation ───────────────────────────────────────────────

log_step "Preview"

printf '\nThis PULLS from production into local Studio. It will:\n'
printf '  - Export the production database (prefix %s) via wp db export\n' "$REMOTE_PREFIX"
if [[ "$INCLUDE_USERS" -eq 1 ]]; then
	printf '  - INCLUDE %susers / %susermeta (real accounts + password hashes)\n' "$REMOTE_PREFIX" "$REMOTE_PREFIX"
else
	printf '  - EXCLUDE %susers / %susermeta so local Studio admin login keeps working\n' "$REMOTE_PREFIX" "$REMOTE_PREFIX"
fi
printf '  - Download that dump via scp\n'
printf '  - Back up the local SQLite database + wp-config.php before touching anything\n'
printf '  - Import it into the LOCAL database at %s via `studio import`\n' "$STUDIO_ROOT"
printf '    (local site runs SQLite, not MySQL — plain `wp db import` does not work here)\n'
printf '  - Overwrite matching local tables, including all content/options/postmeta\n'
printf '  - Reconcile local $table_prefix in wp-config.php against %s if needed\n' "$REMOTE_PREFIX"
printf '  - Run wp search-replace: %s -> %s\n' "$REMOTE_SITEURL" "$LOCAL_URL"
if [[ "$SKIP_UPLOADS" -eq 1 ]]; then
	printf '  - Skip wp-content/uploads (--skip-uploads)\n'
elif command_exists lftp; then
	printf '  - Mirror wp-content/uploads (%s) via lftp — TRUE MIRROR: deletes local-only files\n' "$UPLOADS_HUMAN"
else
	printf '  - Pull wp-content/uploads (%s) via sftp — merge only, local-only files kept\n' "$UPLOADS_HUMAN"
fi
printf '  - Delete the temporary dump file from /tmp on production once downloaded\n'
printf '\nProduction is NOT written to, modified, or deleted in any other way.\n'
printf 'No push/upload-to-production path exists in this script.\n'

if [[ "$DRY_RUN" -eq 1 ]]; then
	printf '\nDry run. Stopping before making any changes.\n'
	exit 0
fi

confirm "Proceed with production -> local pull?" || { printf 'Aborted by user.\n'; exit 0; }

# ── Step 2: export production database ────────────────────────────────────────

log_step "Step 2/9: Exporting production database"

TS="$(date +%Y%m%d-%H%M%S)"
REMOTE_DUMP="/tmp/acj-production-${TS}.sql"

EXPORT_CMD="cd '${REMOTE_WP_ROOT}' && wp db export '${REMOTE_DUMP}'"
if [[ "$INCLUDE_USERS" -eq 0 ]]; then
	EXPORT_CMD="${EXPORT_CMD} --exclude_tables='${REMOTE_PREFIX}users,${REMOTE_PREFIX}usermeta'"
fi

ssh_remote "$EXPORT_CMD" || die "Production db export failed."
REMOTE_DUMP_SIZE="$(ssh_remote "ls -la '${REMOTE_DUMP}'" | awk '{print $5}')"
printf 'Exported: %s (%s bytes) on production\n' "$REMOTE_DUMP" "${REMOTE_DUMP_SIZE:-unknown}"

# ── Step 3: download the dump ─────────────────────────────────────────────────

log_step "Step 3/9: Downloading dump via scp"

LOCAL_TMP_DIR="$(mktemp -d)"
LOCAL_DUMP="${LOCAL_TMP_DIR}/$(basename "$REMOTE_DUMP")"

scp -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new \
	"${SSH_USER}@${SSH_HOST}:${REMOTE_DUMP}" "$LOCAL_DUMP" \
	|| die "Download of production dump failed. Remote dump was NOT deleted — clean it up manually: ${REMOTE_DUMP}"

[[ -s "$LOCAL_DUMP" ]] || die "Downloaded dump is empty or missing: $LOCAL_DUMP. Remote dump was NOT deleted."
REMOTE_DUMP_DOWNLOADED=1
printf 'Downloaded: %s (%s bytes)\n' "$LOCAL_DUMP" "$(wc -c <"$LOCAL_DUMP" | tr -d ' ')"

# ── Step 4: back up local database + wp-config.php before anything destructive ─

log_step "Step 4/9: Backing up local database and wp-config.php"

confirm "Import into LOCAL database at ${STUDIO_ROOT}? This overwrites matching local tables (content, options, postmeta, etc.)." \
	|| { printf 'Aborted by user before local import. Nothing local was changed.\n'; exit 0; }

BACKUP_DIR="${STUDIO_ROOT}/wp-content/.sync-pull-backups/${TS}"
mkdir -p "$BACKUP_DIR"

LOCAL_SQLITE_DB="${STUDIO_ROOT}/wp-content/database/.ht.sqlite"
if [[ -f "$LOCAL_SQLITE_DB" ]]; then
	# sqlite3 .backup takes a consistent snapshot via SQLite's own backup API,
	# safe even if the site has an open connection — unlike a raw file cp.
	sqlite3 "$LOCAL_SQLITE_DB" ".backup '${BACKUP_DIR}/pre-import.sqlite'" \
		|| die "Local database backup failed — aborting before any destructive step."
	printf 'Backed up local SQLite database to: %s\n' "${BACKUP_DIR}/pre-import.sqlite"
else
	warn "No local SQLite database found at ${LOCAL_SQLITE_DB} — nothing to back up yet."
fi

cp "${STUDIO_ROOT}/wp-config.php" "${BACKUP_DIR}/wp-config.php" \
	|| die "Backup of wp-config.php failed — aborting before any destructive step."
printf 'Backed up wp-config.php to: %s\n' "${BACKUP_DIR}/wp-config.php"

RESTORE_CMD="cp '${BACKUP_DIR}/pre-import.sqlite' '${LOCAL_SQLITE_DB}' && cp '${BACKUP_DIR}/wp-config.php' '${STUDIO_ROOT}/wp-config.php'"
printf '\nRestore command if anything goes wrong from here:\n  %s\n' "$RESTORE_CMD"

# ── Step 5: import into local Studio site ─────────────────────────────────────

log_step "Step 5/9: Importing into local Studio database"

printf 'Local Studio site uses SQLite, not MySQL — using `studio import`, not `wp db import`\n'
printf '(no mysql/mysqldump binary is available to WP-CLI in this environment).\n'

studio import "$LOCAL_DUMP" --path="$STUDIO_ROOT" || die "studio import failed."

# studio import restarts the local server; give it up to 60 seconds to answer
# before the steps and checks below run against it.
printf 'Waiting up to 60s for %s to respond...\n' "$LOCAL_URL"
site_up=0
for _ in $(seq 1 30); do
	if curl -s -o /dev/null --max-time 5 "${LOCAL_URL}/"; then
		site_up=1
		break
	fi
	sleep 2
done
if [[ "$site_up" -eq 1 ]]; then
	printf 'Local site is responding.\n'
else
	warn "${LOCAL_URL} did not respond within 60s. Continuing; HTTP checks below may fail."
fi

# ── Step 5: reconcile table prefix ────────────────────────────────────────────

log_step "Step 6/9: Reconciling local table prefix"

LOCAL_PREFIX="$(studio wp config get table_prefix --path="$STUDIO_ROOT" 2>/dev/null)" \
	|| die "Could not read local table_prefix via wp-cli."

if [[ "$LOCAL_PREFIX" == "$REMOTE_PREFIX" ]]; then
	printf 'Local wp-config.php table_prefix is already "%s" — matches the imported data. No change needed.\n' "$LOCAL_PREFIX"
else
	warn "Local table_prefix was \"${LOCAL_PREFIX}\" but imported tables use \"${REMOTE_PREFIX}\". Updating wp-config.php now."
	# Deliberately no --raw here: --raw writes the value as a bare PHP token
	# (e.g. $table_prefix = bogus_;) instead of a quoted string, which is an
	# undefined-constant fatal error for a plain string value like a table
	# prefix. Confirmed by reproducing it against this SQLite-backed site.
	studio wp config set table_prefix "$REMOTE_PREFIX" --path="$STUDIO_ROOT" \
		|| die "Failed to update local table_prefix to ${REMOTE_PREFIX}."
	LOCAL_PREFIX="$(studio wp config get table_prefix --path="$STUDIO_ROOT")"
	printf 'Local wp-config.php table_prefix is now: %s\n' "$LOCAL_PREFIX"
fi

# ── Step 6: search-replace production URL for local URL ──────────────────────

log_step "Step 7/9: Running search-replace (${REMOTE_SITEURL} -> ${LOCAL_URL})"

studio wp search-replace "$REMOTE_SITEURL" "$LOCAL_URL" --all-tables --precise --path="$STUDIO_ROOT" \
	|| die "search-replace failed."

# ── Step 7: pull uploads ───────────────────────────────────────────────────────

if [[ "$SKIP_UPLOADS" -eq 1 ]]; then
	log_step "Step 8/9: Skipping wp-content/uploads (--skip-uploads)"
else
	log_step "Step 8/9: Pulling wp-content/uploads (${UPLOADS_HUMAN})"

	if [[ "$UPLOADS_BYTES" -gt "$UPLOADS_WARN_BYTES" ]]; then
		confirm "Remote uploads is ${UPLOADS_HUMAN} — unusually large. Continue pulling the full uploads directory?" \
			|| { printf 'Skipped uploads pull by user choice. Database pull already completed.\n'; SKIP_UPLOADS=1; }
	fi

	if [[ "$SKIP_UPLOADS" -eq 0 ]]; then
		mkdir -p "${STUDIO_ROOT}/wp-content"

		if command_exists lftp; then
			printf 'lftp found — using mirror --delete for a true sync (local will match production exactly).\n'
			confirm "This DELETES any local-only files under wp-content/uploads that don't exist on production (true mirror, not a merge). Continue?" \
				|| { printf 'Skipped uploads pull by user choice (declined mirror --delete). Database pull already completed.\n'; SKIP_UPLOADS=1; }

			if [[ "$SKIP_UPLOADS" -eq 0 ]]; then
				# --delete makes this a true mirror instead of the old merge-only
				# sftp behavior: local-only files not present on production get
				# removed. --only-newer skips re-downloading files already
				# current locally, so repeat pulls are fast and incremental.
				lftp -e "set sftp:connect-program 'ssh -a -x -i ${SSH_KEY} -o StrictHostKeyChecking=accept-new'; \
					open -u ${SSH_USER}, sftp://${SSH_HOST}; \
					mirror --delete --parallel=4 --only-newer '${REMOTE_WP_ROOT}/wp-content/uploads' '${STUDIO_ROOT}/wp-content/uploads'; \
					bye" \
					|| die "lftp mirror of uploads failed."
			fi
		else
			printf 'lftp not found — falling back to plain sftp recursive get.\n'
			printf 'Note: this is a MERGE, not a mirror — local-only files under wp-content/uploads\n'
			printf 'that do not exist on production will NOT be removed. Install lftp\n'
			printf '(e.g. `brew install lftp`) for a true mirror (removes local-only extras) plus\n'
			printf 'faster, resumable, incremental pulls next time.\n'
			sftp -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new "${SSH_USER}@${SSH_HOST}" <<-SFTP_EOF \
				|| die "sftp transfer of uploads failed."
				lcd ${STUDIO_ROOT}/wp-content
				get -r ${REMOTE_WP_ROOT}/wp-content/uploads .
				SFTP_EOF
		fi
		if [[ "$SKIP_UPLOADS" -eq 0 ]]; then
			printf 'Uploads pull complete.\n'
		fi
	fi
fi

# ── Step 8: clean up remote dump ──────────────────────────────────────────────

log_step "Step 9/9: Deleting temporary dump from production /tmp"

ssh_remote "rm -f '${REMOTE_DUMP}'" || warn "Could not delete remote dump ${REMOTE_DUMP} — remove it manually."
if ssh_remote "test -f '${REMOTE_DUMP}'" 2>/dev/null; then
	warn "Remote dump still present after cleanup attempt: ${REMOTE_DUMP}"
else
	printf 'Confirmed removed from production: %s\n' "$REMOTE_DUMP"
fi

# ── Verification ───────────────────────────────────────────────────────────────

log_step "Verification"

for page in "/about/" "/contact/"; do
	code="$(curl -s -o /dev/null -w '%{http_code}' "${LOCAL_URL}${page}" || echo '000')"
	if [[ "$code" == "200" ]]; then
		printf '%s -> HTTP %s\n' "${LOCAL_URL}${page}" "$code"
	else
		warn "${LOCAL_URL}${page} returned HTTP ${code} — check manually."
	fi
done

about_html="$(curl -s "${LOCAL_URL}/about/" || true)"
stale_domain_refs="$(printf '%s' "$about_html" | grep -c "angelcityjazz\.com" || true)"
if [[ "${stale_domain_refs:-0}" -gt 0 ]]; then
	warn "/about/ still contains ${stale_domain_refs} reference(s) to angelcityjazz.com — search-replace may be incomplete."
fi

# || true: under set -euo pipefail a no-match grep (e.g. site down, empty page)
# would otherwise exit the script here instead of reaching the warning below.
sample_img="$(printf '%s' "$about_html" | grep -o 'src="[^"]*wp-content/uploads[^"]*"' | head -1 | sed -E 's/^src="([^"]*)"/\1/' || true)"
if [[ -n "$sample_img" ]]; then
	img_code="$(curl -s -o /dev/null -w '%{http_code}' "$sample_img" || echo '000')"
	if [[ "$img_code" == "200" ]]; then
		printf 'Sample image %s -> HTTP %s\n' "$sample_img" "$img_code"
	else
		warn "Sample image ${sample_img} returned HTTP ${img_code} — uploads may not have transferred correctly."
	fi
else
	warn "Could not find a wp-content/uploads image on /about/ to spot-check."
fi

FRESH_STATUS_JSON="$(studio status --format=json --path="$STUDIO_ROOT" 2>/dev/null || true)"
AUTOLOGIN_URL="$(printf '%s' "$FRESH_STATUS_JSON" | jq -r '.autoLoginUrl // empty')"
ADMIN_USER="$(printf '%s' "$FRESH_STATUS_JSON" | jq -r '.adminUsername // empty')"

printf '\nManual check still needed: confirm wp-admin login at %s/wp-admin/\n' "$LOCAL_URL"
if [[ "$INCLUDE_USERS" -eq 0 ]]; then
	printf 'Local users were preserved (users/usermeta excluded from the pull), so existing\n'
	printf 'local credentials should still work. Admin username: %s\n' "${ADMIN_USER:-admin}"
else
	printf 'Users/usermeta were pulled from production (--include-users) — local admin login\n'
	printf 'may now require production credentials instead of the local Studio ones.\n'
fi
if [[ -n "$AUTOLOGIN_URL" ]]; then
	printf 'Studio auto-login shortcut (bypasses WP password check): %s\n' "$AUTOLOGIN_URL"
fi

# ── Summary ───────────────────────────────────────────────────────────────────

log_step "Summary"
printf 'Pulled from:      %s (%s)\n' "$REMOTE_SITEURL" "${SSH_USER}@${SSH_HOST}:${REMOTE_WP_ROOT}"
printf 'Pulled into:      %s\n' "$STUDIO_ROOT"
printf 'Local URL:        %s\n' "$LOCAL_URL"
printf 'Table prefix:     %s\n' "$LOCAL_PREFIX"
printf 'Users/usermeta:   %s\n' "$([[ "$INCLUDE_USERS" -eq 1 ]] && printf 'pulled from production' || printf 'excluded — local accounts preserved')"
printf 'Uploads:          %s\n' "$([[ "$SKIP_UPLOADS" -eq 1 ]] && printf 'skipped' || printf 'pulled (%s)' "$UPLOADS_HUMAN")"
printf 'Remote dump:      deleted from production /tmp\n'
printf 'Production writes: none other than the temp dump deletion above\n'
if [[ -n "$RESTORE_CMD" ]]; then
	printf '\nPre-import backup kept at: %s\n' "$BACKUP_DIR"
	printf 'Restore command if you need to roll back this pull:\n  %s\n' "$RESTORE_CMD"
fi
printf '\nCompleted at: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
