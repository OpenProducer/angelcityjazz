#!/usr/bin/env bash
set -euo pipefail

# One-way PUSH: local Studio wp-content/uploads -> dev's wp-content/uploads.
#
# Uploads only. Does NOT touch dev's wp-content/themes (git-deployed via
# pressable-dev) or wp-content/plugins (managed via the Pressable dashboard).
# Production is never written to by this script — it isn't even connected to.
#
# This is a real overwrite/delete operation on dev's filesystem (--delete),
# so it asks for confirmation before running for real, same as the other
# sync scripts in this directory.
#
# Typical flow: refresh local's uploads from production first (the uploads
# portion of sync-pull-production.sh), then run this script to push that
# local copy up to dev. This script does not talk to production at all.
#
# Usage:
#   ./scripts/sync-uploads-push-dev.sh [options]
#
# Options:
#   --dry-run    Show local/remote sizes and the planned command. No changes.
#   --yes        Skip the confirmation prompt (non-interactive).
#   --studio-root PATH  Override the local Studio site path
#                (default: /Users/gusaustin/Dev/local/wordpress/studio/angelcityjazz,
#                or $STUDIO_ROOT if set)
#   --help, -h   Show this message

SCRIPT_NAME="$(basename "$0")"

SSH_KEY="${HOME}/.ssh/id_ed25519_pressable"
SSH_HOST="ssh.pressable.com"
SSH_USER="je20413dba3d59db0"
REMOTE_WP_ROOT="/srv/htdocs"

STUDIO_ROOT="${STUDIO_ROOT:-/Users/gusaustin/Dev/local/wordpress/studio/angelcityjazz}"

DRY_RUN=0
ASSUME_YES=0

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
	# </dev/null: these calls don't need stdin, and without this an ssh
	# subprocess can silently drain input piped into the script that was
	# meant for the confirm() prompt later on.
	ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=15 \
		"${SSH_USER}@${SSH_HOST}" -- "$@" </dev/null
}

usage() {
	cat <<EOF
Usage:
  $SCRIPT_NAME [options]

Push local Studio's wp-content/uploads to dev's wp-content/uploads over SFTP.
Uploads only — never touches dev's themes or plugins directories.

Options:
  --dry-run            Show local/remote sizes and the planned command.
                        Makes no changes.
  --yes                 Skip the confirmation prompt (non-interactive).
  --studio-root PATH     Override the local Studio site path.
                        Default: ${STUDIO_ROOT}
  --help, -h             Show this message
EOF
}

# ── Flag parsing ──────────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
	case "$1" in
		--dry-run) DRY_RUN=1; shift ;;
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

command_exists lftp || die "'lftp' is required but not found in PATH (e.g. brew install lftp)"
command_exists ssh || die "'ssh' is required but not found in PATH"

[[ -f "$SSH_KEY" ]] || die "SSH key not found: $SSH_KEY"

LOCAL_UPLOADS="${STUDIO_ROOT}/wp-content/uploads"
REMOTE_UPLOADS="${REMOTE_WP_ROOT}/wp-content/uploads"

[[ -d "$LOCAL_UPLOADS" ]] || die "Local uploads directory does not exist: $LOCAL_UPLOADS"

printf 'SSH host:       %s@%s\n' "$SSH_USER" "$SSH_HOST"
printf 'Local uploads:  %s\n' "$LOCAL_UPLOADS"
printf 'Remote uploads: %s (dev)\n' "$REMOTE_UPLOADS"
printf 'Dry run:        %s\n' "$([[ "$DRY_RUN" -eq 1 ]] && printf 'yes' || printf 'no')"

printf '\nTesting SSH connection to %s@%s...\n' "$SSH_USER" "$SSH_HOST"
ssh_remote true || die "SSH connection to ${SSH_USER}@${SSH_HOST} failed. Check your key and credentials."
printf 'SSH: OK\n'

# ── Size comparison ────────────────────────────────────────────────────────────

log_step "Comparing local and dev uploads size"

LOCAL_HUMAN="$(du -sh "$LOCAL_UPLOADS" 2>/dev/null | cut -f1)"
LOCAL_FILES="$(find "$LOCAL_UPLOADS" -type f | wc -l | tr -d ' ')"
printf 'Local (about to push):  %s, %s files\n' "$LOCAL_HUMAN" "$LOCAL_FILES"

REMOTE_HUMAN="$(ssh_remote "du -sh '${REMOTE_UPLOADS}' 2>/dev/null | cut -f1" || echo '?')"
REMOTE_FILES="$(ssh_remote "find '${REMOTE_UPLOADS}' -type f 2>/dev/null | wc -l | tr -d ' '" || echo '?')"
printf 'Dev (current):          %s, %s files\n' "$REMOTE_HUMAN" "$REMOTE_FILES"

# ── Preview / confirmation ─────────────────────────────────────────────────────

log_step "Preview"

printf '\nThis will PUSH local uploads to dev, overwriting dev'"'"'s uploads to match local:\n'
printf '  - lftp mirror --reverse --delete --only-newer --parallel=4\n'
printf '  - Source (local):  %s\n' "$LOCAL_UPLOADS"
printf '  - Target (dev):    %s\n' "$REMOTE_UPLOADS"
printf '  - Files on dev NOT present locally will be DELETED\n'
printf '  - Only wp-content/uploads is touched — themes and plugins on dev are untouched\n'
printf '  - Production is not contacted by this script at all\n'
printf '  - No maintenance mode: that only applies to Pressable Cross-Site Restores\n'
printf '    (sync_sites), not a plain SFTP file transfer like this one — dev stays live\n'
printf '    and reachable throughout\n'

if [[ "$DRY_RUN" -eq 1 ]]; then
	printf '\nDry run. Stopping before making any changes.\n'
	exit 0
fi

confirm "Push local uploads to dev (${REMOTE_UPLOADS}), deleting dev-only files? This overwrites dev's filesystem." \
	|| { printf 'Aborted by user.\n'; exit 0; }

# ── Push ────────────────────────────────────────────────────────────────────────

log_step "Pushing uploads to dev via lftp mirror --reverse"

lftp -e "set sftp:connect-program 'ssh -a -x -i ${SSH_KEY} -o StrictHostKeyChecking=accept-new'; \
	open -u ${SSH_USER}, sftp://${SSH_HOST}; \
	mirror --reverse --delete --parallel=4 --only-newer '${LOCAL_UPLOADS}' '${REMOTE_UPLOADS}'; \
	bye" \
	|| die "lftp mirror push to dev failed."

printf 'Push complete.\n'

# ── Verification ───────────────────────────────────────────────────────────────

log_step "Verification"

REMOTE_FILES_AFTER="$(ssh_remote "find '${REMOTE_UPLOADS}' 2>/dev/null -type f | wc -l | tr -d ' '" || echo '?')"
printf 'Dev file count after push: %s (local: %s)\n' "$REMOTE_FILES_AFTER" "$LOCAL_FILES"
if [[ "$REMOTE_FILES_AFTER" != "$LOCAL_FILES" ]]; then
	warn "Dev file count (${REMOTE_FILES_AFTER}) does not match local (${LOCAL_FILES}) — check manually."
fi

DEV_URL="https://dev-angelcityjazz.mystagingwebsite.com"
for page in "/about/" "/contact/"; do
	code="$(curl -s -o /dev/null -w '%{http_code}' "${DEV_URL}${page}" || echo '000')"
	if [[ "$code" == "200" ]]; then
		printf '%s -> HTTP %s\n' "${DEV_URL}${page}" "$code"
	else
		warn "${DEV_URL}${page} returned HTTP ${code} — check manually."
	fi
done

about_html="$(curl -s "${DEV_URL}/about/" || true)"
# || true: under set -euo pipefail a no-match grep would otherwise exit here.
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

# ── Summary ───────────────────────────────────────────────────────────────────

log_step "Summary"
printf 'Pushed:           %s -> dev (%s)\n' "$LOCAL_UPLOADS" "$REMOTE_UPLOADS"
printf 'Local files:      %s (%s)\n' "$LOCAL_FILES" "$LOCAL_HUMAN"
printf 'Dev files after:  %s\n' "$REMOTE_FILES_AFTER"
printf 'Production:       not contacted by this script\n'
printf 'Themes/plugins:   not touched\n'
printf '\nCompleted at: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
